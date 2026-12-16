import manifest from './weights.json';

const prefix = new URL(manifest.baseUrl).pathname;

function byteRange(header, size) {
  const match = /^bytes=(\d*)-(\d*)$/.exec(header);
  if (!match || !(match[1] || match[2])) return null;
  const start = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]));
  const end = match[1] && match[2] ? Math.min(size - 1, Number(match[2])) : size - 1;
  return start <= end ? { start, end } : null;
}

// Fetch one R2 object at a time. A resumed transfer may start or end inside
// any part; never materialize the complete file in the Worker's memory.
async function streamParts(bucket, name, file, start, end, output) {
  const stride = file.partBytes ?? file.bytes;
  try {
    while (start <= end) {
      const index = Math.floor(start / stride);
      const offset = start % stride;
      const length = Math.min(end - start + 1, stride - offset);
      const key = file.partBytes ? `${name}/${name}.part${String(index).padStart(3, '0')}` : name;
      const object = await bucket.get(key, { range: { offset, length } });
      if (!object || object.size !== Math.min(stride, file.bytes - index * stride)) {
        throw new Error('Missing or incomplete model part');
      }
      await object.body.pipeTo(output, { preventClose: true });
      start += length;
    }
    await output.close();
  } catch (error) {
    await output.abort(error);
  }
}

export default {
  async fetch(request, env) {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response(null, { status: 405, headers: { Allow: 'GET, HEAD' } });
    }
    const path = new URL(request.url).pathname;
    if (path === prefix || path === prefix + 'weights.json') return Response.json(manifest);
    const name = path.slice(prefix.length);
    if (!path.startsWith(prefix) || !Object.hasOwn(manifest.files, name)) {
      return new Response(null, { status: 404 });
    }
    const file = manifest.files[name];
    const etag = `"${file.sha256}"`;
    const headers = new Headers({
      'Accept-Ranges': 'bytes', 'Content-Type': 'application/octet-stream',
      'Content-Disposition': `attachment; filename="${name}"`,
      'Cache-Control': 'public, max-age=3600, no-transform', ETag: etag,
      'Link': `<${prefix}weights.json>; rel="describedby"`,
    });
    if (request.headers.get('If-None-Match') === etag) return new Response(null, { status: 304, headers });
    const range = request.headers.get('Range');
    const partial = request.method === 'GET' && range && (request.headers.get('If-Range') ?? etag) === etag;
    const slice = partial ? byteRange(range, file.bytes) : { start: 0, end: file.bytes - 1 };
    if (!slice) return new Response(null, { status: 416, headers: { 'Content-Range': `bytes */${file.bytes}` } });
    const { start, end } = slice;
    const length = end - start + 1;
    if (partial) headers.set('Content-Range', `bytes ${start}-${end}/${file.bytes}`);
    headers.set('Content-Length', String(length));
    if (request.method === 'HEAD') return new Response(null, { headers });
    const { readable, writable } = new FixedLengthStream(length);
    void streamParts(env.MODELS, name, file, start, end, writable);
    return new Response(readable, { headers, status: partial ? 206 : 200 });
  },
};
