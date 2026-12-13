# Vocello Website

This directory contains the public Vocello marketing site. It is a React + Vite app maintained inside the Vocello repository (`PowerBeef/Vocello`) and deployed by Vercel with `website/` as the project root.

## Commands

Run these from the repository root:

```sh
scripts/dev.sh doctor --json             # inspect versions and browser revisions
npm --prefix website ci                  # fresh install, replaces local node_modules
npm --prefix website run dev -- --host 127.0.0.1 --port 5173 --strictPort
npm --prefix website run lint
npm --prefix website test
npm --prefix website run build
npm --prefix website run review:layouts   # optional Chromium captures after build
npm --prefix website run check
npm --prefix website run preview -- --host 127.0.0.1 --port 4174 --strictPort
```

Run the servers individually and keep port 4173 free for Playwright. Inside `website/`,
omit `--prefix website` from npm commands. Use Node 24 and npm 11. Commit the lock with any
manifest change. [Website guidance](AGENTS.md) covers the release, review and dependency rules.

Browser checks and layout captures require matching browser revisions. Check the installed
builds before downloading anything and obtain approval for downloads. For a shared install use
`npm --prefix website exec playwright install chromium webkit`. To keep builds local, use
`PLAYWRIGHT_BROWSERS_PATH=0 node website/node_modules/playwright/cli.js install chromium webkit`
from the root instead of the shared install above. The test and layout scripts honor an explicit
cache override first, then a project-local cache, then the shared cache. A clean `npm ci` removes
the project-local builds. Check the required revisions with `scripts/dev.sh doctor`.

## Site implementation

All paths in this section are relative to `website/`. The stable site's product and visual
rules live in [PRODUCT.md](PRODUCT.md) and [DESIGN.md](DESIGN.md).

### Pages and navigation

[scripts/site-pages.mjs](scripts/site-pages.mjs) lists the React entries and the three static
routes. Each React entry sets `data-page` on `#root`. Vite builds the client, then the server
entry. [scripts/prerender.mjs](scripts/prerender.mjs) renders the markup into each HTML file.
The site contract checks the heads and the rendered contract checks the landmarks.

| Route | Entry | Main content |
| --- | --- | --- |
| `/` | `index.html` | `src/pages/HomePage.jsx` introduces the app and links to both developer guides. |
| `/cli/` | `cli/index.html` | `CommandLineGuide` in `src/sections/CommandLine.jsx` |
| `/engineering/` | `engineering/index.html` | `EngineeringDetail` in `src/sections/Engineering.jsx`, the HTML speed chart and full limitations |
| `/support/`, `/privacy/`, `/terms/` | Each directory's `index.html` under `public/` | Static HTML outside React, included in the layout matrix |

[src/App.jsx](src/App.jsx) maps `PAGES`, wraps the page with a skip link, navigation and footer,
mounts Analytics and reveals sections on scroll. Ordinary links handle navigation. Use `/#id` to
reach a home section from another page. Preserve direct links and reveal targets immediately
when following hashes.

The home page composes `Hero`, `Modes` (`#workflows`), `Listen`, `Privacy` (`#how-it-runs` and
`#why-not-cloud-tts`), `Capabilities`, `IphoneBeta` (`#iphone`), `WhatsNew` (`#whats-new`),
`Developers` (`#cli` and `#engineering`), the summary in `Limitations` and `FinalCTA`
(`#download`). `IphoneBeta` is the historical component name for the App Store section.

### Data and release copy

| File in `src/data/` | What belongs here |
| --- | --- |
| `workflows.js` | The three modes and their short tab names |
| `samples.js` | Audio samples, measured waveform bars, delivery labels, groups and colors |
| `whatsnew.js` | `WHATS_NEW_VERSION`, `HIGHLIGHTS`, `IPHONE_NOTE`, `UPGRADE_NOTE` and `QUALITY_NOTE` from the [published notes](../docs/releases/v3.2.1.md) |
| `cli.js` | Installation, removal, examples and MCP setup from the [CLI guide](../docs/reference/cli.md) |
| `release.js` | Stable and fallback Mac releases from [public product facts](../config/public-product-facts.json) |
| `credits.js` | Technology credits, GitHub and App Store destinations, iPhone showcase and stable-tag links to the Mac DMG, CLI package, CLI folder DMG and release notes |

### Layout and input

[DESIGN.md](DESIGN.md#layout) defines four tiers. [src/site.css](src/site.css) uses the
599.98, 899.98 and 1199.98 px upper bounds for the main transitions. Additional adjustments
include the narrowest phone bar below 380 px, a side sheet from 600 px, the Open source link
from 1320 px and a wider layout from 1600 px. Landscape screens up to 500 px high use a
shorter bar, tighter display type and screenshot widths based on 80% of the viewport height.

- `src/sections/Nav.jsx` shows the brand, Download and menu below 900 px. From 900 px it adds
  Voices, Listen, Privacy and iPhone. From 1200 px it shows all six links and the former name,
  and hides the menu button. Dismissing `#site-menu` returns focus to the trigger, or Download
  if a resize has hidden the trigger. Choosing a section focuses it after the dialog closes,
  including a second jump to the same hash. Keep the first control of each destination in
  the normal tab order with explicit `tabIndex={0}`. WebKit can otherwise skip native
  links and buttons and take the next Tab back to the voice selector.
- Use the global `--fs-*`, `--section-y`, `--gutter`, `--nav-h` and `--tap` variables for type,
  spacing and targets. For colors use [src/tokens.css](src/tokens.css), `--mode-custom`,
  `--mode-design`, `--mode-clone`, `--charcoal-900`, `--row-mode` and `--mode-current`.
  Avoid duplicating hex values or setting per-tier heading sizes and section padding.
- Keep `scroll-padding-top` on the document, fine-pointer hover queries and visible keyboard
  focus. Give standalone footer and return links a 44 px target. The layout matrix measures
  actual element overflow even with `overflow-x: clip`. It also checks heading text against
  the viewport and clipping ancestors with the root font at 200%.
- [tests/layout-matrix.spec.mjs](tests/layout-matrix.spec.mjs) uses the widths, landscape sizes
  and device descriptors in [scripts/browser-smoke-contract.mjs](scripts/browser-smoke-contract.mjs).
  Chromium walks the full matrix. WebKit emulates iPhone and iPad browsers. Physical device
  coverage is separate.

### Assets

Keep related files together under `public/assets/` and reference new assets through the data layer.

- **Screenshots.** `src/components/Screenshot.jsx` uses the real pixel dimensions, an AVIF
  source and a PNG fallback from `screens/`. Only the hero loads eagerly. Give every PNG an
  AVIF sibling, including `ios-studio.png`. For a 2080 px Mac capture, add a 1040 px wide AVIF
  to the source set. The previous 1560 px variant failed to decode in Linux WebKit.
- **Listen.** Use 16-bit PCM WAV in `voice-samples/`. After replacing a sample run
  `node scripts/render-waveforms.mjs` from `website/` and copy the measured `wave` arrays to
  `src/data/samples.js`. `src/components/Waveform.jsx` uses these bars for real samples.
  `Icon.jsx` provides SVG icons and fallback bars for decorative uses only.
- **iPhone demo.** `IOS_SHOWCASE` points to `video/ios-showcase.mp4`, English captions in
  `video/ios-showcase-en.vtt` and the Studio poster. `Listen` and `IphoneBeta` share the
  `vocello:media-play` event so starting one pauses the other. Keep one audio element with
  `preload="none"`. Its selected button reflects play, pause and completion. A stale load
  cannot clear a newer selection. A failed request announces a retry. The browser tests
  mute the page's media elements and exercise the real controls in both engines. The pause
  check seeks one second into the sample first. WebKit can correct an early playback time
  to the last seek point on pause. The test verifies playback resumes from that point or
  later, with no intervening seek or source reload.
- **Brand art.** The assets root contains `favicon-32.png`, `apple-touch-icon.png` (180 px),
  `vocello-header-mark.png` and `social_preview.png`.

For a new 2080 px Mac screenshot, run these commands in `public/assets/screens/` with the
capture's base name in place of `example`. Use only the first command for other sizes.
The intermediate PNG stays outside the repository.

```sh
sips -s format avif -s formatOptions 80 example.png --out example.avif
scratch=$(mktemp -d)
sips -Z 1040 example.png --out "$scratch/example-1040.png"
sips -s format avif -s formatOptions 80 "$scratch/example-1040.png" --out example-1040.avif
```

## Deployment

The Git integration uses these project settings. Deployment and configuration changes require explicit approval.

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
