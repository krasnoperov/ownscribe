// Static assets answer every request whole. Safari plays a video only from a server that answers
// byte ranges, so the video comes through here (and only the video: see run_worker_first).
export default {
  async fetch(request, env) {
    const asset = await env.ASSETS.fetch(new Request(request.url, {method: 'GET'}));
    if (!asset.ok) return asset;
    const body = await asset.arrayBuffer(), size = body.byteLength;
    const headers = new Headers(asset.headers);
    headers.set('Accept-Ranges', 'bytes');
    headers.delete('Content-Encoding');
    const range = /^bytes=(\d*)-(\d*)$/.exec(request.headers.get('Range') || '');
    let status = 200, start = 0, end = size - 1;
    if (range && (range[1] || range[2])) {
      if (range[1]) { start = +range[1]; if (range[2]) end = Math.min(+range[2], size - 1); }
      else start = Math.max(0, size - +range[2]);   // the last N bytes
      if (start > end || start >= size) {
        headers.set('Content-Range', `bytes */${size}`);
        return new Response(null, {status: 416, headers});
      }
      status = 206;
      headers.set('Content-Range', `bytes ${start}-${end}/${size}`);
    }
    headers.set('Content-Length', String(end - start + 1));
    return new Response(request.method === 'HEAD' ? null : body.slice(start, end + 1), {status, headers});
  },
};
