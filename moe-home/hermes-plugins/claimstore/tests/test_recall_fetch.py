"""Recall's first-use fetch (docs/RECALL.md, slice D): pinned, checked, and
quiet when it cannot run. No network: the opener is a fake that serves bytes."""

import hashlib
import json
import io
import zipfile

import pytest

from claimstore.recall import fetch


def wheel_bytes(files):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for name, data in files.items():
            z.writestr(name, data)
    return buf.getvalue()


class Served(object):
    def __init__(self, table):
        self.table = table
        self.asked = []

    def __call__(self, req, timeout=None):
        url = req.full_url
        self.asked.append(url)
        if url not in self.table:
            raise OSError("offline")
        return io.BytesIO(self.table[url])


@pytest.fixture
def pinned(monkeypatch):
    whl = wheel_bytes({"onnxruntime/__init__.py": "X = 1\n", "sentencepiece/__init__.py": "Y = 1\n"})
    model = b"model-bytes" * 10
    tok = b'{"tok": 1}'
    key = ("plat", "arch", "3.x")
    monkeypatch.setattr(fetch, "runtime_key", lambda: key)
    monkeypatch.setattr(fetch, "RUNTIME", {key: [
        {"url": "https://w/ort.whl", "sha256": hashlib.sha256(whl).hexdigest(), "size": len(whl)}]})
    monkeypatch.setattr(fetch, "MODELS", {"m": [
        {"url": "https://m/model.onnx", "path": "onnx/model.onnx",
         "sha256": hashlib.sha256(model).hexdigest(), "size": len(model)},
        {"url": "https://m/tokenizer.json", "path": "tokenizer.json",
         "sha256": hashlib.sha256(tok).hexdigest(), "size": len(tok)}]})
    return {"https://w/ort.whl": whl, "https://m/model.onnx": model, "https://m/tokenizer.json": tok}


def test_fetches_unpacks_and_then_asks_nothing(tmp_path, pinned):
    served = Served(pinned)
    assert fetch.ensure(tmp_path, "m", opener=served) == (True, "")
    assert (tmp_path / "runtime" / "onnxruntime" / "__init__.py").is_file()
    assert (tmp_path / "models" / "m" / "onnx" / "model.onnx").read_bytes() == pinned["https://m/model.onnx"]
    n = len(served.asked)
    assert fetch.ensure(tmp_path, "m", opener=served) == (True, "")
    assert len(served.asked) == n


def test_a_tampered_file_is_never_kept(tmp_path, pinned):
    pinned["https://m/model.onnx"] = b"evil" * 5
    ok, why = fetch.ensure(tmp_path, "m", opener=Served(pinned))
    assert not ok and "checksum" in why
    assert not (tmp_path / "models" / "m" / "onnx" / "model.onnx").exists()
    assert not list((tmp_path / "models" / "m" / "onnx").glob(".part-*"))


def test_more_bytes_than_pinned_is_refused(tmp_path, pinned):
    pinned["https://m/tokenizer.json"] = b"x" * 10_000
    ok, why = fetch.ensure(tmp_path, "m", opener=Served(pinned))
    assert not ok and "more bytes" in why


def test_a_wheel_that_writes_outside_the_runtime_is_refused(tmp_path, pinned, monkeypatch):
    bad = wheel_bytes({"../escape.py": "boom"})
    key = fetch.runtime_key()
    monkeypatch.setattr(fetch, "RUNTIME", {key: [
        {"url": "https://w/ort.whl", "sha256": hashlib.sha256(bad).hexdigest(), "size": len(bad)}]})
    pinned["https://w/ort.whl"] = bad
    ok, why = fetch.ensure(tmp_path, "m", opener=Served(pinned))
    assert not ok and "unsafe" in why
    assert not (tmp_path.parent / "escape.py").exists()


def test_a_failure_waits_an_hour_before_asking_again(tmp_path, pinned):
    offline = Served({})
    assert fetch.ensure(tmp_path, "m", opener=offline, now=1000.0)[0] is False
    n = len(offline.asked)
    ok, why = fetch.ensure(tmp_path, "m", opener=offline, now=1000.0 + 60)
    assert not ok and "retrying later" in why and len(offline.asked) == n
    served = Served(pinned)
    assert fetch.ensure(tmp_path, "m", opener=served, now=1000.0 + fetch.RETRY_AFTER_S + 1) == (True, "")


def test_no_pinned_runtime_for_this_device_is_said_not_attempted(tmp_path, monkeypatch):
    monkeypatch.setattr(fetch, "runtime_key", lambda: ("linux", "x86_64", "3.11"))
    served = Served({})
    ok, why = fetch.ensure(tmp_path, "e5-small", opener=served)
    assert not ok and "no embedding runtime is pinned" in why and served.asked == []


def test_the_real_manifest_is_complete_and_pinned():
    for files in list(fetch.RUNTIME.values()) + list(fetch.MODELS.values()):
        for item in files:
            assert item["url"].startswith("https://")
            assert len(item["sha256"]) == 64 and int(item["size"]) > 0
    for item in fetch.MODELS["e5-small"]:
        assert fetch._E5_REV in item["url"] or fetch._E5_SPM_REV in item["url"], \
            "a model is fetched at a fixed revision"
    for files in fetch.RUNTIME.values():
        names = " ".join(str(i["url"]) for i in files)
        for pkg in fetch.RUNTIME_PACKAGES:
            assert "/%s-" % pkg in names, "every runtime brings %s" % pkg
    # the tokenizer the embedder will look for is the one that is fetched
    from claimstore.recall import embed
    assert embed.SPECS["e5-small"].spm in [i["path"] for i in fetch.MODELS["e5-small"]]


def test_a_deleted_model_is_fetched_again(tmp_path, pinned):
    served = Served(pinned)
    assert fetch.ensure(tmp_path, "m", opener=served)[0]
    (tmp_path / "models" / "m" / "onnx" / "model.onnx").unlink()
    assert not fetch.ready(tmp_path, "m")
    assert fetch.ensure(tmp_path, "m", opener=served)[0]
    assert (tmp_path / "models" / "m" / "onnx" / "model.onnx").is_file()


def test_a_killed_download_leaves_nothing_behind(tmp_path, pinned):
    stale = tmp_path / "models" / "m" / "onnx" / ".part-abc"
    stale.parent.mkdir(parents=True)
    stale.write_bytes(b"x" * 100)
    assert fetch.ensure(tmp_path, "m", opener=Served(pinned))[0]
    assert not stale.exists()


def test_a_same_size_replacement_is_caught_by_its_hash(tmp_path, pinned):
    served = Served(pinned)
    assert fetch.ensure(tmp_path, "m", opener=served)[0]
    model = tmp_path / "models" / "m" / "onnx" / "model.onnx"
    model.write_bytes(b"X" * model.stat().st_size)
    fetch._VERIFIED.clear()                        # a new process
    assert fetch.ensure(tmp_path, "m", opener=served)[0]
    assert model.read_bytes() == pinned["https://m/model.onnx"]


def test_a_runtime_unpacked_before_the_tokenizer_was_added_is_unpacked_again(tmp_path, pinned):
    served = Served(pinned)
    assert fetch.ensure(tmp_path, "m", opener=served)[0]
    stamp = json.loads((tmp_path / "fetch.json").read_text())
    stamp["runtime"] = "%s/%s/%s" % fetch.runtime_key()          # the old stamp, no set
    (tmp_path / "fetch.json").write_text(json.dumps(stamp))
    import shutil
    shutil.rmtree(tmp_path / "runtime" / "sentencepiece")
    assert not fetch.ready(tmp_path, "m")
    assert fetch.ensure(tmp_path, "m", opener=served)[0]
    assert (tmp_path / "runtime" / "sentencepiece").is_dir()
