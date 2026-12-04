// Serves crates.io to Cargo over plain HTTP on localhost.
// Some Windows shells cannot use schannel TLS for Cargo or curl, while Bun's
// TLS stack works. This mirrors the sparse index and the .crate files through
// Bun, so `cargo fetch` and Cargo builds work on such a machine.
//
//   bun scripts/crates-mirror.mjs [--port 8781]
//
// Then point Cargo at it (scripts/with-crates-mirror.sh does this for you):
//   [source.crates-io]
//   replace-with = "local"
//   [source.local]
//   registry = "sparse+http://127.0.0.1:8781/index/"
import { mkdirSync, existsSync } from 'node:fs';
import { dirname, join } from 'node:path';

const portArg = process.argv.indexOf('--port');
const port = portArg === -1 ? 8781 : Number(process.argv[portArg + 1]);
const cacheDir = join(import.meta.dir, '..', '.exact-toolchain', 'crates-cache');
mkdirSync(cacheDir, { recursive: true });

const text = (body, status = 200) =>
  new Response(body, { status, headers: { 'content-type': 'text/plain; charset=utf-8' } });

const upstream = async (url, path) => {
  const cached = join(cacheDir, path);
  if (existsSync(cached)) return new Response(Bun.file(cached));
  const reply = await fetch(url);
  if (!reply.ok) return text(`upstream ${reply.status} for ${url}`, reply.status === 404 ? 404 : 502);
  const bytes = new Uint8Array(await reply.arrayBuffer());
  mkdirSync(dirname(cached), { recursive: true });
  await Bun.write(cached, bytes);
  return new Response(bytes, { headers: { 'content-type': reply.headers.get('content-type') ?? 'application/octet-stream' } });
};

Bun.serve({
  port,
  hostname: '127.0.0.1',
  idleTimeout: 120,
  async fetch(request) {
    const url = new URL(request.url);
    const path = decodeURIComponent(url.pathname);
    if (path === '/index/config.json')
      return text(JSON.stringify({ dl: `http://127.0.0.1:${port}/crates/{crate}/{version}/download`, api: null }));
    if (path.startsWith('/index/')) {
      const sparse = path.slice('/index/'.length);
      return upstream(`https://index.crates.io/${sparse}`, join('index', sparse));
    }
    const crate = /^\/crates\/([^/]+)\/([^/]+)\/download$/.exec(path);
    if (crate) {
      const [, name, version] = crate;
      return upstream(
        `https://static.crates.io/crates/${name}/${name}-${version}.crate`,
        join('crates', `${name}-${version}.crate`),
      );
    }
    return text('not found', 404);
  },
});

const ready = { ok: true, port, cache: cacheDir };
console.log(JSON.stringify(ready));
