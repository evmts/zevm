// c6e0174: a worker-generated slash and an asset-generated flat URL bounced forever.
import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:http";
import { test } from "node:test";
import worker from "../src/index.js";

const origin = "https://zevm.sh";

test("a flat extensionless page belongs to ASSETS, including a dot in an ancestor", async () => {
    const page = await worker.fetch(new Request(origin + "/docs/v1.2/review"), {
        ASSETS: { fetch(request) {
            assert.equal(request.url, origin + "/v1.2/review");
            return new Response("canonical");
        } },
    });
    assert.equal(page.status, 200);
    assert.equal(await page.text(), "canonical");
});

test("HTTP clients reach flat and directory pages in one hop, even on HEAD", async (t) => {
    const visits = [];
    const reads = [];
    const assets = {
        fetch(request) {
            const { pathname, search } = new URL(request.url);
            reads.push(request.method + " " + pathname + search);
            // Mimic an asset service with both flat files and directory indexes.
            if (pathname === "/flat/" || pathname === "/flat.html" || pathname === "/dir") {
                const location = (pathname === "/dir" ? "/dir/" : "/flat") + search;
                return new Response(null, { status: 307, headers: { location } });
            }
            if (pathname !== "/flat" && pathname !== "/dir/") return new Response(null, { status: 404 });
            return new Response(request.method === "GET" ? pathname : null);
        },
    };
    const server = createServer(async (req, res) => {
        visits.push(req.method + " " + req.url);
        try {
            const request = new Request(base + req.url, { method: req.method });
            const response = await worker.fetch(request, { ASSETS: assets });
            res.writeHead(response.status, Object.fromEntries(response.headers));
            res.end(await response.text());
        } catch (error) {
            res.destroy(error);
        }
    });
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    t.after(() => new Promise(resolve => server.close(resolve)));
    const base = "http://127.0.0.1:" + server.address().port;
    for (const [from, to] of [["/flat.html", "/flat"], ["/flat/", "/flat"], ["/dir", "/dir/"]]) {
        for (const method of ["GET", "HEAD"]) {
            const query = "?lang=en&lang=fr&ref=%2F";
            const response = await fetch(base + "/docs" + from + query, { method });
            assert.equal(response.status, 200);
            assert.equal(response.url, base + "/docs" + to + query);
            assert.equal(await response.text(), method === "GET" ? to : "");
            // Work budget: a single redirect, one asset lookup per HTTP request.
            assert.deepEqual(visits.splice(0), [from, to].map(path => method + " /docs" + path + query));
            assert.deepEqual(reads.splice(0), [from, to].map(path => method + " " + path + query));
        }
    }
});

test("fuzz normalized asset redirects, status and suffix preservation (seed c6e0174)", async () => {
    let seed = 0xc6e0174;
    const pick = values => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return values[Math.floor(seed * values.length / 2 ** 32)];
    };
    for (let i = 0; i < 512; i++) {
        const parts = Array.from({ length: pick([1, 2, 5, 32, 128]) }, () =>
            pick(["guide", "v1.0", "docs-2", "%2F", "%20", "%E2%9C%93", "a+b"]));
        const path = "/" + parts.join("/");
        const directory = pick([true, false]);
        const source = path + (directory ? "" : ".html");
        const target = path + (directory ? "/" : "");
        const suffix = pick(["", "?q=%23&x=2", "?a=1&a=2#toc", "#ref", "?q=%2F"]);
        const location = pick([target, origin + target, "./" + parts.at(-1) + (directory ? "/" : "")]) + suffix;
        const status = pick([301, 302, 303, 307, 308]);
        const request = new Request(origin + "/docs" + source, { method: pick(["GET", "HEAD"]) });
        const result = await worker.fetch(request, {
            ASSETS: { fetch: () => new Response(null, { status, headers: { location } }) },
        });
        assert.equal(result.status, directory ? 301 : status, "case " + i);
        assert.equal(result.headers.get("location"), "/docs" + target + suffix, "case " + i);
    }
});
