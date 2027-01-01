import assert from "node:assert/strict";
import { test } from "node:test";
import { docsLinks } from "./docs-links.mjs";

const content = new URL("./src/content/docs/", import.meta.url);

function anchorVisitor(source) {
  const plugin = docsLinks({ fileURL: new URL(source, content) });
  const rule = plugin.element.find(({ filter }) => filter.includes("a"));
  return (href) => {
    const node = { type: "element", tagName: "a", properties: { href } };
    rule.visit(node, {
      setProperty(target, key, value) {
        assert.equal(target, node);
        assert.equal(key, "href");
        target.properties[key] = value;
      },
    });
    return node.properties.href;
  };
}

// Generate source spellings from known page routes, without parsing URLs or stripping extensions.
function* pageVariants() {
  const pages = [
    ["overview", "overview/"],
    ["index", ""],
    ["reindex", "reindex/"],
    ["index/start", "index/start/"],
    ["v1.2/index", "v1.2/"],
  ];
  for (const [page, route] of pages) {
    for (const extension of ["", ".md", ".mdx"]) {
      for (const suffix of ["", "?mode=full", "#start", "?from=a%2Fb&n=1#part%202"]) {
        yield [page + extension + suffix, route + suffix];
      }
    }
  }
}

test("relative pages resolve from the source file and links above the collection stay untouched", () => {
  // Each row lists the published directories reachable by climbing 0, 1, ... levels.
  const sources = [
    ["index.mdx", ["/docs/"]],
    ["reference/benchmarks.mdx", ["/docs/reference/", "/docs/"]],
    ["specs/internal/light-mode-semantics.md", ["/docs/specs/internal/", "/docs/specs/", "/docs/"]],
  ];
  const prefixes = ["./", "../", "../../", "../../../"];

  for (const [source, ancestors] of sources) {
    const rewrite = anchorVisitor(source);
    for (const [up, prefix] of prefixes.entries()) {
      for (const detour of ["", "draft/../"]) {
        for (const [target, route] of pageVariants()) {
          const href = prefix + detour + target;
          const actual = rewrite(href);
          const context = `${source} → ${href}`;
          if (up < ancestors.length) {
            assert.equal(actual, ancestors[up] + route, context);
            assert.equal(rewrite(actual), actual, `second pass on ${context}`);
          } else {
            assert.equal(actual, href, context);
          }
        }
      }
    }
  }
});

test("a nested cross-section link reaches its heading under both browser bases", () => {
  const rewrite = anchorVisitor("reference/json-rpc/verified-light-mode-reads.mdx");
  const href = rewrite("../../quickstart/run-light-mode#3-check-readiness-with-zevm_lightsyncstatus");
  for (const slash of ["", "/"]) {
    const base = "https://zevm.sh/docs/reference/json-rpc/verified-light-mode-reads" + slash;
    assert.equal(
      new URL(href, base).href,
      "https://zevm.sh/docs/quickstart/run-light-mode/#3-check-readiness-with-zevm_lightsyncstatus",
    );
  }
});

test("directory links and escaped page names retain their URL semantics", () => {
  const rewrite = anchorVisitor("reference/json-rpc/overview.mdx");
  assert.equal(rewrite("./"), "/docs/reference/json-rpc/");
  assert.equal(rewrite("../../#intro"), "/docs/#intro");
  assert.equal(rewrite("../library/?a=1#api"), "/docs/reference/library/?a=1#api");
  assert.equal(rewrite("./spec.v1.md"), "/docs/reference/json-rpc/spec.v1/");
  assert.equal(
    rewrite("./a%23b c.md?topic=index.md#café"),
    "/docs/reference/json-rpc/a%23b%20c/?topic=index.md#caf%C3%A9",
  );
});

test("assets, non-dot links and paths outside the content tree pass through unchanged", () => {
  const rewrite = anchorVisitor("reference/benchmarks.mdx");
  for (const href of [
    "./chart.svg?download=page.md#legend",
    "../raw/guide.md.txt",
    "../../docs-copy/index.md",
    "guide.md",
    "#results",
    "?next=./guide.md",
    "/docs/guide/",
    "//example.org/guide.md",
    "https://zevm.sh/docs/guide/",
    "mailto:docs@example.org",
    "",
    undefined,
    null,
    42,
    ["./guide.md"],
  ]) {
    assert.equal(rewrite(href), href);
  }
});

test("the plugin only activates for sources inside the docs collection", () => {
  assert.equal(docsLinks({}), undefined);
  assert.equal(docsLinks({ fileURL: new URL("../docs-copy/index.mdx", content) }), undefined);
  assert.equal(docsLinks({ fileURL: new URL("./index.mdx", import.meta.url) }), undefined);
});
