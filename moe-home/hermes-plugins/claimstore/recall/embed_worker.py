"""The embedder's own process (docs/RECALL.md, "Memory on an 8 GB Mac").

Run by :class:`recall.embed.RemoteEmbedder` as
``python -I embed_worker.py <recall package parent> <runtime dir> <model dir> <name>``.
It loads the model once and answers one JSON line per request on stdin:

    {"op": "docs" | "query", "texts": [...]}  →  {"ok": true, "dim": 384, "b64": "<float32>"}

Its own process because a loaded multilingual model is ~700 MB resident
(the 250k-word tokenizer alone is ~400 MB, measured), and memory a process
has used is only given back to the system when the process ends — so the
model lives here and this process exits when recall has been idle.
"""

import base64
import json
import sys


def serve(parent, runtime, model_dir, name):
    if runtime:
        sys.path.append(runtime)
    from pathlib import Path
    import importlib.util
    spec = importlib.util.spec_from_file_location("_recall_embed", str(Path(parent) / "embed.py"))
    mod = importlib.util.module_from_spec(spec)
    sys.modules["_recall_embed"] = mod        # dataclasses look their module up
    spec.loader.exec_module(mod)
    if name.startswith(("hash:", "hash-wedged:")):     # the tests' stand-ins: same pipe
        emb, why = mod.HashEmbedder(int(name.split(":", 1)[1])), ""
        if name.startswith("hash-wedged:"):
            import time
            emb.embed_query = lambda text: time.sleep(600)
    else:
        emb, why = mod.load(Path(model_dir), name)
    out = sys.stdout
    if emb is None:
        out.write(json.dumps({"ok": False, "why": why}) + "\n")
        out.flush()
        return 1
    out.write(json.dumps({"ok": True, "ready": True, "dim": emb.dim, "model": emb.model_id}) + "\n")
    out.flush()
    for line in sys.stdin:
        try:
            req = json.loads(line)
            texts = [str(t) for t in req.get("texts") or []]
            if req.get("op") == "query":
                vecs = emb.embed_query(texts[0] if texts else "")[None, :]
            else:
                vecs = emb.embed_documents(texts)
            import numpy as np
            data = np.ascontiguousarray(vecs, dtype=np.float32).tobytes()
            out.write(json.dumps({"ok": True, "n": int(vecs.shape[0]),
                                  "b64": base64.b64encode(data).decode("ascii")}) + "\n")
        except Exception as e:  # noqa: BLE001
            out.write(json.dumps({"ok": False, "why": "%s: %s" % (type(e).__name__, e)}) + "\n")
        out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(serve(*sys.argv[1:5]))
