# Vocello Website

This directory contains the public Vocello marketing site. It is a React + Vite app maintained inside the Vocello repository (`PowerBeef/Vocello`) and deployed by Vercel with `website/` as the project root.

## Commands

Run these from the repository root:

```sh
npm --prefix website ci
npm --prefix website exec playwright install chromium webkit   # once per machine, for the browser tests
npm --prefix website run dev
npm --prefix website run lint
npm --prefix website test
npm --prefix website run build
npm --prefix website run review:layouts   # optional Chromium captures after build
npm --prefix website run check
npm --prefix website run preview
```

When working from this directory, the same commands can be run without `--prefix website`.

To keep browser builds local to this checkout, use
`PLAYWRIGHT_BROWSERS_PATH=0 node website/node_modules/playwright/cli.js install chromium webkit`
from the root instead of the shared install above. The test and layout scripts honor an explicit
cache override first, then a project-local cache, then the shared cache. A clean `npm ci` removes
the project-local builds. Check the required revisions with `scripts/dev.sh doctor`.

## Deployment

Vercel should be configured with:

- Repository: `PowerBeef/Vocello`
- Root directory: `website`
- Install command: `npm ci`
- Build command: `npm run build`
- Output directory: `dist`

Vercel Web Analytics is enabled on the project (cookieless, aggregate page views; enabled
2026-07-28). The page mounts the Vercel Analytics React component (`import { Analytics } from "@vercel/analytics/react"`), and the privacy policy at
`public/privacy/index.html` discloses the website-scoped analytics while the apps stay
zero-telemetry. Keep those three in sync if the analytics posture ever changes.

The former `PowerBeef/vocello-website` repository is historical after this migration.

Pushes to `main` that touch website paths run the deterministic website contract, Playwright browser
tests and the production build in the repository CI (`npm --prefix website run check`).
The checks run on the Node 24 / npm 11 line recorded in `config/toolchain.json`; browser inspection
is an additional visual review, not the only correctness signal.
