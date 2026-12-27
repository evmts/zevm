const DOCS_PATH_PREFIX = "/docs";

const SECURITY_HEADERS = {
    "x-content-type-options": "nosniff",
    "referrer-policy": "no-referrer",
    "x-frame-options": "SAMEORIGIN",
};

function withSecurityHeaders(response, extra = {}) {
    const headers = new Headers(response.headers);
    for (const [k, v] of Object.entries(SECURITY_HEADERS)) {
        if (!headers.has(k)) headers.set(k, v);
    }
    for (const [k, v] of Object.entries(extra)) {
        headers.set(k, v);
    }
    return new Response(response.body, {
        status: response.status,
        statusText: response.statusText,
        headers,
    });
}

export default {
    async fetch(request, env) {
        const url = new URL(request.url);
        if (url.pathname === "/" || url.pathname === "") {
            const redirectUrl = new URL(request.url);
            redirectUrl.pathname = DOCS_PATH_PREFIX;
            redirectUrl.search = "";
            return Response.redirect(redirectUrl, 302);
        }
        // Serve llms.txt and llms-full.txt directly at both root and /docs/
        // so Smithers Cloud Docs tab and MCP docs_list work without redirects.
        if (url.pathname === "/llms.txt" || url.pathname === "/llms-full.txt") {
            return serveTextAsset(request, env, url.pathname, "text/plain; charset=utf-8");
        }
        if (url.pathname === DOCS_PATH_PREFIX) {
            return withSecurityHeaders(await serveAsset(request, env, "/"));
        }
        if (url.pathname.startsWith(`${DOCS_PATH_PREFIX}/`)) {
            if (url.pathname === `${DOCS_PATH_PREFIX}/404` || url.pathname === `${DOCS_PATH_PREFIX}/404/`) {
                return new Response("Not found", { status: 404, headers: SECURITY_HEADERS });
            }
            const assetPath = url.pathname.slice(DOCS_PATH_PREFIX.length) || "/";
            if (assetPath === "/llms.txt" || assetPath === "/llms-full.txt") {
                return serveTextAsset(request, env, assetPath, "text/plain; charset=utf-8");
            }
            if (assetPath.endsWith(".md")) {
                return serveTextAsset(request, env, assetPath, "text/markdown; charset=utf-8");
            }
            const response = await serveAsset(request, env, assetPath);
            return response.status === 404
                ? new Response("Not found", { status: 404, headers: SECURITY_HEADERS })
                : withSecurityHeaders(restoreDocsPrefix(response, url, assetPath));
        }
        if (isExportAssetPath(url.pathname)) {
            return withSecurityHeaders(await serveAsset(request, env, url.pathname));
        }
        if (request.method === "GET" || request.method === "HEAD") {
            const redirectUrl = new URL(request.url);
            redirectUrl.pathname = `${DOCS_PATH_PREFIX}${url.pathname}`;
            return Response.redirect(redirectUrl, 301);
        }
        return new Response("Not found", { status: 404, headers: SECURITY_HEADERS });
    },
};

function isExportAssetPath(pathname) {
    return (pathname.startsWith("/_astro/") ||
        pathname.startsWith("/pagefind/") ||
        pathname.startsWith("/raw/") ||
        pathname === "/favicon.svg" ||
        pathname === "/sitemap-index.xml" ||
        pathname === "/sitemap-0.xml");
}

// ASSETS sees paths without /docs, so put the prefix back on its redirects.
function restoreDocsPrefix(response, url, assetPath) {
    const location = response.headers.get("location");
    if (!location || response.status < 300 || response.status >= 400) return response;
    const assetUrl = new URL(url);
    assetUrl.pathname = assetPath;
    const target = new URL(location, assetUrl);
    if (
        target.origin !== url.origin ||
        target.pathname === DOCS_PATH_PREFIX ||
        target.pathname.startsWith(`${DOCS_PATH_PREFIX}/`)
    ) {
        return response;
    }
    const headers = new Headers(response.headers);
    headers.set("location", `${DOCS_PATH_PREFIX}${target.pathname}${target.search}${target.hash}`);
    // Keep the permanent redirect for adding a directory's trailing slash.
    const status = target.pathname === `${assetPath}/` ? 301 : response.status;
    return new Response(response.body, { status, headers });
}

function serveAsset(request, env, pathname) {
    const assetUrl = new URL(request.url);
    assetUrl.pathname = pathname;
    return env.ASSETS.fetch(new Request(assetUrl, request));
}

async function serveTextAsset(request, env, pathname, contentType) {
    const response = await serveAsset(request, env, pathname);
    if (response.status === 404) {
        return new Response("Not found", { status: 404, headers: SECURITY_HEADERS });
    }
    return withSecurityHeaders(response, {
        "content-type": contentType,
        "access-control-allow-origin": "*",
    });
}
