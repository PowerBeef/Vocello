# AGENTS.md — Vocello website

Follow [the repository instructions](../AGENTS.md) plus these rules. The site is a React and
Vite project deployed from `website/`. Website-only tasks use Node and Playwright. Skip Swift,
Xcode, Simulator and native app lanes.

## Start here

- Read [PRODUCT.md](PRODUCT.md) for copy, [DESIGN.md](DESIGN.md) for visuals and the
  [site implementation guide](README.md#site-implementation) for routes, files, layout and assets.
  These and the site contracts take precedence over advisory skills.
- The public site describes **3.2.1**. Keep the unpublished 4.0.0 Metal 4 candidate separate
  from stable downloads, release notes and performance claims.
- Run `scripts/dev.sh doctor --json` from the repository root. Check the Node and npm versions
  in `../config/toolchain.json` and both browsers. Downloads need explicit approval. See
  [local browser setup](README.md#commands). A clean `npm ci` removes checkout-local browsers.
- Keep the npm lock in sync. Allow patch updates to `@types/react`, `@types/react-dom` and
  `globals`. Keep Playwright, ESLint, its plugins and TypeScript exact. Preserve the React,
  Vite, React plugin and analytics ranges.

## Commands

Run from the repository root. Inside `website/` omit `--prefix website`.

```sh
npm --prefix website run dev -- --host 127.0.0.1 --port 5173 --strictPort
npm --prefix website run lint     # site contract, ESLint and TypeScript checkJs
npm --prefix website test         # Node fixtures and rendered contract
npm --prefix website run build    # client, SSR and prerender
npm --prefix website run preview -- --host 127.0.0.1 --port 4174 --strictPort
npm --prefix website run review:layouts   # optional captures after build
npm --prefix website run check    # lint, test, build and browser acceptance
```

Use a short initial yield for interactive servers and stop them when finished. Reserve port
4173 for Playwright. Never edit generated `dist/` or `dist-ssr/` files.

## Review and deployment

- In Codex, use Playwright. After a build, isolate a failing layout with
  `npm --prefix website run test:browser -- layout-matrix.spec.mjs --project=chromium`.
  Inspect traces and failure images under `website/test-results/` before rerunning.
  Use `review:layouts` for local PNGs in `website/.review/layouts/`. Append
  `-- --grep 'review /cli/'` for one route. Supply a fresh `--output` to preserve earlier evidence.
- Vercel React best practices, Impeccable, modern web guidance and Context7 can help when
  available. In Antigravity, the `browser` subagent or Chrome DevTools skills can inspect the
  local site. Use a fresh tab unless authenticated state is explicitly needed. Keep the full
  Playwright suite in either client.
- Use browser tooling for website inspection. Never use `cua-driver`, computer use or native UI
  automation for site checks. Generate bitmap art only on request.
- Vercel deploys from Git on push to `main`. Use read-only Vercel tools for diagnostics.
  Pushes, Vercel mutations, sandboxes and every `vercel` CLI command require an explicit
  maintainer request. Antigravity uses `force_ask`. A Codex notice does not pause execution.

## Verify every public claim

| Claim | Authority |
| --- | --- |
| Stable release, availability and hardware | `../config/public-product-facts.json` and the published tag. `../project.yml` identifies the local build. |
| Models, speakers, variants and languages | `../Sources/Resources/qwenvoice_contract.json` and `qwenvoice_production_model_catalog.json` in the same directory |
| Delivery presets and measured tiers | `../Sources/QwenVoiceCore/EmotionPreset.swift` |
| Hardware and performance | `../benchmarks/hardware-profiles.json`, compatible clean runs under `../benchmarks/runs/` and generated `../benchmarks/HISTORY.md` |
| Architecture, privacy and distribution | The release's source, contracts and release notes in `../docs/releases/`. Check the scope of [architecture](../docs/ARCHITECTURE.md) before citing it. |
| CLI installation, commands and `vocello mcp` | [CLI guide](../docs/reference/cli.md), `../Sources/VocelloCLI` and `../scripts/cli_package.py` |

Keep limitations visible. Voice Cloning selects verified reference clips for delivery and has
no instruction channel. Listen samples predate 3.0. Never present them as current output.
Follow the visible-copy ban on em dashes. Keep stable and fallback releases in `src/data/release.js`
aligned with the public facts. Download links use the stable tag. Keep website analytics disclosed.

## Implementation rules

- Use the six routes and ordinary links in the [site guide](README.md#site-implementation).
  Preserve the skip link, section IDs, cross-page hashes and immediate reveals for anchor jumps.
- Use `src/site.css` and `src/tokens.css` with shared color and layout variables. A new styling
  system requires an explicit redesign request. Keep fluid sizes and spacing, four layout tiers,
  an opaque bar and a modal menu that locks scrolling. Return focus to the menu button on
  dismissal and to the destination for in-page jumps. Resolve overflow at
  the source. Use `minmax(0, 1fr)` for narrow single-column grids.
- Maintain 44 px tap targets, fine-pointer hover, keyboard operation, heading order, visible focus
  and meaningful alt text or decorative handling. Keep `rel="noreferrer"` on links opening new tabs.
  The site contract checks 4.5 to 1 contrast for all three foreground tokens on every theme surface.
- Keep `panelSettle`, `rise` and staggered reveals with `--ease-standard`. Limit motion to
  opacity, transform, border color and box shadow. Preserve the reduced-motion block.
- Follow the [asset procedure](README.md#assets) for formats, locations and waveform generation.
  Use the data layer for asset references. Keep one `preload="none"` Listen player and mutual
  exclusion with the iPhone video.

## Definition of done

1. Check changed claims against their sources. Refresh generated files and documentation
   when their registered inputs change.
2. Run `npm --prefix website run check`. Keep the tier-edge matrix and WebKit device emulation.
3. For visual or interaction changes inspect phone (390 × 844), landscape (844 × 390),
   tablet (1024 × 900) and desktop (1440 × 900) captures.
4. Verify reduced motion, keyboard use, anchors, audio mutual exclusion and external links
   when those behaviors change.
