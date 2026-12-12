import { expect, test } from "@playwright/test";
import { LANDSCAPE_SIZES, LAYOUT_PATHS, VIEWPORTS } from "../scripts/browser-smoke-contract.mjs";
import { collectBrowserFailures, measureBrokenImages, stubAnalytics } from "./browser-helpers.mjs";

const sizes = [...VIEWPORTS, LANDSCAPE_SIZES.find(({ width }) => width === 844), { width: 1024, height: 900 }];

for (const path of LAYOUT_PATHS) {
  test(`review ${path}`, async ({ page }, testInfo) => {
    await stubAnalytics(page);
    const failures = collectBrowserFailures(page);
    for (const { width, height } of sizes) {
      await page.setViewportSize({ width, height });
      await page.goto(path, { waitUntil: "networkidle" });
      expect(await page.evaluate(measureBrokenImages)).toEqual([]);
      await page.evaluate(async () => { await document.fonts.ready; });
      await page.screenshot({
        path: testInfo.outputPath(`${width}x${height}.png`),
        fullPage: true,
        animations: "disabled",
      });
    }
    expect(failures).toEqual([]);
  });
}
