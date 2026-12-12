import { existsSync } from "node:fs";

// Select the optional project-local cache before Playwright initializes its registry.
// Explicit overrides and the standard shared CI cache continue to work.
if (!process.env.PLAYWRIGHT_BROWSERS_PATH &&
    existsSync(new URL("../node_modules/playwright-core/.local-browsers/", import.meta.url))) {
  process.env.PLAYWRIGHT_BROWSERS_PATH = "0";
}
await import("@playwright/test/cli");
