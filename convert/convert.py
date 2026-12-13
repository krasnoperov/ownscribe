"""Convert official GigaAM-v4 (RNN-T, e2e head) into Core ML + raw decoder weights.

Outputs (in OUT dir):
  Mel.mlpackage      audio [1, N] float32 -> logmel [1, 64, F]   (fp32, CPU)
  Encoder.mlpackage  logmel [1, 64, T], length [1] -> proj [1, T/4, 320]  (fp16, ANE)
  decoder.bin        float32 weights of the e2e prediction + joint network
  decoder.json       shapes/offsets of the tensors in decoder.bin
  vocab.json         id -> sentencepiece piece
"""

import json
import sys
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torchaudio
from torch import nn
from transformers import AutoModel
from coremltools.converters.mil.frontend.torch import ops as _ops
from coremltools.converters.mil.frontend.torch.torch_op_registry import _TORCH_OPS_REGISTRY

# `a | b` on bool masks traces as aten::__or__, which coremltools does not map.
_TORCH_OPS_REGISTRY.set_func_by_name(_ops.logical_or, "or")


def _clamp(fn):
    def conv(context, node):
        x, y = _ops._get_inputs(context, node, expected=2)
        if x.dtype != y.dtype:
            y = _ops.mb.cast(x=y, dtype=ct.converters.mil.mil.types.builtin_to_string(x.dtype))
        context.add(fn(x=x, y=y, name=node.name))
    return conv


def _int(context, node):
    # aten::Int on a constant [1]-shaped tensor: coremltools 9.0 only folds 0-d arrays.
    x = _ops._get_inputs(context, node, expected=1)[0]
    if x.can_be_folded_to_const() and np.size(x.val) == 1:
        context.add(_ops.mb.const(val=np.int32(np.asarray(x.val).reshape(-1)[0]), name=node.name))
    else:
        _ops._int(context, node)


_TORCH_OPS_REGISTRY.set_func_by_name(_int, "int")

# clamp_min/max with a scalar of another dtype (int lengths vs float literal).
_TORCH_OPS_REGISTRY.set_func_by_name(_clamp(_ops.mb.maximum), "clamp_min")
_TORCH_OPS_REGISTRY.set_func_by_name(_clamp(_ops.mb.minimum), "clamp_max")

MODEL_DIR = Path(sys.argv[1])
OUT = Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)

# Encoder buckets in mel frames (10 ms each). Multiples of 8 so no internal padding is needed.
BUCKETS = [304, 504, 1008, 2000, 3000]

torch.manual_seed(0)
wrapper = AutoModel.from_pretrained(
    str(MODEL_DIR), trust_remote_code=True, local_files_only=True, device="cpu"
).eval()
model = wrapper.model
head = model.heads["e2e"]

for m in model.modules():
    if hasattr(m, "torch_sdpa_attn"):
        m.torch_sdpa_attn = False  # explicit masked softmax: simpler graph for Core ML


def _orthogonal_forward(self, x, transpose=False):
    # Same maths as OrthogonalLinear.forward, but the scale multiplies the output instead of
    # the weight, so the converted weight stays byte-identical to the checkpoint tensor and the
    # app can rebuild it from the official safetensors on device.
    weight = self.weight.t() if transpose else self.weight
    return nn.functional.linear(x, weight, None) * self.weight_scale


for m in model.modules():
    if type(m).__name__ == "OrthogonalLinear":
        type(m).forward = _orthogonal_forward
        break


# ---------------------------------------------------------------- Mel frontend
pp = model.preprocessor
mel_tf = pp.featurizer[0]
N_FFT, HOP = mel_tf.n_fft, mel_tf.hop_length
assert not pp.center


class Mel(nn.Module):
    def __init__(self):
        super().__init__()
        window = mel_tf.spectrogram.window.float()
        n = torch.arange(N_FFT).float()
        k = torch.arange(N_FFT // 2 + 1).float()
        ang = 2 * torch.pi * k[:, None] * n[None] / N_FFT
        self.register_buffer("cos", (torch.cos(ang) * window)[:, None, :])
        self.register_buffer("sin", (-torch.sin(ang) * window)[:, None, :])
        self.register_buffer("fb", mel_tf.mel_scale.fb.T.float().contiguous())  # [64, 161]

    def forward(self, audio):
        x = audio[:, None, :]
        re = nn.functional.conv1d(x, self.cos, stride=HOP)
        im = nn.functional.conv1d(x, self.sin, stride=HOP)
        power = re * re + im * im  # [1, 161, F]
        mel = torch.matmul(self.fb, power)  # [1, 64, F]
        return torch.log(torch.clamp(mel, 1e-9, 1e9))


mel = Mel().eval()
probe = torch.randn(1, 48000) * 0.1
with torch.no_grad():
    ref = pp(probe, torch.tensor([48000]))[0]
    got = mel(probe)
print("mel max abs diff vs torchaudio:", (ref - got).abs().max().item())

traced_mel = torch.jit.trace(mel, probe)
mel_ml = ct.convert(
    traced_mel,
    inputs=[ct.TensorType("audio", shape=(1, ct.RangeDim(N_FFT, 16000 * 60, 48000)), dtype=np.float32)],
    outputs=[ct.TensorType("logmel", dtype=np.float32)],
    compute_precision=ct.precision.FLOAT32,
    compute_units=ct.ComputeUnit.CPU_ONLY,
    minimum_deployment_target=ct.target.macOS15,
)
mel_ml.save(str(OUT / "Mel.mlpackage"))


# ---------------------------------------------------------------- Encoder
class Encoder(nn.Module):
    def __init__(self):
        super().__init__()
        self.encoder = model.encoder
        self.proj = head.joint.enc

    def forward(self, logmel, length):
        encoded, _ = self.encoder(logmel, length)  # [1, 768, T']
        return self.proj(encoded.transpose(1, 2))  # [1, T', 320]


enc = Encoder().eval()
tmp = OUT / "_buckets"
tmp.mkdir(exist_ok=True)
desc = ct.utils.MultiFunctionDescriptor()
for T in BUCKETS:
    ex = (torch.randn(1, 64, T), torch.tensor([T - 37], dtype=torch.int32))
    with torch.no_grad():
        traced = torch.jit.trace(enc, ex, check_trace=False)
    m = ct.convert(
        traced,
        inputs=[
            ct.TensorType("logmel", shape=(1, 64, T), dtype=np.float32),
            ct.TensorType("length", shape=(1,), dtype=np.int32),
        ],
        outputs=[ct.TensorType("proj", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
        minimum_deployment_target=ct.target.macOS15,
    )
    path = tmp / f"enc_{T}.mlpackage"
    m.save(str(path))
    desc.add_function(str(path), src_function_name="main", target_function_name=f"t{T}")
    print("encoder bucket", T, "ok")
desc.default_function_name = f"t{BUCKETS[-1]}"
ct.utils.save_multifunction(desc, str(OUT / "Encoder.mlpackage"))


# ---------------------------------------------------------------- Decoder weights
lstm = head.decoder.lstm
assert lstm.num_layers == 1
tensors = {
    "embed": head.decoder.embed.weight,  # [1025, 320]
    "w_ih": lstm.weight_ih_l0,  # [1280, 320]  gates i,f,g,o
    "w_hh": lstm.weight_hh_l0,  # [1280, 320]
    "b": lstm.bias_ih_l0 + lstm.bias_hh_l0,  # [1280]
    "pred_w": head.joint.pred.weight,  # [320, 320]
    "pred_b": head.joint.pred.bias,
    "out_w": head.joint.joint_net[1].weight,  # [1025, 320]
    "out_b": head.joint.joint_net[1].bias,
}
meta, blobs, offset = {}, [], 0
for name, t in tensors.items():
    a = t.detach().float().contiguous().numpy()
    meta[name] = {"shape": list(a.shape), "offset": offset}
    blobs.append(a.tobytes())
    offset += a.size
(OUT / "decoder.bin").write_bytes(b"".join(blobs))
meta["_"] = {
    "blank": head.decoder.blank_id,
    "hidden": head.decoder.pred_hidden,
    "max_symbols": model.decodings["e2e"].max_symbols,
    "buckets": BUCKETS,
    "hop": HOP,
    "n_fft": N_FFT,
}
(OUT / "decoder.json").write_text(json.dumps(meta, indent=1))

tok = model.decodings["e2e"].tokenizer.model
(OUT / "vocab.json").write_text(
    json.dumps([tok.id_to_piece(i) for i in range(tok.get_piece_size())], ensure_ascii=False)
)
print("done ->", OUT)
