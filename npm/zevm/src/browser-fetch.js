const timedOut = Symbol("upstream timeout");
const tooLarge = Symbol("upstream response too large");

// Each descriptor is consumed once. The reactor retains its outcome for replay,
// including failed fetches whose server-side effects may already have occurred.
export async function fetchExchange(fetcher, request, signal, beaconQuery) {
  signal.throwIfAborted();
  const controller = new AbortController();
  const close = () => controller.abort(signal.reason);
  signal.addEventListener("abort", close, { once: true });

  const stop = () => controller.abort(timedOut);
  const deadline = setTimeout(stop, request.total_timeout_ms);
  let idle;
  const progress = () => {
    clearTimeout(idle);
    idle = setTimeout(stop, request.idle_timeout_ms);
  };
  progress();

  let onAbort;
  const aborted = new Promise((_, reject) => {
    onAbort = () => reject(controller.signal.reason);
    controller.signal.addEventListener("abort", onAbort, { once: true });
  });
  try {
    return await Promise.race([
      aborted,
      fetchResponse(fetcher, request, controller.signal, beaconQuery, progress),
    ]);
  } catch (error) {
    if (signal.aborted) throw signal.reason;
    controller.abort(error);
    const status = error === timedOut ? -2 : error === tooLarge ? -1 : 0;
    return { status, headers: [], body: new Uint8Array() };
  } finally {
    clearTimeout(deadline);
    clearTimeout(idle);
    signal.removeEventListener("abort", close);
    controller.signal.removeEventListener("abort", onAbort);
  }
}

async function fetchResponse(fetcher, request, signal, beaconQuery, progress) {
  const url = new URL(request.url);
  if (request.method === "GET") {
    for (const [name, value] of beaconQuery) url.searchParams.append(name, value);
  }
  const headers = new Headers();
  for (const { name, value } of request.headers) headers.append(name, value);
  if (!headers.has("accept")) headers.set("accept", "application/json");
  const response = await fetcher(url.href, {
    method: request.method,
    headers,
    body: request.method === "POST" ? request.body : undefined,
    redirect: "error",
    signal,
  });
  signal.throwIfAborted();
  progress();
  if (!Number.isInteger(response.status) || response.status < 200 || response.status > 599) {
    throw new Error("Invalid upstream HTTP status");
  }
  const body = await readBody(response, request.max_response_bytes, signal, progress);
  const responseHeaders = [];
  if (request.method === "GET") {
    let headerBytes = 0;
    response.headers?.forEach((value, name) => {
      const lower = name.toLowerCase();
      if (lower !== "eth-consensus-version" && lower !== "consensus_version") return;
      headerBytes += lower.length + value.length + 16;
      if (headerBytes > 64 * 1024) throw tooLarge;
      responseHeaders.push({ name: lower, value });
    });
  }
  return { status: response.status, headers: responseHeaders, body };
}

async function readBody(response, limit, signal, progress) {
  if (!response.body?.getReader) {
    const body = new Uint8Array(await response.arrayBuffer());
    if (body.byteLength > limit) throw tooLarge;
    return body;
  }

  const reader = response.body.getReader();
  const cancel = () => { void reader.cancel().catch(() => {}); };
  signal.addEventListener("abort", cancel, { once: true });
  let complete = false;
  try {
    const chunks = [];
    let size = 0;
    while (true) {
      signal.throwIfAborted();
      const { done, value } = await reader.read();
      signal.throwIfAborted();
      if (done) break;
      size += value.byteLength;
      if (size > limit) throw tooLarge;
      progress();
      chunks.push(value);
    }
    complete = true;
    const body = new Uint8Array(size);
    let offset = 0;
    for (const chunk of chunks) {
      body.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return body;
  } finally {
    signal.removeEventListener("abort", cancel);
    if (!complete) cancel();
    reader.releaseLock();
  }
}
