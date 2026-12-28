"""Words, keyword queries and chunking for recall (docs/RECALL.md).

Stdlib only. Two keyword indexes read what this module writes:
``unicode61 remove_diacritics 2`` (whole words) and ``trigram`` (substrings,
for Hebrew words carrying an attached prefix — ``והפגישה`` holds ``פגישה``).
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from typing import Iterable, List, Optional, Sequence, Tuple

WORD = re.compile(r"\w+", re.UNICODE)
HEBREW = re.compile(r"[\u0590-\u05FF]")

#: Words that say nothing about which passage answers. English and Hebrew.
STOP = frozenset("""
a about above after again against all am an and any are as at be because been before being
below between both but by can could did do does doing down during each few for from further
had has have having he her here hers herself him himself his how i if in into is it its itself
just me more most my myself no nor not now of off on once only or other our ours ourselves out
over own same she should so some such than that the their theirs them themselves then there
these they this those through to too under until up very was we were what when where which
while who whom why will with would you your yours yourself yourselves tell remind know
remember recall said say told ask asked please thanks thank ok okay yes also like get got
did didn't don't i'm i've i'd
של את על עם זה זו זאת הוא היא הם הן אני אתה את אנחנו לא כן מה מי איך למה מתי איפה כי אם גם
רק עוד כל יש אין היה היתה היו אבל או אז כבר
""".split())

#: Hindsight's DEFAULT_BM25_MAX_QUERY_TERMS.
MAX_TERMS = 16


def words(text: str) -> List[str]:
    return [w for w in WORD.findall((text or "").lower()) if w]


def terms(query: str, most: int = MAX_TERMS) -> List[str]:
    """The query's informative words, first seen first, at most ``most``."""
    seen: List[str] = []
    for w in words(query):
        if w in STOP or len(w) < 2 or w.isdigit() and len(w) < 2:
            continue
        if w not in seen:
            seen.append(w)
    return seen[:most]


def _quote(term: str) -> str:
    return '"' + term.replace('"', '""') + '"'


def fts_match(query: str, most: int = MAX_TERMS) -> str:
    """An FTS5 MATCH expression: the informative words, ORed, each quoted
    (so nothing the person typed is read as FTS syntax). "" when none."""
    return " OR ".join(_quote(t) for t in terms(query, most))


def trigram_match(query: str, most: int = MAX_TERMS) -> str:
    """The same for the trigram index: words of three letters or more, and
    for a Hebrew word also the word without its first letter (the attached
    prefix), so ``בפגישה`` finds ``פגישה``."""
    out: List[str] = []
    for t in terms(query, most):
        if len(t) < 3:
            continue
        out.append(t)
        if HEBREW.match(t) and len(t) >= 4:
            out.append(t[1:])
    return " OR ".join(_quote(t) for t in dict.fromkeys(out))


def has_hebrew(text: str) -> bool:
    return bool(HEBREW.search(text or ""))


# ---------------------------------------------------------------- chunking --

#: A chunk's ceiling. LongMemEval's assistants run long; a passage this size is
#: a page, which is what both the embedder and the reader want.
CHUNK_CHARS = 1600
#: When a reply is split, each piece carries this much of the question it
#: answers, so a piece is still findable by what was asked.
CARRY_CHARS = 300


@dataclass(frozen=True)
class Turn:
    role: str        # "user" | "assistant"
    text: str


@dataclass(frozen=True)
class Piece:
    part: int
    text: str
    roles: str       # "user", "assistant" or "both"


def _label(role: str) -> str:
    return "User" if role == "user" else "Assistant"


def rounds(turns: Sequence[Turn]) -> List[List[Turn]]:
    """Turns grouped into rounds: a user turn and the replies after it."""
    out: List[List[Turn]] = []
    for t in turns:
        if not (t.text or "").strip():
            continue
        if t.role == "user" or not out:
            out.append([t])
        else:
            out[-1].append(t)
    return out


def _split(text: str, size: int) -> List[str]:
    """``text`` in pieces of at most ``size`` chars, cut at a paragraph,
    sentence or space when one is near."""
    text = text.strip()
    pieces: List[str] = []
    while len(text) > size:
        cut = -1
        for sep in ("\n\n", "\n", ". ", " "):
            at = text.rfind(sep, int(size * 0.6), size)
            if at > 0:
                cut = at + len(sep)
                break
        if cut <= 0:
            cut = size
        pieces.append(text[:cut].strip())
        text = text[cut:].strip()
    if text:
        pieces.append(text)
    return pieces


def chunk_round(round_: Sequence[Turn], size: int = CHUNK_CHARS) -> List[Piece]:
    """One round as pieces of at most ~``size`` chars, each labelled by
    speaker. Short rounds are one piece; a long reply is split, and every
    piece after the first opens with the head of the question."""
    lines = ["%s: %s" % (_label(t.role), " ".join(t.text.split())) if len(t.text) < 400
             else "%s: %s" % (_label(t.role), t.text.strip()) for t in round_]
    whole = "\n".join(lines)
    roles = {t.role for t in round_}
    kind = "both" if len(roles) > 1 else next(iter(roles))
    if len(whole) <= size:
        return [Piece(0, whole, kind)]
    user = [t for t in round_ if t.role == "user"]
    head = ("User: " + " ".join(user[0].text.split())[:CARRY_CHARS]) if user else ""
    out: List[Piece] = []
    for i, part in enumerate(_split(whole, size)):
        text = part if i == 0 or not head else head + " …\n" + part
        out.append(Piece(i, text, kind))
    return out


# ── when a question asks about ────────────────────────────────────────────
# "what did I buy last month", "in October", "two weeks ago", "on 2026-10-06":
# a window the passages said in it are favoured from (index.search, the
# "when" arm). Free, and English only for now: a question in another
# language simply has no window, which is how recall behaved before.

_MONTHS = {m: i + 1 for i, m in enumerate(
    "january february march april may june july august september october november december".split())}
_MONTHS.update({m[:3]: i for m, i in list(_MONTHS.items())})
_MONTHS["sept"] = 9
_WEEKDAYS = {d: i for i, d in enumerate("monday tuesday wednesday thursday friday saturday sunday".split())}
_NUMBERS = {w: i + 1 for i, w in enumerate(
    "one two three four five six seven eight nine ten eleven twelve".split())}
_NUMBERS.update({"a": 1, "an": 1, "a couple of": 2, "a couple": 2, "couple of": 2, "a few": 3, "few": 3})
_UNIT_DAYS = {"day": 1, "week": 7, "month": 30.44, "year": 365.25}
_DAY = 86400.0

_AGO = re.compile(r"\b(\d+|a couple of|a couple|couple of|a few|few|an?|one|two|three|four|five|six|"
                  r"seven|eight|nine|ten|eleven|twelve)\s+(day|week|month|year)s?\s+ago\b")
_ISO = re.compile(r"\b(20\d\d)-(\d\d)-(\d\d)\b")
_MONTH_DAY = re.compile(r"\b(%s)\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b(?:,?\s+(20\d\d))?"
                        % "|".join(sorted(_MONTHS, key=len, reverse=True)))
_MONTH_YEAR = re.compile(r"\b(?:in|during|since|from|back in|of|last|this)?\s*(%s)\b(?:\s+(20\d\d))?"
                         % "|".join(sorted((m for m in _MONTHS if len(m) > 3 or m in ("may",)),
                                           key=len, reverse=True)))


def _day_start(t: float) -> float:
    return t - (t % _DAY)


def _month_window(year: int, month: int) -> Tuple[float, float]:
    import calendar
    start = calendar.timegm((year, month, 1, 0, 0, 0))
    days = calendar.monthrange(year, month)[1]
    return float(start), float(start + days * _DAY)


def when(query: str, now: float) -> Optional[Tuple[float, float]]:
    """``(start, end)`` in epoch seconds, UTC, for the time ``query`` asks
    about, or None when it names none. Generous on purpose: a window that is
    a little wide still favours the right passages; one that is too narrow
    would push them out."""
    import calendar
    q = " ".join((query or "").lower().split())
    if not q:
        return None
    today = _day_start(now)
    m = _ISO.search(q)
    if m:
        try:
            d = calendar.timegm((int(m.group(1)), int(m.group(2)), int(m.group(3)), 0, 0, 0))
            return float(d - 3 * _DAY), float(d + 4 * _DAY)
        except (ValueError, OverflowError):
            pass
    m = _AGO.search(q)
    if m:
        n = _NUMBERS.get(m.group(1)) or (int(m.group(1)) if m.group(1).isdigit() else 1)
        span = _UNIT_DAYS[m.group(2)]
        centre = today - n * span * _DAY
        half = max(2.0, span * 0.6) * _DAY
        return centre - half, centre + half + _DAY
    if re.search(r"\byesterday\b", q):
        return today - 2 * _DAY, today + _DAY
    if re.search(r"\b(today|this morning|tonight|earlier today)\b", q):
        return today - _DAY, now + _DAY
    if re.search(r"\b(last|past|previous) (weekend)\b", q):
        return today - 10 * _DAY, today + _DAY
    if re.search(r"\b(this|past|last) (few )?days?\b", q):
        return today - 4 * _DAY, now + _DAY
    if re.search(r"\bthis week\b", q):
        return today - 7 * _DAY, now + _DAY
    if re.search(r"\b(last|past|previous) week\b", q):
        return today - 15 * _DAY, today + _DAY
    if re.search(r"\b(this|the past) month\b", q):
        return today - 31 * _DAY, now + _DAY
    if re.search(r"\b(last|previous) month\b", q):
        return today - 62 * _DAY, today + _DAY
    if re.search(r"\b(this|the past) year\b", q):
        return today - 366 * _DAY, now + _DAY
    if re.search(r"\blast year\b", q):
        return today - 731 * _DAY, today + _DAY
    m = re.search(r"\b(?:last|on|this past)\s+(%s)\b" % "|".join(_WEEKDAYS), q)
    if m:
        wd = _WEEKDAYS[m.group(1)]
        back = (time.gmtime(today).tm_wday - wd) % 7 or 7
        d = today - back * _DAY
        return d - 2 * _DAY, d + 3 * _DAY
    year_now = time.gmtime(now).tm_year
    m = _MONTH_DAY.search(q)
    if m and not (m.group(1) == "may" and not m.group(3)):
        month = _MONTHS[m.group(1)]
        year = int(m.group(3)) if m.group(3) else year_now
        try:
            d = calendar.timegm((year, month, int(m.group(2)), 0, 0, 0))
        except (ValueError, OverflowError):
            d = None
        if d is not None:
            if not m.group(3) and d > now + _DAY:
                d = calendar.timegm((year - 1, month, int(m.group(2)), 0, 0, 0))
            return float(d - 3 * _DAY), float(d + 4 * _DAY)
    for m in _MONTH_YEAR.finditer(q):
        word = m.group(1)
        if word == "may" and not (m.group(2) or re.search(r"\b(in|during|since|back in|of|last|this)\s+may\b", q)):
            continue            # "may" the verb
        month = _MONTHS[word]
        year = int(m.group(2)) if m.group(2) else year_now
        start, end = _month_window(year, month)
        if not m.group(2) and start > now:
            start, end = _month_window(year - 1, month)
        return start - 3 * _DAY, end + 3 * _DAY
    m = re.search(r"\b(?:in|during|back in)\s+(20\d\d)\b", q)
    if m:
        y = int(m.group(1))
        return float(calendar.timegm((y, 1, 1, 0, 0, 0))), float(calendar.timegm((y + 1, 1, 1, 0, 0, 0)))
    return None


def ago(at: float, now: float) -> str:
    """``today``, ``yesterday``, ``12 days ago``, ``4 years ago``: said beside
    a passage's date, so the model reading it need not do the arithmetic —
    the one thing a cheap reader got wrong most on questions about time."""
    days = int((_day_start(now) - _day_start(at)) // _DAY)
    if days < 0:
        return "later"
    if days == 0:
        return "today"
    if days == 1:
        return "yesterday"
    if days < 1000:
        return "%d days ago" % days     # exact: "how many days since" is arithmetic
    return "%d years ago" % round(days / 365.25)


# ── is there anything to look for ──────────────────────────────────────────
# The automatic block (service.block) is read before every reply and paid for
# on every turn. A message with nothing in it to look for ("yeah, yeah, just
# today's") must not fetch one, and a round in which the person said nothing
# of their own ("Yeah", "Let's have a conversation") must not fill one: on
# the owner's first conversation with recall (2026-12-25) both did, about
# 1,200 tokens of passages a turn that the reply did not need. Measured
# against LongMemEval-S, the rule below gates 0 of its 500 questions.
FILLERS = frozenset("""
yeah yes yep yup ya yah no nope nah ok okay okey k cool thanks thank thx sure
great good alright right awesome totally exactly indeed wow haha lol
hmm hm um uh er oh ah please hey hi hello yo mo moe let lets go gonna wanna
really actually basically literally honestly just like stuff thing things
done perfect sounds sound got gotcha see true agreed correct
""".split())
_TIME_ONLY = frozenset("today tonight now tomorrow yesterday morning evening".split())


def content_words(text: str) -> List[str]:
    """``terms`` without the fillers of talk and bare time words."""
    return [t for t in terms(text) if t not in FILLERS and t not in _TIME_ONLY]


def worth_searching(query: str) -> bool:
    """Anything with a word of substance in it. Only talk with none at all —
    "yeah, yeah, just today's", "ok, thanks", "sounds good" — is skipped.
    Kept this loose on purpose (review 2026-12-25): a stricter rule dropped
    "tell me about Sarah", "Moe where is my passport", one-word answers and
    every unspaced Chinese or Japanese sentence, and a missed memory costs
    more than a passage the reply ignores. Must-pass cases include Hermes's
    own prefetch gate's (tests/agent/test_memory_provider.py: "k8s", "what's
    my name", "ok so what's next")."""
    return bool(content_words(query))


def persons_part(unit_text: str) -> str:
    """The person's words of a round unit ("User: … Assistant: …")."""
    t = unit_text or ""
    if t.startswith("User:"):
        t = t[5:]
    cut = t.find("\nAssistant:")
    return t if cut < 0 else t[:cut]
