"""The embedder, fetched the first time recall needs it (docs/RECALL.md, slice D).

The Hermes that ships inside Memoe leaves the ONNX runtime out (the seed is
pruned to keep the download down), and the model is 118 MB that most people's
first week does not need. So both come on first use, from pinned URLs, each
file checked against its SHA-256 before it is used:

* the runtime — ``onnxruntime`` and ``flatbuffers`` wheels from PyPI,
  unpacked into ``<recall home>/runtime`` (numpy, protobuf and packaging are
  already in Hermes's venv);
* the model — multilingual-e5-small, int8, from Hugging Face at a fixed
  revision, into ``<recall home>/models/e5-small``.

A wheel only exists for one platform and Python, so the manifest is keyed by
both; anywhere it has no entry (Away's Linux, another Python), recall stays on
its keyword arms and says so. A failed fetch is retried no sooner than an
hour later. Nothing here runs on the reply path.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import platform
import shutil
import sys
import tempfile
import time
import urllib.request
import zipfile
from pathlib import Path
from typing import Dict, List, Optional, Tuple

logger = logging.getLogger(__name__)

RETRY_AFTER_S = 3600.0
TIMEOUT_S = 60.0

_E5_REV = "761b726dd34fb83930e26aab4e9ac3899aa1fa78"
_E5 = "https://huggingface.co/Xenova/multilingual-e5-small/resolve/%s/" % _E5_REV
#: The tokenizer, from the model's own repository: its SentencePiece file is
#: 5 MB and ~80 MB in memory, where the same vocabulary as tokenizer.json
#: costs ~370 MB in the ``tokenizers`` library (measured; embed.py).
_E5_SPM_REV = "614241f622f53c4eeff9890bdc4f31cfecc418b3"
_E5_SPM = "https://huggingface.co/intfloat/multilingual-e5-small/resolve/%s/" % _E5_SPM_REV
#: Written into the stamp with the runtime key: a runtime unpacked under an
#: older list of wheels is unpacked again.
RUNTIME_SET = "2"
#: What a runtime must hold to be called ready.
RUNTIME_PACKAGES = ("onnxruntime", "sentencepiece")
_FLATBUFFERS = {
    "url": "https://files.pythonhosted.org/packages/e6/7f/bcc7654037a71c703a330be75a85a76b0b548c8d0edbfe092a662d268724/flatbuffers-26.12.11-py3-none-any.whl",
    "sha256": "d66fbef33012bcb895eed8254f91ced8c3d5ef4ed6019ae3fe96195edd53e6b3", "size": 30962}

#: (sys.platform, machine, "3.14") → the wheels to unpack into runtime/.
RUNTIME: Dict[Tuple[str, str, str], List[Dict[str, object]]] = {
    ("darwin", "arm64", "3.14"): [
        {"url": "https://files.pythonhosted.org/packages/39/d7/2aaaf8e62912c222cbda5779ffacbea026e4953682680ca3eddd41075774/onnxruntime-1.32.0-cp314-cp314-macosx_14_0_arm64.whl",
         "sha256": "ab327b736552324af8d2a38bef5a65ed773f67184a36ff642beec7f5b4e9b03f", "size": 22520362},
        _FLATBUFFERS,
        {"url": "https://files.pythonhosted.org/packages/a7/5b/267e83f3990d0ef941141cb1bb9d0ed4c595623bb07ee5d78ee78aa05ee4/sentencepiece-0.2.3-cp314-cp314-macosx_11_0_arm64.whl",
         "sha256": "ba4dfdbb2972e42d01ad32fe03788717e94d92830f981b7895835e65bfe92b2c", "size": 1428246},
    ],
    # The away machine (Fly, x86_64). Used only where its Python is 3.14 too;
    # anything else is unpinned and stays on the keyword arms, saying why.
    ("linux", "x86_64", "3.14"): [
        {"url": "https://files.pythonhosted.org/packages/94/b5/cd55e7f1dfcf2e5fbf3a6915a8c6b4cf81df091e81de2db40e58357ffba4/onnxruntime-1.32.0-cp314-cp314-manylinux_2_28_x86_64.whl",
         "sha256": "48b878f9551d465aa79ee94ecaf49a1f6b5d27f2975efa775ded374db14d0af1", "size": 27780528},
        _FLATBUFFERS,
        {"url": "https://files.pythonhosted.org/packages/ad/b3/4269e1c4494b9a17ed6d11a072b3ae52786eac9084bb5c18cdfa9434b5a5/sentencepiece-0.2.3-cp314-cp314-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
         "sha256": "22dce81a65b8a1819eef9fef4970d6581ea0cbde7f58fbbbb42521535eba15e2", "size": 1716877},
    ],
}

#: embedder name → files, relative to the model directory.
MODELS: Dict[str, List[Dict[str, object]]] = {
    "e5-small": [
        {"url": _E5 + "onnx/model_int8.onnx", "path": "onnx/model_int8.onnx",
         "sha256": "4d24e2bc01a447951524466ef533e52944bf48509e6552810bcee1a2711cb02c", "size": 118054593},
        {"url": _E5_SPM + "sentencepiece.bpe.model", "path": "sentencepiece.bpe.model",
         "sha256": "cfc8146abe2a0488e9e2a0c56de7952f7c11ab059eca145a0a727afce0db2865", "size": 5069051},
    ],
}


def runtime_key() -> Tuple[str, str, str]:
    return (sys.platform, platform.machine(), "%d.%d" % sys.version_info[:2])


def _runtime_stamp() -> str:
    return "%s/%s/%s/%s" % (runtime_key() + (RUNTIME_SET,))


def _stamp_path(home: Path) -> Path:
    return home / "fetch.json"


def _read_stamp(home: Path) -> Dict[str, object]:
    try:
        return json.loads(_stamp_path(home).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def _write_stamp(home: Path, data: Dict[str, object]) -> None:
    home.mkdir(parents=True, exist_ok=True)
    tmp = _stamp_path(home).with_suffix(".tmp")
    tmp.write_text(json.dumps(data, sort_keys=True), encoding="utf-8")
    os.replace(tmp, _stamp_path(home))


def _download(url: str, sha256: str, size: int, dest: Path,
              opener=urllib.request.urlopen) -> None:
    """``url`` to ``dest``, only if its bytes hash to ``sha256``."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(dest.parent), prefix=".part-")
    digest = hashlib.sha256()
    got = 0
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "memoe-recall"})
        with os.fdopen(fd, "wb") as out, opener(req, timeout=TIMEOUT_S) as resp:
            while True:
                chunk = resp.read(1 << 20)
                if not chunk:
                    break
                got += len(chunk)
                if got > size:
                    raise ValueError("more bytes than pinned")
                digest.update(chunk)
                out.write(chunk)
        if digest.hexdigest() != sha256:
            raise ValueError("checksum mismatch for %s" % url.rsplit("/", 1)[-1])
        os.replace(tmp, dest)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _unpack_wheel(wheel: Path, target: Path) -> None:
    with zipfile.ZipFile(wheel) as z:
        for name in z.namelist():
            p = Path(name)
            if p.is_absolute() or ".." in p.parts:
                raise ValueError("unsafe path in wheel: %s" % name)
        z.extractall(target)


def ready(home: Path, name: str) -> bool:
    """The stamp says so *and* the files are there at their pinned size — a
    deleted model or runtime is fetched again, not trusted to the stamp."""
    stamp = _read_stamp(home)
    if stamp.get("runtime") != _runtime_stamp() or name not in (stamp.get("models") or []):
        return False
    if not all((home / "runtime" / pkg).is_dir() for pkg in RUNTIME_PACKAGES):
        return False
    for item in MODELS.get(name, []):
        try:
            if (home / "models" / name / str(item["path"])).stat().st_size != int(item["size"]):
                return False
        except OSError:
            return False
    return True


#: (home, model) whose files were hashed against their pins in this process.
_VERIFIED: set = set()


def _verified(home: Path, name: str) -> bool:
    """Once per process, off the reply path (the loader thread calls this):
    the model's files match their pinned hashes, not just their sizes. A
    file replaced with one of the same size is fetched again."""
    key = (str(home), name)
    if key in _VERIFIED:
        return True
    for item in MODELS.get(name, []):
        try:
            if _sha256(home / "models" / name / str(item["path"])) != item["sha256"]:
                logger.warning("recall: %s/%s does not match its pinned hash", name, item["path"])
                return False
        except OSError:
            return False
    _VERIFIED.add(key)
    return True


def _sweep_parts(home: Path) -> None:
    """Partial downloads a killed process left behind."""
    for part in home.rglob(".part-*"):
        try:
            part.unlink()
        except OSError:
            pass


class _Lock(object):
    """One fetch at a time per recall home, across processes."""

    def __init__(self, home: Path) -> None:
        self.path = home / ".fetch.lock"
        self.fd = None

    def __enter__(self):
        import fcntl
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.fd = os.open(str(self.path), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(self.fd, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        import fcntl
        fcntl.flock(self.fd, fcntl.LOCK_UN)
        os.close(self.fd)


def available(name: str) -> Optional[str]:
    """None when this device can fetch ``name``; otherwise why not."""
    if runtime_key() not in RUNTIME:
        return "no embedding runtime is pinned for %s %s Python %s" % runtime_key()
    if name not in MODELS:
        return "no download is pinned for the %s model" % name
    return None


def ensure(home: Path, name: str, *, opener=urllib.request.urlopen,
           now: Optional[float] = None) -> Tuple[bool, str]:
    """Fetch what is missing. ``(True, "")`` when the runtime and model are in
    place; ``(False, why)`` otherwise. Never raises."""
    home = Path(home)
    now = time.time() if now is None else now
    if ready(home, name) and _verified(home, name):
        return True, ""
    why = available(name)
    if why:
        return False, why
    with _Lock(home):
        if ready(home, name) and _verified(home, name):   # another process finished it
            return True, ""
        return _ensure_locked(home, name, opener, now)


def _ensure_locked(home: Path, name: str, opener, now: float) -> Tuple[bool, str]:
    stamp = _read_stamp(home)
    failed_at = stamp.get("failed_at")
    if isinstance(failed_at, (int, float)) and now - failed_at < RETRY_AFTER_S:
        return False, "the last download failed (%s); retrying later" % stamp.get("why", "")
    try:
        _sweep_parts(home)
        key = _runtime_stamp()
        if stamp.get("runtime") != key or not all(
                (home / "runtime" / pkg).is_dir() for pkg in RUNTIME_PACKAGES):
            staging = home / ".runtime-new"
            shutil.rmtree(staging, ignore_errors=True)
            staging.mkdir(parents=True)
            with tempfile.TemporaryDirectory(dir=str(home)) as tmp:
                for i, item in enumerate(RUNTIME[runtime_key()]):
                    wheel = Path(tmp) / ("w%d.whl" % i)
                    _download(str(item["url"]), str(item["sha256"]), int(item["size"]), wheel, opener)
                    _unpack_wheel(wheel, staging)
            shutil.rmtree(home / "runtime", ignore_errors=True)
            os.replace(staging, home / "runtime")
            stamp["runtime"] = key
            _write_stamp(home, stamp)
        models = [m for m in (stamp.get("models") or []) if m != name]
        target = home / "models" / name
        for item in MODELS[name]:
            dest = target / str(item["path"])
            if dest.is_file() and _sha256(dest) == item["sha256"]:
                continue
            _download(str(item["url"]), str(item["sha256"]), int(item["size"]), dest, opener)
        models.append(name)
        stamp["models"] = models
        stamp.pop("failed_at", None)
        stamp.pop("why", None)
        _write_stamp(home, stamp)
        logger.info("recall: the %s embedder is ready", name)
        return True, ""
    except Exception as e:  # noqa: BLE001
        why = "%s: %s" % (type(e).__name__, str(e)[:160])
        stamp["failed_at"] = now
        stamp["why"] = why
        try:
            _write_stamp(home, stamp)
        except OSError:
            pass
        logger.warning("recall: could not fetch the embedder (%s); keyword search only", why)
        return False, why


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()
