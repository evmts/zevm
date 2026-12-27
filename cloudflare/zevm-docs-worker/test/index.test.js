import assert from "node:assert/strict";
import { test } from "node:test";
import worker from "../src/index.js";

const origin = "https://zevm.sh";
function get(path, fetch, method = "GET") {
    return worker.fetch(new Request(origin + path, { method }), { ASSETS: { fetch } });
}

for (const method of ["GET", "HEAD"]) {
    test(`${method} flat HTML canonicalizes once under /docs`, async () => {
        function assets(request) {
            const url = new URL(request.url);
            assert.equal(request.method, method);
            if (url.pathname === "/review/example.html") {
                return Response.redirect(origin + "/review/example?lang=en", 307);
            }
            assert.equal(url.pathname, "/review/example");
            return new Response(method === "HEAD" ? null : "Example");
        }
        const result = await get("/docs/review/example.html?lang=en", assets, method);
        assert.equal(result.status, 307);
        const path = result.headers.get("location");
        assert.equal(path, "/docs/review/example?lang=en");
        const page = await get(path, assets, method);
        assert.equal(page.status, 200);
        assert.equal(await page.text(), method === "HEAD" ? "" : "Example");
    });
}

test("directory redirect keeps the query and stays permanent", async () => {
    const response = await get("/docs/guide?x=1", () =>
        new Response(null, { status: 307, headers: { location: "/guide/?x=1" } }));
    assert.equal(response.status, 301);
    assert.equal(response.headers.get("location"), "/docs/guide/?x=1");
});

test("relative asset locations resolve from the stripped path", async () => {
    const response = await get("/docs/dir/index.html", () =>
        new Response(null, { status: 307, headers: { location: "./" } }));
    assert.equal(response.headers.get("location"), "/docs/dir/");
});

for (const location of [origin + "/docs/guide/", "https://example.org/guide/"]) {
    test(`preserves redirect to ${location}`, async () => {
        const response = await get("/docs/old", () => Response.redirect(location, 302));
        assert.equal(response.status, 302);
        assert.equal(response.headers.get("location"), location);
    });
}

test("missing pages return 404 directly", async () => {
    const response = await get("/docs/missing", () => new Response(null, { status: 404 }));
    assert.equal(response.status, 404);
    assert.equal(await response.text(), "Not found");
});
