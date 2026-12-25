// node serve.mjs [--port 8545] [--image chain.zimg]
// Local JSON-RPC server. With --image the chain resumes from the file and is
// written back on SIGINT, SIGTERM, or the experiment_saveImage method.
import { existsSync } from "node:fs";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { parseArgs } from "node:util";
import { Core, loadImage, saveImage } from "./chain-image.mjs";

const { values } = parseArgs({ options: { port: { type: "string", default: "8545" }, image: { type: "string" } } });
const LIMIT = 32 * 1024 * 1024;
const core = Core.load();
const file = values.image && resolve(values.image);
const chain = file && existsSync(file) ? core.resume(loadImage(file)) : core.boot();
const save = () => (file ? saveImage(file, chain.image()) : 0);

function reply(text) {
  let request;
  try { request = JSON.parse(text); } catch { return chain.rpc(text || "{"); }
  if (request?.method !== "experiment_saveImage") return chain.rpc(text);
  return JSON.stringify({ jsonrpc: "2.0", id: request.id ?? null, result: { bytes: save() } });
}
const server = createServer((request, response) => {
  // A JSON content type forces a CORS preflight, which is never granted, so
  // web pages cannot drive the local chain.
  if (request.method !== "POST" || !/^application\/json\b/i.test(request.headers["content-type"] ?? "")) {
    response.writeHead(415).end();
    return;
  }
  const chunks = [];
  let size = 0;
  request.on("data", (chunk) => {
    size += chunk.length;
    if (size > LIMIT) request.destroy();
    else chunks.push(chunk);
  });
  request.on("end", () => {
    try {
      const body = reply(Buffer.concat(chunks).toString());
      if (body === null) response.writeHead(204).end();
      else response.writeHead(200, { "content-type": "application/json" }).end(body);
    } catch (error) {
      response.writeHead(500, { "content-type": "application/json" })
        .end(JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32603, message: error.message } }));
    }
  });
});
server.listen(Number(values.port), "127.0.0.1", () => {
  console.log(`listening on http://127.0.0.1:${server.address().port} (${process.platform}-${process.arch})`);
});
for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => {
  save();
  process.exit(0);
});
