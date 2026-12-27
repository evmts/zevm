# ZEVM Docs Infrastructure

Builds the Astro Starlight docs site from `docs/`, uploads the static output to
Cloudflare Assets, serves it at `zevm.sh/docs`, and temporarily redirects the
root domain to `/docs` until the root domain has a marketing site.

## Local development

```sh
cd cloudflare/zevm-docs-worker
npm install
npm --prefix ../../docs install
npm run build:docs
npm run dev
```

`npm run dev` serves the existing `public/` directory. Rerun
`npm run build:docs` after editing the docs.

## Test

`npm test` runs the routing tests against a local asset stub. The tests run
without building or deploying the docs.

## Deploy

```sh
cd cloudflare/zevm-docs-worker
npm install
npm --prefix ../../docs install
npm run deploy
```

`npm run deploy` runs the Starlight build, copies `docs/dist` into the Worker
asset bundle, and deploys with Alchemy.

The Worker and `zevm.sh/*` route are declared in `alchemy.run.js`.
