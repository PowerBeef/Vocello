import { defineConfig } from "@playwright/test";
import acceptance from "./playwright.config.mjs";

// Separate opt-in review so a capture never clears acceptance traces or changes CI coverage.
export default defineConfig({
  ...acceptance,
  projects: acceptance.projects.filter(({ name }) => name === "chromium"),
  testMatch: "layout-review.mjs",
  outputDir: ".review/layouts",
});
