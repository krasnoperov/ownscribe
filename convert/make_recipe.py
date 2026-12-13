"""Turn a converted Encoder.mlpackage into a weight-free recipe the app can rebuild on device.

The recipe holds the Core ML graph, the small non-learned constants (RoPE tables, index ranges,
blob headers) and a map: "bytes [offset, offset+n) of weight.bin = tensor X of the official
model.safetensors, as fp16, optionally transposed". No learned checkpoint weights are written,
except scalars that Core ML stores inline in the graph.

Usage: make_recipe.py MODEL_DIR COREML_DIR RECIPE_DIR REVISION
"""

import hashlib
import json
import shutil
import struct
import sys
from pathlib import Path

import numpy as np
from safetensors.numpy import load_file

model_dir, coreml_dir, out, revision = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
out.mkdir(parents=True, exist_ok=True)

pkg = coreml_dir / "Encoder.mlpackage"
weights = (pkg / "Data/com.apple.CoreML/weights/weight.bin").read_bytes()
st = load_file(str(model_dir / "model.safetensors"))


def sha(b):
    return hashlib.sha256(b).hexdigest()


def file_info(name):
    data = (model_dir / name).read_bytes()
    return {"sha256": sha(data), "size": len(data)}


# ---- index checkpoint tensors by their fp16 bytes (as stored and transposed)
index = {}
for name, a in st.items():
    a16 = np.ascontiguousarray(a.astype(np.float16))
    index.setdefault(sha(a16.tobytes()), (name, False))
    if a16.ndim == 2:
        index.setdefault(sha(np.ascontiguousarray(a16.T).tobytes()), (name, True))

# ---- walk the blob file: 64-byte header {u32 sentinel, u32 dtype, u64 size, u64 data offset}
fills, covered = [], []
pos = 64  # file header
while pos < len(weights):
    sentinel, dtype, size, data_off = struct.unpack_from("<IIQQ", weights, pos)
    assert sentinel == 0xDEADBEEF, hex(pos)
    blob = weights[data_off:data_off + size]
    hit = index.get(sha(blob)) if dtype == 1 else None  # 1 = fp16
    if hit:
        name, transpose = hit
        fills.append({"offset": data_off, "length": size, "tensor": name, "transpose": transpose})
        covered.append((data_off, data_off + size))
    pos = data_off + size
    pos += -pos % 64

# ---- everything not filled from the checkpoint is copied literally
literals, chunks, cursor, at = [], [], 0, 0
for start, end in sorted(covered) + [(len(weights), len(weights))]:
    if start > cursor:
        chunk = weights[cursor:start]
        literals.append({"offset": cursor, "length": len(chunk), "at": at})
        chunks.append(chunk)
        at += len(chunk)
    cursor = max(cursor, end)
(out / "literal.bin").write_bytes(b"".join(chunks))

filled = sum(f["length"] for f in fills)
print(f"weight.bin {len(weights)/1e6:.1f} MB: from checkpoint {filled/1e6:.1f} MB in {len(fills)} tensors, "
      f"literal {at/1e6:.2f} MB")

shutil.copy(pkg / "Data/com.apple.CoreML/model.mlmodel", out / "Encoder.mlmodel")
shutil.copy(pkg / "Manifest.json", out / "Manifest.json")
shutil.copytree(coreml_dir / "Mel.mlpackage", out / "Mel.mlpackage", dirs_exist_ok=True)

meta = json.loads((coreml_dir / "decoder.json").read_text())["_"]
h = "model.heads.e2e."
recipe = {
    "id": "gigaam-v4-rnnt",
    "title": "GigaAM-v4 RNN-T",
    "languages": ["ru", "en"],
    "license": "MIT",
    "source": {
        "repo": "ai-sage/GigaAM-v4",
        "revision": revision,
        "files": {f: file_info(f) for f in ("model.safetensors", "e2e_tokenizer.model")},
    },
    "encoder": {
        "weightSize": len(weights),
        "weightSha256": sha(weights),
        "fills": fills,
        "literals": literals,
        "buckets": meta["buckets"],
    },
    "decoder": {
        "blank": meta["blank"],
        "hidden": meta["hidden"],
        "maxSymbols": meta["max_symbols"],
        # name -> list of checkpoint tensors summed together
        "tensors": [
            ["embed", [h + "decoder.embed.weight"]],
            ["w_ih", [h + "decoder.lstm.weight_ih_l0"]],
            ["w_hh", [h + "decoder.lstm.weight_hh_l0"]],
            ["b", [h + "decoder.lstm.bias_ih_l0", h + "decoder.lstm.bias_hh_l0"]],
            ["pred_w", [h + "joint.pred.weight"]],
            ["pred_b", [h + "joint.pred.bias"]],
            ["out_w", [h + "joint.joint_net.1.weight"]],
            ["out_b", [h + "joint.joint_net.1.bias"]],
        ],
    },
    "tokenizer": "e2e_tokenizer.model",
}
(out / "recipe.json").write_text(json.dumps(recipe, indent=1))
print("recipe ->", out)
