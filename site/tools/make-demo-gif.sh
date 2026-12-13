#!/bin/bash
# Requires Node 18+, Chrome and ffmpeg. No npm dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
export CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
ffmpeg="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"
scratch="${DEMO_SCRATCH:-/private/tmp/claude-501/-Users-alv/59270bfe-ddda-43fb-aff6-65fc83c413e7/scratchpad}"
mkdir -p "$scratch"
frames=$(mktemp -d "$scratch/ownscribe-frames.XXXXXXXX")
trap 'rm -r "$frames"' EXIT
export TMPDIR="$frames"
node --input-type=module - "$frames" <<'JS'
import { spawn } from 'node:child_process';
import { writeFile } from 'node:fs/promises';
import { once } from 'node:events';
import { pathToFileURL } from 'node:url';

const frames = process.argv[2];
const chrome = spawn(process.env.CHROME, [
  '--headless', '--no-first-run', '--no-default-browser-check', '--disable-background-networking',
  '--disable-extensions', '--disable-sync', '--disable-component-update', '--use-mock-keychain',
  '--force-color-profile=srgb', '--remote-debugging-pipe', '--user-data-dir='+frames+'/profile',
  'about:blank'
], {stdio: ['ignore', 'ignore', 'inherit', 'pipe', 'pipe']});

// Chrome DevTools Protocol over a local pipe, with no debugging port.
let buffer = '', id = 0, sessionId;
const pending = new Map();
chrome.stdio[4].setEncoding('utf8').on('data', chunk => {
  const messages = (buffer + chunk).split('\0');
  buffer = messages.pop();
  for (const json of messages) {
    const msg = JSON.parse(json);
    if (!pending.has(msg.id)) continue;
    const {resolve, reject} = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) reject(Error(msg.error.message));
    else resolve(msg.result);
  }
});
function send(method, params = {}) {
  return new Promise((resolve, reject) => {
    pending.set(++id, {resolve, reject});
    chrome.stdio[3].write(JSON.stringify({id, sessionId, method, params})+'\0');
  });
}
async function evaluate(expression) {
  const {result, exceptionDetails} = await send('Runtime.evaluate',
    {expression, awaitPromise: true, returnByValue: true});
  if (exceptionDetails) throw Error(exceptionDetails.exception?.description || exceptionDetails.text);
  return result.value;
}
try {
  const {targetId} = await send('Target.createTarget', {url:'about:blank'});
  ({sessionId} = await send('Target.attachToTarget', {targetId, flatten:true}));
  await send('Emulation.setDeviceMetricsOverride', {width:1000, height:920, deviceScaleFactor:1, mobile:false});
  await send('Emulation.setEmulatedMedia', {features:[
    {name:'prefers-color-scheme', value:'light'}, {name:'prefers-reduced-motion', value:'no-preference'}
  ]});
  await send('Page.navigate', {url:pathToFileURL('public/how-it-works/index.html').href});
  for (let i=0; i<100; i++) {
    if (await evaluate("document.readyState === 'complete' && !!document.querySelector('.demo')")) break;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  const clip = await evaluate(`(async () => {
    await document.fonts.ready;
    const demo = document.querySelector('.demo');
    const animations = demo.getAnimations({subtree:true});
    if (!animations.length) throw Error('Missing demo animation');
    animations.forEach(a => a.pause());
    window.seek = ms => animations.forEach(a => a.currentTime = ms);
    const {x,y,width,height} = demo.getBoundingClientRect();
    return {x:Math.round(x),y:Math.round(y),width,height,scale:1};
  })()`);
  // Sample the middle of each 50 ms interval to avoid keyframe boundaries.
  for (let i=0; i<140; i++) {
    await evaluate('seek('+(i*50+25)+')');
    const {data} = await send('Page.captureScreenshot', {clip, format:'png'});
    await writeFile(frames+'/'+String(i).padStart(3,'0')+'.png', Buffer.from(data,'base64'));
  }
} finally {
  const exit = once(chrome, 'exit');
  chrome.kill();
  await exit;
}
JS
"$ffmpeg" -hide_banner -loglevel error -framerate 20 -i "$frames/%03d.png" \
  -filter_complex 'split[frames][colors];[colors]palettegen=stats_mode=full[p];[frames][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle' \
  -loop 0 "$frames/demo.gif"
if (( $(wc -c < "$frames/demo.gif") > 2000000 )); then
  echo 'demo.gif exceeds 2 MB' >&2
  exit 1
fi
cp "$frames/demo.gif" public/demo.gif
wc -c public/demo.gif
