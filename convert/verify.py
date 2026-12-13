"""Transcribe WAV files with the converted Core ML models + a numpy RNN-T greedy decoder.

This mirrors exactly what the Swift app does, so it doubles as a reference for it.
"""

import json
import subprocess
import sys
import time
from pathlib import Path

import coremltools as ct
import numpy as np

D = Path(sys.argv[1])
meta = json.loads((D / "decoder.json").read_text())
cfg = meta.pop("_")
blob = np.fromfile(D / "decoder.bin", dtype=np.float32)
W = {k: blob[v["offset"]: v["offset"] + int(np.prod(v["shape"]))].reshape(v["shape"]) for k, v in meta.items()}
vocab = json.loads((D / "vocab.json").read_text())

mel_m = ct.models.MLModel(str(D / "Mel.mlpackage"), compute_units=ct.ComputeUnit.CPU_ONLY)
enc_m = {
    t: ct.models.MLModel(str(D / "Encoder.mlpackage"), function_name=f"t{t}", compute_units=ct.ComputeUnit.ALL)
    for t in cfg["buckets"]
}


def load(path):
    raw = subprocess.run(
        ["ffmpeg", "-nostdin", "-i", path, "-f", "f32le", "-ac", "1", "-ar", "16000", "-"],
        capture_output=True, check=True,
    ).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def sigmoid(x):
    return 1 / (1 + np.exp(-x))


def decode(proj, n):
    H, blank = cfg["hidden"], cfg["blank"]
    h = np.zeros(H, np.float32); c = np.zeros(H, np.float32)

    def step(tok, h, c):
        emb = np.zeros(H, np.float32) if tok is None else W["embed"][tok]
        g = W["w_ih"] @ emb + W["w_hh"] @ h + W["b"]
        i, f, gg, o = np.split(g, 4)
        c = sigmoid(f) * c + sigmoid(i) * np.tanh(gg)
        h = sigmoid(o) * np.tanh(c)
        return W["pred_w"] @ h + W["pred_b"], h, c

    pred, h2, c2 = step(None, h, c)
    out, t, sym = [], 0, 0
    while t < n:
        logits = W["out_w"] @ np.maximum(proj[t] + pred, 0) + W["out_b"]
        k = int(logits.argmax())
        if k == blank:
            t += 1; sym = 0
            continue
        out.append(k)
        h, c = h2, c2
        pred, h2, c2 = step(k, h, c)
        sym += 1
        if sym >= cfg["max_symbols"]:
            t += 1; sym = 0
    return "".join(vocab[i] for i in out if i > 0).replace("▁", " ").strip()


for f in sys.argv[2:]:
    audio = load(f)
    t0 = time.time()
    logmel = mel_m.predict({"audio": audio[None]})["logmel"]
    frames = logmel.shape[-1]
    bucket = next((b for b in cfg["buckets"] if b >= frames), None)
    assert bucket, "longer than 30 s"
    padded = np.zeros((1, 64, bucket), np.float32)
    padded[..., :frames] = logmel
    t1 = time.time()
    proj = enc_m[bucket].predict({"logmel": padded, "length": np.array([frames], np.int32)})["proj"][0]
    t2 = time.time()
    n = ((frames - 1) // 2 + 1 - 1) // 2 + 1
    text = decode(proj, n)
    t3 = time.time()
    print(f"{Path(f).name} {len(audio)/16000:.1f}s bucket={bucket} mel={1e3*(t1-t0):.0f}ms enc={1e3*(t2-t1):.0f}ms dec={1e3*(t3-t2):.0f}ms\n  {text}")
