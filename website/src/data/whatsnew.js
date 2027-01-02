// What's new in Vocello 4.0. Every line restates docs/releases/v4.0.0.md, the
// published release notes; change this module only with those notes. The
// content is 4.0's own, so its version label is literal, not the stable mirror.

export const WHATS_NEW_VERSION = "4.0";

// The release's changes, in the release notes' order. `short` is the home page's
// one-line summary of each; `v` is the full account. 4.0 ships for the Mac app and
// the command line. The iPhone app stays on 3.2.1 for now (IPHONE_NOTE).
export const HIGHLIGHTS = [
  {
    k: "The speech of 3.2.1 on a new engine",
    short: "The engine is new, written in Swift 6 and Metal 4. The same request and seed give the same take as 3.2.1 on a Mac with an M5 or later.",
    v: "The same request and seed give the same take, sample for sample. Vocello 4.0 runs the compute kernels of 3.2.1, which come from Apple's MLX, compiled ahead of time for Metal 4. The reference is 3.2.1 on a Mac with neural accelerators (M5 and later, macOS 26.2 and later). A Mac without them does their arithmetic on its ordinary GPU cores, to give the same take.",
  },
  {
    k: "Faster takes",
    short: "On a Mac mini M6, a take needs about a fifth less time than with 3.2.1. In the Mac app, with the model loaded, playback starts after 0.4 seconds instead of 0.7.",
    v: "On a Mac mini M6 a take from the command line needs about 22 percent less time than with 3.2.1. The real-time factor, which is the time needed for one second of speech, went from 0.28 to 0.22. The first audio is ready 24 to 45 percent sooner, and the GPU uses about a quarter less energy. In the Mac app a take needs about 20 percent less time, and with the model loaded playback starts after 0.4 seconds instead of 0.7.",
  },
  {
    k: "Much lighter on memory",
    short: "On that Mac, the app's own memory peaks at about 0.3 GiB instead of 2.6 GiB, not counting the model it reads.",
    v: "On a Mac mini M6, the Mac app's own memory peaks at about 0.3 GiB instead of 2.6 GiB, and the command line's at 174 to 188 MiB instead of 2.3 to 2.8 GiB. This leaves out the model, which the engine now reads straight from its verified files. With the model, about 2.0 GiB of the Mac's memory is in use during a take, against 2.0 to 2.4 GiB with 3.2.1.",
  },
  {
    k: "A live preview that suits your Mac",
    short: "Playback starts when the audio will last to the end of the take, then turns into the finished take in place.",
    v: "Playback starts when the audio will last to the end of the take. If a slower Mac still has to pause in a long take, it pauses between phrases. The preview then turns into the finished take in place, without a jump or a second player.",
  },
  {
    k: "Your Mac can sleep again",
    short: "After a take with a live preview, Vocello no longer keeps the sound output open and the Mac awake.",
    v: "After a take with a live preview, Vocello kept the sound output open until the next take or until you closed the player, and that kept the Mac awake. It now lets go of it.",
  },
  {
    k: "Long projects play as they go",
    short: "Every section of a long script streams while it is generated, including those after the first.",
    v: "Every section of a long script streams, including those after the first.",
  },
  {
    k: "No new model download",
    short: "The models you installed with 3.1 or 3.2.x stay as they are, and so do History, saved voices and settings.",
    v: "Vocello 4.0 uses the models of 3.1 and 3.2.x, so an update downloads only the app. History, saved voices and settings carry over, and the files of your saved voices stay as they are, so 3.2.1 can still use them if you go back.",
  },
  {
    k: "Safer repeats on the command line",
    short: "A repeated request checks that its recorded file is still the one Vocello made.",
    v: "When you repeat a request with the same --client-request-id, Vocello checks that the recorded file is still the one it made. A changed file is reported as output_changed and left alone. JSON output reports contractRevision 2, because it gained fields and one error code; the fields of revision 1 are still there.",
  },
  {
    k: "Nothing lost in a long command line project",
    short: "When a long script stops partway, the finished sections stay in their folder with an index.",
    v: "When a long script stops partway, the finished sections stay in their folder with an index, retained-segments.json.",
  },
];

// The iPhone app's current status (matches IphoneBeta.jsx).
export const IPHONE_NOTE =
  "Vocello for iPhone stays on 3.2.1 on the App Store, with the earlier engine. The iPhone app gets the new one in a later version.";

export const UPGRADE_NOTE =
  "Upgrading from 3.2.x or 3.1? Choose Vocello > Check for Updates, or install the new DMG as usual. History, saved voices, settings and installed models carry over with no model download. Upgrading from 3.0? Choose Vocello > Check for Updates; on first launch Vocello replaces your 3.0 models by the one model per mode on an unmetered network (about 4.7 GB for all three; Not Now stops it). Upgrading from 2.x? Install the new DMG by hand once. The models you had installed are replaced the same way.";

export const QUALITY_NOTE =
  "Take quality in 4.0 is not verified by human listening, and 4.0 repeats the mistakes of 3.2.1. Automated checks catch gross failures (silence, a cut-off or unfinished take, missing words, the wrong language), and a take can still carry subtle defects; generate again for a different take. A seed from 3.1 or 3.2.x reproduces its take if that take came from a Mac with an M5 or later and macOS 26.2 or later. Earlier versions could speak differently on other Macs and on iPhones.";
