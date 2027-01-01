import { readFileSync, readdirSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { parse } from "parse5";

// A link can work in the source tree but land one directory too deep on the
// website. Check the actual HTML, including links added by the theme.
const origin = "https://zevm.sh";
const files = new Set();
const pages = new Map();
const links = [];

function collect(node, page, ids) {
  const attrs = Object.fromEntries((node.attrs ?? []).map(({ name, value }) => [name, value]));
  if (attrs.id) ids.add(attrs.id);
  const icon = node.tagName === "link" && attrs.rel?.split(/\s+/).includes("icon");
  if (node.tagName === "a" || icon) {
    if (attrs.href) links.push([page, attrs.href, icon]);
  }
  for (const child of node.childNodes ?? []) collect(child, page, ids);
}

for (const file of readdirSync("dist", { recursive: true, withFileTypes: true })) {
  if (!file.isFile()) continue;
  const path = join(file.parentPath, file.name);
  const url = "/docs/" + relative("dist", path).split(sep).join("/");
  files.add(url);
  if (!url.endsWith(".html")) continue;
  const page = url.replace(/\/index\.html$/, "/");
  const ids = new Set();
  collect(parse(readFileSync(path, "utf8")), page, ids);
  pages.set(page, ids);
}

if (!pages.has("/docs/") || !links.length) throw new Error("Expected a built docs site with links");
const errors = new Set();
for (const [page, href, icon] of links) {
  for (const base of [page, page.replace(/\/$/, "")]) {
    const url = new URL(href, origin + base);
    if (url.origin !== origin) continue;
    const path = decodeURIComponent(url.pathname);
    const ids = pages.get(path.replace(/\/index\.html$/, "/")) ?? pages.get(path + "/");
    if (icon && (!files.has(path) || ids)) {
      errors.add(`${base} links to missing icon file ${path}`);
    } else if (!files.has(path) && !ids) {
      errors.add(`${base} links to missing ${path} via ${href}`);
    } else if (url.hash && ids && !ids.has(decodeURIComponent(url.hash.slice(1)))) {
      errors.add(`${base} links to missing heading ${href}`);
    }
  }
}
if (errors.size) throw new Error([...errors].join("\n"));
console.log(`Checked ${links.length} links and icons on ${pages.size} built pages`);
