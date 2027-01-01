const content = new URL("./src/content/docs/", import.meta.url);

// Markdown links use the source file as their base. Starlight publishes each
// page as a directory, so resolve sibling links before the browser sees them.
export function docsLinks({ fileURL }) {
  if (!fileURL?.href.startsWith(content.href)) return;
  return {
    name: "zevm-docs-links",
    element: [{
      filter: ["a"],
      visit(node, ctx) {
        const href = node.properties?.href;
        if (typeof href !== "string" || !/^\.\.?\//.test(href)) return;
        const url = new URL(href, fileURL);
        if (!url.href.startsWith(content.href)) return;
        const path = url.pathname.slice(content.pathname.length);
        if (/\.[^/]+$/.test(path) && !/\.mdx?$/.test(path)) return;
        const page = path.replace(/\.mdx?$/, "").replace(/(^|\/)index$/, "$1");
        const route = ("/docs/" + page).replace(/\/?$/, "/");
        ctx.setProperty(node, "href", route + url.search + url.hash);
      },
    }],
  };
}
