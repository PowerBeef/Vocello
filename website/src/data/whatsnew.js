// What's new in Vocello 3.2.1. Every line restates docs/releases/v3.2.1.md, the
// published release notes; change this module only with those notes. The
// content is 3.2.1's own, so its version label is literal, not the stable mirror.

export const WHATS_NEW_VERSION = "3.2.1";

// The release's changes, in the release notes' order. `short` is the home page's
// one-line summary of each; `v` is the full account. 3.2.1 ships on Mac and the
// command line; iPhone is live on the App Store (IPHONE_NOTE).
export const HIGHLIGHTS = [
  {
    k: "Faster repeated Voice Cloning",
    short: "Prepared Voice Cloning prompts cache safely in memory, rotary phase tables cache eagerly, and redundant equal-time player ticks are skipped, with identical audio.",
    v: "Prepared Voice Cloning prompts are cached safely in memory and preserve existing artifacts on update, rotary position phase tables are eagerly evaluated and cached with a direct 2-D path, and redundant equal-time audio player UI ticks are skipped. Every engine change is 100% sample-preserving: fixed seeds reproduce the same tokens, frames, and Fast QC results as 3.2.0.",
  },
  {
    k: "Hardened macOS runtime and lifecycles",
    short: "Vocello.app ships with Library Validation enabled and zero code-signing security exceptions, plus fenced memory trims, race-free cancellation, and sanitized errors.",
    v: "Vocello.app ships under the macOS Hardened Runtime with Library Validation enabled and zero code-signing security exceptions (allow-unsigned-executable-memory, disable-library-validation, and sandbox-only file entitlements removed after Developer ID verification across MLX and Sparkle). Engine memory-pressure trims are fenced against active generation, transcription cancellation is race-free, reference clip recording guards against overlapping starts, batch line runs enforce deterministic cancellation ordering, and storage, model-delivery, and saved-voice error messages are sanitized across all ten languages.",
  },
  {
    k: "Safer model updates and repairs",
    short: "Model updates and repairs guard against active generation or concurrent CLI hosts before download and immediately before atomic swap.",
    v: "Mac model updates and repairs check for active generation and concurrent vocello CLI hosts both before starting a download and immediately before atomic directory activation, preventing partial or contended swaps during live synthesis.",
  },
  {
    k: "Atomic CLI exports and strict stdout",
    short: "vocello history export uses atomic hard links without --replace, stdout fails closed on I/O errors, and read-only voices queries skip engine boot.",
    v: "vocello history export without --replace uses atomic hard-link creation so existing files cannot be clobbered by concurrent runs, stdout writes fail closed on EAGAIN, zero-byte writes, or I/O errors, read-only vocello voices list, banks, and show queries inspect prepared voices directly under a shared lock without booting an engine host, and CLI parser validation and MCP schemas are tightened.",
  },
  {
    k: "Same models, no re-download from 3.1 or 3.2.0",
    short: "Vocello 3.2.1 keeps each mode's single model unchanged, so upgrading from 3.1 or 3.2.0 downloads only the app and preserves pinned seeds.",
    v: "Vocello 3.2.1 keeps the single model per mode introduced in 3.1 unchanged. Upgrading from 3.1 or 3.2.0 downloads only the app and CLI package, and seeds pinned in 3.1 or 3.2.0 reproduce their takes in 3.2.1.",
  },
  {
    k: "EU App Store availability for iPhone",
    short: "Vocello for iPhone is now available across 174 App Store territories, including all 27 European Union member states.",
    v: "With Apple's Digital Services Act trader verification complete, Vocello for iPhone and its optional Design & Clone Export unlock are available across 174 App Store territories, including all 27 European Union member states.",
  },
];

// The iPhone app's current status (matches IphoneBeta.jsx): Vocello 3.2.0 for
// iPhone is live on the App Store across 174 territories including the EU.
export const IPHONE_NOTE =
  "Vocello 3.2.0 for iPhone is live on the App Store across 174 territories, including the European Union, running the same engine and admitting eligible 8 GB+ iPads in portrait compatibility mode.";

export const UPGRADE_NOTE =
  "Upgrading from 3.2.0 or 3.1? Choose Vocello > Check for Updates, or install the new DMG as usual. History, saved voices, settings and installed models carry over with no new model download. Upgrading from 3.0? Choose Vocello > Check for Updates; on first launch Vocello replaces your 3.0 models by the one model per mode on an unmetered network (about 4.7 GB for all three; Not Now stops it). Upgrading from 2.x? Install the new DMG by hand once, then install each mode's model from Settings > Models & Files.";

export const QUALITY_NOTE =
  "Take quality in 3.2.1 is not verified by human listening. Automated checks catch gross failures (silence, a cut-off or unfinished take, missing words, the wrong language), and a take can still carry subtle defects; generate again for a different take. A seed pinned in 3.1 or 3.2.0 reproduces its take in 3.2.1; a seed from 3.0 or earlier does not, because the model changed in 3.1.";
