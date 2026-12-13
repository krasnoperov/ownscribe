#!/bin/bash
# Render scene.html to an MP4 with a voice track.
#   make-video.sh VOICE.wav "recognised text" OUT.mp4 TERM.json
# TERM.json is Claude Code's real screen before and after the paste, captured from a tmux pane
# (tmux capture-pane -e -p) and converted with ansi2html.py.
# The wave in the pill follows the voice: one level per 1/30 s, computed here.
# Requires Node 18+, Chrome and ffmpeg. No npm dependencies.
set -euo pipefail
cd "$(dirname "$0")"
voice=$1 text=$2 out=$3 term=$4
export CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
work=$(mktemp -d "${TMPDIR:-/tmp}/ownscribe-video.XXXXXXXX")
trap 'rm -r "$work"' EXIT
ffmpeg -loglevel error -y -i "$voice" -af "highpass=f=70,loudnorm=I=-16:TP=-1.5:LRA=11" -ar 48000 -ac 2 "$work/voice.wav"
ffmpeg -loglevel error -y -i "$voice" -f f32le -ac 1 -ar 16000 "$work/voice.f32"
node --input-type=module - "$work" "$text" "$PWD/scene.html" "$term" <<'JS'
import { spawn } from 'node:child_process';
import { readFile, writeFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
const [work, text, scene, termFile] = process.argv.slice(2);
const term = await readFile(termFile, 'utf8');

// Loudness per video frame, scaled so speech fills the wave.
const pcm = new Float32Array((await readFile(work + '/voice.f32')).buffer.slice(0));
const hop = 16000 / 30, rms = [];
for (let i = 0; i < pcm.length; i += hop) {
  let s = 0, n = 0;
  for (let j = Math.floor(i); j < Math.min(pcm.length, i + hop); j++, n++) s += pcm[j] * pcm[j];
  rms.push(Math.sqrt(s / Math.max(1, n)));
}
const top = [...rms].sort((a, b) => a - b)[Math.floor(rms.length * 0.97)] || 1;
const levels = rms.map(v => Math.round(Math.min(1, v / top) ** 0.7 * 1000) / 1000);

const chrome = spawn(process.env.CHROME, ['--headless', '--no-first-run', '--no-default-browser-check',
  '--disable-extensions', '--force-color-profile=srgb', '--remote-debugging-pipe',
  '--user-data-dir=' + work + '/profile', 'about:blank'], {stdio: ['ignore', 'ignore', 'inherit', 'pipe', 'pipe']});
let buffer = '', id = 0, sessionId;
const pending = new Map();
chrome.stdio[4].setEncoding('utf8').on('data', chunk => {
  const msgs = (buffer + chunk).split('\0'); buffer = msgs.pop();
  for (const m of msgs.map(JSON.parse)) if (pending.has(m.id)) {
    const {resolve, reject} = pending.get(m.id); pending.delete(m.id);
    m.error ? reject(Error(m.error.message)) : resolve(m.result);
  }
});
const send = (method, params = {}) => new Promise((resolve, reject) => {
  pending.set(++id, {resolve, reject});
  chrome.stdio[3].write(JSON.stringify({id, sessionId, method, params}) + '\0');
});
const evaluate = async e => (await send('Runtime.evaluate', {expression: e, awaitPromise: true, returnByValue: true})).result.value;
try {
  const {targetId} = await send('Target.createTarget', {url: 'about:blank'});
  ({sessionId} = await send('Target.attachToTarget', {targetId, flatten: true}));
  await send('Emulation.setDeviceMetricsOverride', {width: 1920, height: 1080, deviceScaleFactor: 1, mobile: false});
  await send('Page.addScriptToEvaluateOnNewDocument', {source:
    `window.LEVELS = ${JSON.stringify(levels)}; window.TEXT = ${JSON.stringify(text)}; window.TERM = ${term};`});
  await send('Page.enable');
  await send('Page.navigate', {url: pathToFileURL(scene).href});
  await new Promise(r => setTimeout(r, 1200));
  const duration = await evaluate('document.fonts.ready.then(() => window.DURATION)');
  const frames = Math.ceil(duration * 30);
  for (let f = 0; f < frames; f++) {
    await evaluate(`window.render(${f / 30})`);
    const {data} = await send('Page.captureScreenshot', {format: 'png'});
    await writeFile(`${work}/f${String(f).padStart(5, '0')}.png`, Buffer.from(data, 'base64'));
  }
  await writeFile(work + '/frames.txt', String(frames));
} finally { chrome.kill(); }
JS
# The voice starts at VOICE (1.25 s) in scene.html.
ffmpeg -loglevel error -y -framerate 30 -i "$work/f%05d.png" -itsoffset 1.25 -i "$work/voice.wav" \
  -map 0:v -map 1:a -c:v libx264 -pix_fmt yuv420p -profile:v high -crf 18 -r 30 \
  -c:a aac -b:a 256k -ar 48000 -af apad -shortest -movflags +faststart "$out"
echo "wrote $out"
