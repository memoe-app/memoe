"""Text → unit vectors, in process, on ONNX Runtime (docs/RECALL.md, decision 4).

No PyTorch, no server: an ONNX graph and its ``tokenizer.json``, run on the CPU.
The same code on the Mac and on Away. ``onnxruntime`` and ``tokenizers`` are
imported lazily, so a Hermes without them still imports this module and recall
runs on its keyword arms (``load`` returns None and says why).

Every model is described by a :class:`Spec`: where its graph is, the prefixes
its card asks for on queries and on documents, how a vector is read out of the
graph, and how many dimensions are kept. A vector is always L2-normalised, so a
dot product is a cosine.

:class:`HashEmbedder` is a deterministic stand-in for tests: it never needs a
model file, and two texts sharing words get similar vectors.
"""

from __future__ import annotations

import hashlib
import logging
import math
import os
import re
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import List, Optional, Sequence, Tuple

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class Spec:
    name: str
    graph: str                      # path of the .onnx inside the model dir
    dim: int                        # dims the graph emits
    keep: int                       # dims stored (MRL truncation when < dim)
    query_prefix: str = ""
    doc_prefix: str = ""
    readout: str = "sentence_embedding"   # graph output name, or "mean:<output>"
    max_tokens: int = 512
    extra_inputs: Tuple[str, ...] = field(default=())   # zero-size inputs the graph requires
    #: A SentencePiece model file for an XLM-R vocabulary, used in place of
    #: tokenizer.json when present: the same ids (fairseq offset, measured
    #: identical on 411 texts once whitespace is collapsed) at ~80 MB in
    #: memory instead of ~370 MB.
    spm: str = ""

    @property
    def model_id(self) -> str:
        return "%s@%d" % (self.name, self.keep)


SPECS = {
    # microsoft/harrier-oss-v1-270m (MIT), onnx-community q4 export. Decoder,
    # last-token pooling inside the graph. Queries take an instruction line;
    # documents take none (model card, "Do I need to add instructions").
    "harrier-270m": Spec(
        name="harrier-270m", graph="onnx/model_quantized.onnx", dim=640, keep=640,
        query_prefix=("Instruct: Given a question about earlier conversations, "
                      "retrieve the passages that answer it\nQuery: "),
        readout="sentence_embedding"),
    # google/embeddinggemma-2 (Apache 2.0), text path of the onnx-community q4
    # export; the image/video/audio inputs are fed empty. MRL down to 128.
    "embeddinggemma-2": Spec(
        name="embeddinggemma-2", graph="onnx/model_quantized.onnx", dim=768, keep=256,
        query_prefix="task: search result | query: ", doc_prefix="title: none | text: ",
        readout="sentence_embedding",
        extra_inputs=("image_features", "video_features", "audio_features")),
    # intfloat/multilingual-e5-small (MIT), Xenova int8 export. Mean pooling.
    "e5-small": Spec(
        name="e5-small", graph="onnx/model_int8.onnx", dim=384, keep=384,
        query_prefix="query: ", doc_prefix="passage: ", readout="mean:last_hidden_state",
        spm="sentencepiece.bpe.model"),
}


def _normalise_rows(rows):
    import numpy as np
    norms = np.linalg.norm(rows, axis=1, keepdims=True)
    norms[norms == 0] = 1.0
    return rows / norms


class Embedder(object):
    """The interface the index uses."""

    model_id: str = ""
    dim: int = 0

    def embed_documents(self, texts: Sequence[str]):  # -> np.ndarray (n, dim) float32
        raise NotImplementedError

    def embed_query(self, text: str):                 # -> np.ndarray (dim,) float32
        raise NotImplementedError


class OnnxEmbedder(Embedder):
    """One ONNX graph, loaded once, safe to call from several threads with no
    lock: ``InferenceSession.run`` and a configured ``Tokenizer.encode_batch``
    are both thread-safe, and a lock here put a question on the reply path
    behind a 64-passage backfill batch."""

    def __init__(self, model_dir: Path, spec: Spec, threads: int = 0) -> None:
        import onnxruntime as ort            # noqa: F401 — the point of the import is the failure
        self.spec = spec
        self.model_id = spec.model_id
        self.dim = spec.keep
        model_dir = Path(model_dir)
        options = ort.SessionOptions()
        options.intra_op_num_threads = threads or max(1, min(4, (os.cpu_count() or 2) // 2))
        options.inter_op_num_threads = 1
        options.log_severity_level = 3
        # No arena: ONNX Runtime's CPU arena keeps the high-water mark of
        # every batch for the life of the session — measured at 2.1 GB peak
        # indexing one person's history, which an 8 GB Mac cannot spare.
        options.enable_cpu_mem_arena = False
        options.enable_mem_pattern = False
        self._session = ort.InferenceSession(str(model_dir / spec.graph), sess_options=options,
                                             providers=["CPUExecutionProvider"])
        self._inputs = {i.name for i in self._session.get_inputs()}
        self._spm = None
        self._tok = None
        if spec.spm and (model_dir / spec.spm).is_file():
            import sentencepiece
            self._spm = sentencepiece.SentencePieceProcessor(model_file=str(model_dir / spec.spm))
            self._pad = 1
        else:
            from tokenizers import Tokenizer
            tok = Tokenizer.from_file(str(model_dir / "tokenizer.json"))
            tok.enable_truncation(max_length=spec.max_tokens)
            self._tok = tok
            pad = tok.token_to_id("<pad>")
            self._pad = 0 if pad is None else pad

    def _encode(self, texts: Sequence[str]) -> List[List[int]]:
        # Collapsed whitespace: the two tokenizers disagree only on a
        # trailing space, and no meaning lives in runs of spaces.
        texts = [" ".join((t or "").split()) for t in texts]
        if self._spm is None:
            return [e.ids for e in self._tok.encode_batch(texts)]
        # XLM-R's fairseq ids: <s>=0 <pad>=1 </s>=2 <unk>=3, every other
        # SentencePiece id shifted up by one.
        body = self.spec.max_tokens - 2
        return [[0] + [i + 1 if i else 3 for i in ids[:body]] + [2]
                for ids in self._spm.encode(texts)]

    def _run(self, texts: Sequence[str]):
        import numpy as np
        enc = self._encode(texts)
        width = max(len(e) for e in enc) or 1
        ids = np.full((len(enc), width), self._pad, dtype=np.int64)
        mask = np.zeros((len(enc), width), dtype=np.int64)
        for row, e in enumerate(enc):
            n = len(e)
            ids[row, :n] = e
            mask[row, :n] = 1
        feed = {"input_ids": ids, "attention_mask": mask}
        if "token_type_ids" in self._inputs:
            feed["token_type_ids"] = np.zeros_like(ids)
        for name in self.spec.extra_inputs:
            if name in self._inputs:
                feed[name] = np.zeros((0, 512), dtype=np.float32)
        readout = self.spec.readout
        if readout.startswith("mean:"):
            hidden = self._session.run([readout[5:]], feed)[0]
            m = mask[:, :, None].astype(np.float32)
            vecs = (hidden * m).sum(axis=1) / np.maximum(m.sum(axis=1), 1.0)
        else:
            vecs = self._session.run([readout], feed)[0]
        vecs = np.asarray(vecs, dtype=np.float32)[:, : self.spec.keep]
        return _normalise_rows(vecs)

    def embed_documents(self, texts: Sequence[str], batch: int = 8):
        import numpy as np
        if not texts:
            return np.zeros((0, self.dim), dtype=np.float32)
        prefixed = [self.spec.doc_prefix + t for t in texts]
        order = sorted(range(len(prefixed)), key=lambda i: len(prefixed[i]))
        out = np.zeros((len(prefixed), self.dim), dtype=np.float32)
        for start in range(0, len(order), batch):
            chunk = order[start:start + batch]
            out[chunk] = self._run([prefixed[i] for i in chunk])
        return out

    def embed_query(self, text: str):
        return self._run([self.spec.query_prefix + text])[0]


_WORD = re.compile(r"\w+", re.UNICODE)


class HashEmbedder(Embedder):
    """Bag-of-words hashed into ``dim`` buckets, normalised. Tests only."""

    def __init__(self, dim: int = 64) -> None:
        self.dim = dim
        self.model_id = "hash@%d" % dim

    def _vec(self, text: str):
        import numpy as np
        v = np.zeros(self.dim, dtype=np.float32)
        for w in _WORD.findall(text.lower()):
            h = int.from_bytes(hashlib.blake2s(w.encode("utf-8"), digest_size=4).digest(), "big")
            v[h % self.dim] += 1.0 if (h >> 31) & 1 else -1.0
        n = math.sqrt(float((v * v).sum())) or 1.0
        return v / n

    def embed_documents(self, texts: Sequence[str]):
        import numpy as np
        return np.stack([self._vec(t) for t in texts]) if texts else np.zeros((0, self.dim), np.float32)

    def embed_query(self, text: str):
        return self._vec(text)


class RemoteEmbedder(Embedder):
    """An :class:`OnnxEmbedder` in a child process (``embed_worker.py``).

    The model's memory is the child's, and goes back to the system the
    moment ``close`` ends it. Requests are small (``batch`` passages), and a
    query takes the pipe between two of them, so a question waits at most one
    small batch behind indexing."""

    #: How long a query may wait (for the pipe, then for its answer) before
    #: the child is taken to be wedged and ended. Inside prefetch's 8 s.
    QUERY_TIMEOUT_S = 3.0
    #: The same for a batch of passages (two, at most ~500 tokens each).
    BATCH_TIMEOUT_S = 120.0
    #: Loading the model (the hello line).
    START_TIMEOUT_S = 120.0

    def __init__(self, model_dir: Path, name: str, runtime: str = "", batch: int = 2,
                 python: str = "") -> None:
        import subprocess
        import sys as _sys
        here = str(Path(__file__).resolve().parent)
        self._proc = subprocess.Popen(
            [python or _sys.executable, "-I", str(Path(here) / "embed_worker.py"),
             here, runtime, str(model_dir), name],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, bufsize=1)
        self._lock = threading.Lock()
        self.batch = batch
        hello = self._read(self.START_TIMEOUT_S)
        if not hello.get("ok"):
            self.close()
            raise RuntimeError(hello.get("why") or "the embedder did not start")
        self.dim = int(hello["dim"])
        self.model_id = str(hello["model"])

    def alive(self) -> bool:
        return self._proc.poll() is None

    def _read(self, timeout: float):
        """One reply line, or the child is ended: a wedged model must cost
        one arm of one search, not every search after it."""
        import json
        import select
        ready, _, _ = select.select([self._proc.stdout], [], [], timeout)
        if not ready:
            self._kill()
            raise TimeoutError("the embedder did not answer in %.0fs" % timeout)
        line = self._proc.stdout.readline()
        if not line:
            raise RuntimeError("the embedder process ended")
        return json.loads(line)

    def _kill(self) -> None:
        try:
            self._proc.kill()
        except Exception:  # noqa: BLE001
            pass

    def _ask(self, op: str, texts: Sequence[str]):
        import base64
        import json
        import numpy as np
        timeout = self.QUERY_TIMEOUT_S if op == "query" else self.BATCH_TIMEOUT_S
        if not self._lock.acquire(timeout=timeout):
            raise TimeoutError("the embedder is busy")
        try:
            if not self.alive():
                raise RuntimeError("the embedder process ended")
            self._proc.stdin.write(json.dumps({"op": op, "texts": list(texts)}) + "\n")
            self._proc.stdin.flush()
            reply = self._read(timeout)
        finally:
            self._lock.release()
        if not reply.get("ok"):
            raise RuntimeError(reply.get("why") or "embedding failed")
        return np.frombuffer(base64.b64decode(reply["b64"]), dtype=np.float32).reshape(
            int(reply["n"]), self.dim)

    def embed_documents(self, texts: Sequence[str]):
        import numpy as np
        if not texts:
            return np.zeros((0, self.dim), dtype=np.float32)
        parts = [self._ask("docs", texts[i:i + self.batch]) for i in range(0, len(texts), self.batch)]
        return np.concatenate(parts)

    def embed_query(self, text: str):
        return self._ask("query", [text])[0]

    def close(self) -> None:
        try:
            self._proc.stdin.close()
        except Exception:  # noqa: BLE001
            pass
        try:
            self._proc.terminate()
            self._proc.wait(timeout=5)
        except Exception:  # noqa: BLE001
            try:
                self._proc.kill()
            except Exception:  # noqa: BLE001
                pass


def physical_memory_gb() -> float:
    try:
        return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2 ** 30
    except (ValueError, OSError, AttributeError):
        return 0.0


def load_remote(model_dir: Optional[Path], name: str, runtime: str = ""
                ) -> Tuple[Optional[Embedder], str]:
    """``(RemoteEmbedder, "")`` or ``(None, why)``. Never raises."""
    spec = SPECS.get(name)
    if spec is None:
        return None, "no embedder named %r" % name
    if model_dir is None or not (Path(model_dir) / spec.graph).is_file():
        return None, "the %s model is not on this device" % name
    try:
        started = time.monotonic()
        emb = RemoteEmbedder(Path(model_dir), name, runtime=runtime)
        logger.info("recall: %s started in its own process in %.1fs", emb.model_id,
                    time.monotonic() - started)
        return emb, ""
    except Exception as e:  # noqa: BLE001
        return None, "%s did not start: %s" % (name, str(e)[:200])


def load(model_dir: Optional[Path], name: str, threads: int = 0) -> Tuple[Optional[Embedder], str]:
    """``(embedder, "")`` or ``(None, why)``. Never raises."""
    spec = SPECS.get(name)
    if spec is None:
        return None, "no embedder named %r" % name
    if model_dir is None or not (Path(model_dir) / spec.graph).is_file():
        return None, "the %s model is not on this device" % name
    try:
        started = time.monotonic()
        emb = OnnxEmbedder(Path(model_dir), spec, threads=threads)
        logger.info("recall: %s loaded in %.1fs", spec.model_id, time.monotonic() - started)
        return emb, ""
    except ImportError as e:
        return None, "the embedding runtime is not installed (%s)" % e.name
    except Exception as e:  # noqa: BLE001 — a broken model file is a reason, not a crash
        return None, "%s did not load: %s: %s" % (name, type(e).__name__, str(e)[:200])
