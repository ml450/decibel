// Decibel relay: a mailbox for Macs syncing over the internet.
//
// Each box is a 64-hex-digit name the Macs work out between them (hashes of a pairing code, or of the key
// two paired Macs share) and holds bytes they sealed themselves. The relay never sees a key, a code or a
// file in the clear: it keeps what it's given for a while and hands it back.

const MAX_BYTES = 1_900_000;            // D1 keeps up to 2 MB a row
const DEFAULT_TTL = 60 * 24 * 3600;     // a file nobody updates goes after 60 days
const MAX_TTL = 90 * 24 * 3600;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const match = url.pathname.match(/^\/v1\/box\/([0-9a-f]{64})$/);
    if (!match) return new Response("Decibel relay\n", { status: url.pathname === "/" ? 200 : 404 });
    const id = match[1];
    const now = Math.floor(Date.now() / 1000);
    try {
      switch (request.method) {
        case "GET": return await get(env, id, now, request);
        case "PUT": return await put(env, id, now, request, url);
        case "DELETE":
          await run(env, () => env.DB.prepare("DELETE FROM box WHERE id = ?").bind(id).run());
          return new Response(null, { status: 204 });
        default: return new Response(null, { status: 405 });
      }
    } catch (error) {
      return new Response(String(error), { status: 500 });
    }
  },
};

async function get(env, id, now, request) {
  const row = await run(env, () =>
    env.DB.prepare("SELECT body, at FROM box WHERE id = ? AND expires > ?").bind(id, now).first());
  if (!row) return new Response(null, { status: 404 });
  const etag = `"${row.at}"`;
  if (request.headers.get("If-None-Match") === etag) return new Response(null, { status: 304, headers: { ETag: etag } });
  return new Response(new Uint8Array(row.body), {
    headers: { "Content-Type": "application/octet-stream", ETag: etag, "Cache-Control": "no-store" },
  });
}

async function put(env, id, now, request, url) {
  const body = await request.arrayBuffer();
  if (body.byteLength === 0 || body.byteLength > MAX_BYTES) return new Response(null, { status: 413 });
  const ttl = Math.min(Math.max(parseInt(url.searchParams.get("ttl") ?? "", 10) || DEFAULT_TTL, 60), MAX_TTL);
  // Milliseconds, so two writes in the same second still read as different.
  const at = Date.now();
  await run(env, () => env.DB.prepare("INSERT OR REPLACE INTO box (id, body, at, expires) VALUES (?, ?, ?, ?)")
    .bind(id, body, at, now + ttl).run());
  // Now and then, clear out what's expired.
  if (Math.random() < 0.02) await env.DB.prepare("DELETE FROM box WHERE expires <= ?").bind(now).run();
  return new Response(null, { status: 204, headers: { ETag: `"${at}"` } });
}

/// Runs a query, making the table first if this is a new database.
async function run(env, query) {
  try {
    return await query();
  } catch (error) {
    if (!String(error).includes("no such table")) throw error;
    await env.DB.prepare(
      "CREATE TABLE IF NOT EXISTS box (id TEXT PRIMARY KEY, body BLOB NOT NULL, at INTEGER NOT NULL, expires INTEGER NOT NULL)"
    ).run();
    return await query();
  }
}
