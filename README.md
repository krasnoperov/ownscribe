# Ownscribe

<img src="app/Icon/icon-1024.png" width="128" align="right" alt="">

Push-to-talk dictation for macOS that runs entirely on your Mac's Neural Engine.
Hold a key, speak, release: the text appears in whatever app you are typing in.
Website: [ownscribe.krasnoperov.me](https://ownscribe.krasnoperov.me).

![Hold ⌥ Space, speak, release: the text is pasted at the cursor](site/public/demo.gif)

Built for one person, from parts that are now open to everyone: open speech models, Core ML and the
Neural Engine. The point is to pick the model that is best for *your* languages and compile it for *your* Mac.

## Why another dictation app

- **All of the hardware, none of the detours.** The models are compiled with Core ML for the Neural Engine of the
  Mac they run on, kept loaded and warm, and long dictation is recognised in the background while you speak.
  A phrase is text in tens of milliseconds (see below); the app itself takes about 30–150 MB of memory.
- **The words as spoken.** No filler-word removal, no rewriting, no "AI clean-up". The speech model knows best
  what was said; tidying the text is the job of whatever you paste it into, often a language model already.
- **Nothing leaves your Mac.** Not the audio, not the text, not usage statistics: there is no telemetry and no
  account. The network is used once, to download the model you choose from Hugging Face.

## Use

| | |
|---|---|
| Hold **⌥ Space** | record from the first instant, paste on release |
| Tap **⌥ Space** | hands-free; tap again, press **Return** or ■ to paste |
| **Esc** | cancel |

Settings keep to five lines: the shortcut (⌥ Space, or right ⌥, right ⌘ or Fn alone), the mode (Hold, Toggle or Auto, the default above), the model, sounds and open at login. The pill, history, tap length and other models sit behind More…

Sessions are capped at 20 minutes; long ones are recognised in the background as you speak.

### Glossary

Names and jargon the models mishear go in a plain text file, `~/Library/Application Support/Ownscribe/glossary.txt` (Settings → More… → Glossary → Edit… creates it). One term per line, as it should be written; after a colon, the ways it comes out instead:

```
Ownscribe: OnScribe, OnScripe
Claude Code: Cloud Code
Wrangler
```

Both models are nudged toward the terms while decoding, then the text is written with them: other spellings replaced, capitals restored. The file is read again whenever it changes, so an editor or an agent can tune it between dictations. To see what a term does, keep recordings (`defaults write me.krasnoperov.ownscribe saveRecordings -bool true`) and run them with and without it:

```sh
Ownscribe --transcribe ~/Library/Application\ Support/Ownscribe/Recordings/*.wav --model gigaam [--no-glossary | --glossary FILE]
OWNSCRIBE_TRACE_BIAS=1 Ownscribe --transcribe a.wav --model gigaam   # GigaAM: print each token the glossary changed
```

## Models

| | Parakeet Ultra (default) | GigaAM-v4 RNN-T |
|---|---|---|
| Languages | 25 European | Russian, English |
| Core ML | prebuilt by FluidInference, downloaded on first use | assembled on your Mac from the original weights |
| Per phrase | 36–113 ms | 14–50 ms |
| Licence | CC-BY-4.0 | MIT |

### The model is assembled, not shipped

Neither this repo nor the app contains model weights. The app ships a *recipe* for GigaAM
(`app/Recipes/gigaam-v4-rnnt`): the Core ML graph, 0.2 MB of constants (RoPE tables, blob headers) and
`recipe.json`, a map from each tensor of the official `model.safetensors` to its place in Core ML's `weight.bin`.

When GigaAM is chosen, the app:
1. downloads `model.safetensors` and the tokenizer from [ai-sage/GigaAM-v4](https://huggingface.co/ai-sage/GigaAM-v4)
   at a pinned revision and checks their sha256;
2. lays the tensors out by the map (fp16, transposed where needed) and checks the sha256 of the result: it is
   bit-for-bit the model that was verified against the PyTorch reference;
3. compiles it for this Mac into `~/Library/Application Support/Ownscribe/Models/` and deletes the download.

The first load compiles the model for the Neural Engine (about a minute); after that macOS caches it (~1 s).

## Build

Requires macOS 15+ on Apple Silicon and Xcode 26+ (Swift 6.2).

```sh
app/build.sh                                   # → app/build/Ownscribe.app
app/build/Ownscribe.app/Contents/MacOS/Ownscribe --install-model        # fetch and assemble GigaAM ahead of time
app/build/Ownscribe.app/Contents/MacOS/Ownscribe --transcribe a.wav     # command line, add --model gigaam
cd app && swift test                           # trigger logic: every key, mode and phase
```

The app needs Microphone and Accessibility access (to watch the trigger key and paste).
An ad-hoc signed build asks for Accessibility again after every rebuild.

## Rebuilding the recipe

Only needed to change the conversion. Needs [uv](https://docs.astral.sh/uv/) and ffmpeg.

```sh
REV=180301a192bb45bc2b2ca122e0d4aab24ffe7a96
mkdir -p models/gigaam-v4 && cd models/gigaam-v4
for f in config.json e2e_tokenizer.model raw_tokenizer.model modeling_gigaam.py vad_config.json vad.safetensors model.safetensors; do
  curl -sSLO "https://huggingface.co/ai-sage/GigaAM-v4/resolve/$REV/$f"; done
cd ../../convert
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python torch torchaudio coremltools "transformers<5" safetensors sentencepiece omegaconf hydra-core soundfile tqdm numpy
HF_HUB_OFFLINE=1 .venv/bin/python -I convert.py ../models/gigaam-v4 ../models/coreml     # PyTorch → Core ML
.venv/bin/python -I verify.py ../models/coreml some.wav                                    # reference decoder in numpy
.venv/bin/python -I make_recipe.py ../models/gigaam-v4 ../models/coreml ../app/Recipes/gigaam-v4-rnnt $REV
```

## Licences

Code: © 2026 Aleksei Krasnoperov, [GNU GPL v3 or later](LICENSE). Build it yourself for free; the signed, notarized build is how you support the project.

Models are not included; the app downloads them from their sources.
- [GigaAM-v4](https://huggingface.co/ai-sage/GigaAM-v4): MIT, © SberDevices. The recipe in `app/Recipes/gigaam-v4-rnnt`
  is derived from it and is distributed under the same terms.
- [Parakeet Ultra for Core ML](https://huggingface.co/FluidInference/parakeet-ultra-coreml): CC-BY-4.0, based on NVIDIA
  Parakeet TDT v3; loaded through [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0).
