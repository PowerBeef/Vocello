import { expect, test } from "@playwright/test";
import {
  LANDSCAPE_SIZES,
  LAYOUT_PATHS,
  LAYOUT_PORTRAIT_HEIGHT,
  LAYOUT_WIDTHS,
  validateAnchorLanding,
  validateBarLayout,
  validateMenuButton,
  validateNoOverflow,
  validateTapTargets,
  validateTargetSeparation,
} from "../scripts/browser-smoke-contract.mjs";
import {
  collectBrowserFailures,
  measureBar,
  measureBlockHeights,
  measureBrokenImages,
  measureHeadingClipping,
  measureControls,
  measureOverflow,
  measureUnsizedImages,
  settleLayout,
  stubAnalytics,
} from "./browser-helpers.mjs";

// The Chromium project walks every width and landscape size; each WebKit
// project is one real iPhone or iPad descriptor at its own size.
const sizesFor = (page, testInfo) => (testInfo.project.use.isMobile
  ? [page.viewportSize()]
  : [
    ...LAYOUT_WIDTHS.map((width) => ({ width, height: LAYOUT_PORTRAIT_HEIGHT })),
    ...LANDSCAPE_SIZES,
  ]);

for (const path of LAYOUT_PATHS) {
  test(`${path} fits every layout tier`, async ({ page }, testInfo) => {
    await stubAnalytics(page);
    const failures = collectBrowserFailures(page);
    await page.goto(path, { waitUntil: "networkidle" });
    for (const size of sizesFor(page, testInfo)) {
      const label = `${path} at ${size.width}x${size.height}`;
      await test.step(label, async () => {
        if (!testInfo.project.use.isMobile) await page.setViewportSize(size);
        await page.evaluate(settleLayout);
        const overflow = await page.evaluate(measureOverflow);
        validateNoOverflow(overflow.offenders, label);
        expect(overflow.docOverflow, `${label}: document scrolls sideways`).toBeLessThanOrEqual(1);
        expect(await page.evaluate(measureUnsizedImages), `${label}: images with no reserved height`).toEqual([]);
        expect(await page.evaluate(measureHeadingClipping), label).toEqual([]);
        const links = await page.evaluate(measureControls, ".footer-col a, a.back");
        expect(links.length, label).toBeGreaterThan(0);
        validateTapTargets(links, label);
        validateTargetSeparation(links, label);
        const bar = await page.evaluate(measureBar);
        if (!bar) return;
        validateBarLayout(bar.items, size.width, label);
        validateMenuButton(bar.menuVisible, size.width, label);
        validateTapTargets(bar.items, label);
      });
    }
    // After the layout checks, so they see lazy images before they load.
    expect(await page.evaluate(measureBrokenImages), `${path}: images that do not decode`).toEqual([]);

    const original = await page.evaluate(() => parseFloat(getComputedStyle(document.documentElement).fontSize));
    await page.addStyleTag({ content: "html { font-size: 200% !important; }" });
    // WebKit may apply the injected rule on its next style recalculation.
    await expect.poll(() => page.evaluate(() => parseFloat(getComputedStyle(document.documentElement).fontSize)))
      .toBeGreaterThanOrEqual(original * 2);
    const zoomWidths = testInfo.project.use.isMobile ? [page.viewportSize().width] : [320, 390];
    for (const width of zoomWidths) {
      if (!testInfo.project.use.isMobile) await page.setViewportSize({ width, height: 844 });
      await page.evaluate(settleLayout);
      const label = `${path} at ${width} with 200% root text`;
      const overflow = await page.evaluate(measureOverflow);
      validateNoOverflow(overflow.offenders, label);
      expect(overflow.docOverflow, label).toBeLessThanOrEqual(1);
      expect(await page.evaluate(measureHeadingClipping), label).toEqual([]);
    }
    expect(failures).toEqual([]);
  });
}

test("the menu sheet opens, holds focus, closes, and lands its links below the bar", async ({ page }, testInfo) => {
  const mobile = Boolean(testInfo.project.use.isMobile);
  if (!mobile) await page.setViewportSize({ width: 390, height: 844 });
  if ((page.viewportSize()?.width ?? 0) >= 1200) test.skip(true, "the desktop tier has no menu");
  await stubAnalytics(page);
  const failures = collectBrowserFailures(page);
  await page.goto("/", { waitUntil: "networkidle" });

  const menuButton = page.locator(".nav-actions .nav-menu-button");
  const sheet = page.locator("#site-menu");
  const activate = (locator) => (mobile ? locator.tap() : locator.click());

  await activate(menuButton);
  await expect(sheet).toBeVisible();
  await expect(menuButton).toHaveAttribute("aria-expanded", "true");
  const controls = await page.evaluate(measureControls, "#site-menu a, #site-menu button");
  expect(controls.length).toBeGreaterThan(0);
  validateTapTargets(controls, "menu sheet");
  validateTargetSeparation(controls, "menu sheet");

  // WebKit can skip links and buttons without explicit tab stops, so the
  // full sheet walk runs in Chromium. A modal dialog lets Tab pass to the browser's own
  // controls after its last item (the page reports body then), but never to
  // the page behind it.
  if (!mobile) {
    for (let index = 0; index < 32; index += 1) {
      await page.keyboard.press("Tab");
      const held = await page.evaluate(() => {
        const element = document.activeElement;
        return !element || element === document.body || Boolean(element.closest("#site-menu"));
      });
      expect(held, `Tab ${index + 1} reached the page behind the open menu`).toBe(true);
    }
    await page.keyboard.press("Escape");
    await expect(sheet).toBeHidden();
    await expect(menuButton).toBeFocused();
    await expect(menuButton).toHaveAttribute("aria-expanded", "false");
    await activate(menuButton);
    await expect(sheet).toBeVisible();
    await page.setViewportSize({ width: 1440, height: 900 });
    await expect(menuButton).toBeHidden();
    await sheet.getByRole("button", { name: "Close menu" }).click();
    await expect(sheet).toBeHidden();
    await expect(page.locator(".nav-actions .nav-cta")).toBeFocused();
    await page.setViewportSize({ width: 390, height: 844 });
    await activate(menuButton);
    await expect(sheet).toBeVisible();
  }

  await activate(sheet.getByRole("button", { name: "Close menu" }));
  await expect(menuButton).toBeFocused();
  await activate(menuButton);
  await expect(sheet).toBeVisible();
  const heightsBefore = await page.evaluate(measureBlockHeights);
  await activate(sheet.getByRole("link", { name: "Listen", exact: true }));
  await expect(sheet).toBeHidden();
  await expect.poll(() => page.evaluate(() => window.location.hash)).toBe("#listen");
  const listen = page.locator("#listen");
  await expect(listen).toBeFocused();
  // The jump runs after the sheet closes, so wait for the scroll to settle.
  const measure = () => page.evaluate(() => ({
    targetTop: Math.round(document.querySelector("#listen").getBoundingClientRect().top),
    barBottom: Math.round(document.querySelector(".nav").getBoundingClientRect().bottom),
  }));
  await expect.poll(async () => {
    const { targetTop, barBottom } = await measure();
    return targetTop - barBottom;
  }, { timeout: 5_000 }).toBeLessThanOrEqual(48);
  const heightsAfter = await page.evaluate(measureBlockHeights);
  const moved = Object.keys(heightsAfter)
    .filter((key) => heightsBefore[key] !== heightsAfter[key])
    .map((key) => `${key} ${heightsBefore[key]}->${heightsAfter[key]}`);
  const scrollY = await page.evaluate(() => Math.round(window.scrollY));
  validateAnchorLanding(await measure(), `menu link Listen (scrollY ${scrollY}; moved: ${moved.join(", ") || "nothing"})`);
  await page.keyboard.press("Tab");
  await expect(listen.locator("button").first()).toBeFocused();

  // With the same hash there is no hashchange event to resume keyboard navigation.
  await page.evaluate(() => window.scrollTo(0, 0));
  await activate(menuButton);
  await activate(sheet.getByRole("link", { name: "Listen", exact: true }));
  await expect(listen).toBeFocused();
  await expect.poll(async () => {
    const { targetTop, barBottom } = await measure();
    return Math.abs(targetTop - barBottom);
  }).toBeLessThanOrEqual(48);
  validateAnchorLanding(await measure(), "menu link Listen with same hash");
  await page.keyboard.press("Tab");
  await expect(listen.locator("button").first()).toBeFocused();

  // Check the first control after every other in-page menu destination.
  // Privacy is informational, so its next control is in the iPhone section.
  for (const [hash, next] of [
    ["#whats-new", "#whats-new a"],
    ["#workflows", "#workflows [role=tab][aria-selected=true]"],
    ["#how-it-runs", "#iphone a"],
    ["#iphone", "#iphone a"],
    ["#limitations", "#limitations a"],
    ["#download", "#download a"],
  ]) {
    await activate(menuButton);
    await activate(sheet.locator(`a[href="${hash}"]`));
    await expect(page.locator(hash)).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(page.locator(next).first()).toBeFocused();
  }
  expect(failures).toEqual([]);
});

test("Listen keeps the latest play request, direct media state and demo in sync", async ({ page }) => {
  await stubAnalytics(page);
  await page.goto("/", { waitUntil: "networkidle" });
  const audio = page.locator("#listen audio");
  const video = page.locator("#iphone video");
  const buttons = page.locator("#listen .play-btn");
  const active = page.locator("#listen .play-btn[aria-pressed=true]");
  await expect(audio).toHaveCount(1);
  await expect(audio).toHaveAttribute("preload", "none");
  await page.locator("audio, video").evaluateAll((media) => media.forEach((player) => { player.muted = true; }));

  // Keep the first local file in flight until the browser supersedes it.
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const first = "**/voice-samples/voice-design-calm-subtle.wav";
  await page.route(first, async (route) => {
    await gate;
    await route.continue();
  });
  const requested = page.waitForRequest(first);
  try {
    await buttons.first().click();
    await requested;
    await buttons.nth(1).click();
  } finally {
    release();
  }
  await expect.poll(() => audio.evaluate((player) => player.muted && !player.paused && player.currentTime > 0))
    .toBe(true);
  await expect(active).toHaveCount(1);
  await expect(buttons.nth(1)).toHaveAttribute("aria-pressed", "true");
  await expect(buttons.nth(1)).toHaveAccessibleName(/^Pause /);
  // Queued events from the superseded load must reflect the actual player.
  await audio.evaluate((player) => {
    for (const type of ["pause", "ended", "error"]) player.dispatchEvent(new Event(type));
  });
  await expect(buttons.nth(1)).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator("#listen [role=status]")).toBeEmpty();
  // WebKit can correct an early clock reading back to the last seek point on
  // pause. Establish a nonzero point and catch even a rapid rewind or reload.
  const marker = 1;
  await audio.evaluate((player, seconds) => { player.currentTime = seconds; }, marker);
  const playingPosition = () => audio.evaluate((player) =>
    player.paused || player.seeking ? 0 : player.currentTime);
  await expect.poll(playingPosition).toBeGreaterThan(marker);
  const transitions = await audio.evaluateHandle((player) => {
    const events = [];
    for (const type of ["pause", "play", "seeking", "emptied", "loadstart"]) {
      player.addEventListener(type, () => events.push(type), { once: true });
    }
    return events;
  });
  await buttons.nth(1).click();
  await expect(audio).toHaveJSProperty("paused", true);
  await expect(active).toHaveCount(0);
  const pausedAt = await audio.evaluate((player) => player.currentTime);
  expect(pausedAt).toBeGreaterThanOrEqual(marker);
  await buttons.nth(1).click();
  await expect.poll(playingPosition).toBeGreaterThan(pausedAt);
  await expect.poll(() => transitions.jsonValue()).toEqual(["pause", "play"]);
  await transitions.dispose();
  await audio.evaluate((player) => { player.currentTime = player.duration - 0.1; });
  await expect(audio).toHaveJSProperty("ended", true);
  await expect(active).toHaveCount(0);
  await expect(buttons.nth(1)).toHaveAccessibleName(/^Play /);

  await buttons.last().click();
  await expect(buttons.last()).toHaveAttribute("aria-pressed", "true");
  await audio.evaluate((player) => player.pause());
  await expect(active).toHaveCount(0);
  await expect(buttons.last()).toHaveAccessibleName(/^Play /);
  await audio.evaluate((player) => player.play());
  await expect(buttons.last()).toHaveAttribute("aria-pressed", "true");
  await page.locator(".iphone-video-trigger").click();
  await expect(audio).toHaveJSProperty("paused", true);
  await expect(active).toHaveCount(0);
  await expect(video).toHaveJSProperty("controls", true);
  await buttons.last().click();
  await expect(video).toHaveJSProperty("paused", true);
  await video.dispatchEvent("play");
  await expect(audio).toHaveJSProperty("paused", false);
  await expect(buttons.last()).toHaveAttribute("aria-pressed", "true");
  await audio.evaluate((player) => player.pause());
});

test("Listen lets the user retry a failed request and choose another clip", async ({ page }) => {
  await stubAnalytics(page);
  await page.goto("/", { waitUntil: "networkidle" });
  await page.route("**/voice-samples/voice-design-calm-subtle.wav", (route) => route.fulfill({ status: 404 }));
  const audio = page.locator("#listen audio");
  await audio.evaluate((player) => { player.muted = true; });
  const buttons = page.locator("#listen .play-btn");
  await buttons.first().click();
  await expect(page.locator("#listen [role=status]")).toContainText("couldn’t play");
  await expect(buttons.first()).toHaveAttribute("aria-pressed", "false");
  await page.unroute("**/voice-samples/voice-design-calm-subtle.wav");
  await buttons.first().click();
  await expect.poll(() => audio.evaluate((player) => player.muted && player.currentTime > 0)).toBe(true);
  await expect(page.locator("#listen [role=status]")).toBeEmpty();
  await expect(buttons.first()).toHaveAttribute("aria-pressed", "true");
  await buttons.last().click();
  await expect(page.locator("#listen [role=status]")).toBeEmpty();
  await expect(buttons.last()).toHaveAttribute("aria-pressed", "true");
  await expect(audio).toHaveJSProperty("paused", false);
  await audio.evaluate((player) => player.pause());
});

test("desktop bar links land their sections below the bar", async ({ page }, testInfo) => {
  test.skip(Boolean(testInfo.project.use.isMobile), "the device projects cover the menu");
  await page.setViewportSize({ width: 1440, height: 900 });
  await stubAnalytics(page);
  await page.goto("/", { waitUntil: "networkidle" });
  await page.locator(".nav-links").getByRole("link", { name: "Privacy", exact: true }).click();
  await expect.poll(() => page.evaluate(() => window.location.hash)).toBe("#how-it-runs");
  const landing = await page.evaluate(() => ({
    targetTop: Math.round(document.querySelector("#how-it-runs").getBoundingClientRect().top),
    barBottom: Math.round(document.querySelector(".nav").getBoundingClientRect().bottom),
  }));
  validateAnchorLanding(landing, "bar link Privacy");
});
