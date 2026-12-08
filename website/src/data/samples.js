/* `wave` arrays are per-bar RMS envelopes computed from the actual sample
   files by scripts/render-waveforms.mjs, so the Listen rows literally show
   the local render. Regenerate them whenever a sample WAV changes.
   Provenance: every sample predates 3.0. The narrator and Aiden files arrived
   with the site's first commit (2026-05-20, the Vocello 2.0.0 release day);
   the Ono Anna and Ryan files landed on 2026-07-28 (87e19bc3). Each row keeps
   the delivery that produced it, so Aiden's row still says Excited, a preset
   3.0 folds into Happy. Never present these files as 3.0 takes. */
export const SAMPLES = [
  {
    id: "narrator",
    name: "British narrator",
    mode: "Voice Design",
    color: "var(--lavender-300)",
    voice: "A warm, deep narrator with a subtle British accent.",
    quote: "The valley opens after the last bend, slow, and quieter than the road would suggest.",
    duration: "0:08",
    delivery: "Calm",
    src: "/assets/voice-samples/voice-design-calm-subtle.wav",
    wave: [0.36, 0.62, 1, 0.73, 0.74, 0.46, 0.54, 0.64, 0.3, 0.59, 0.62, 0.16, 0.75, 0.67, 0.35, 0.06, 0.06, 0.06, 0.07, 0.26, 0.88, 0.62, 0.32, 0.14, 0.34, 0.43, 0.64, 0.78, 0.5, 0.56, 0.51, 0.75, 0.44, 0.29, 0.18, 0.52, 0.43, 0.12, 0.06, 0.06],
  },
  {
    id: "host",
    name: "Aiden",
    mode: "Built-in Voice",
    color: "var(--gold-300)",
    voice: "Aiden, English native",
    quote: "Hey, welcome back to Field Notes. Today we're walking through the demo build, end to end.",
    duration: "0:06",
    delivery: "Excited",
    src: "/assets/voice-samples/custom-voice-aiden-excited.wav",
    wave: [0.64, 0.57, 0.11, 0.08, 1, 0.61, 0.69, 0.24, 0.12, 0.78, 0.42, 0.33, 0.08, 0.06, 0.06, 0.18, 0.59, 0.57, 0.46, 0.3, 0.24, 0.45, 0.18, 0.4, 0.48, 0.65, 0.71, 0.79, 0.23, 0.06, 0.06, 0.21, 0.52, 0.34, 0.06, 0.42, 0.19, 0.42, 0.23, 0.07],
  },
  {
    id: "japanese",
    name: "Ono Anna",
    mode: "Built-in Voice",
    color: "var(--gold-300)",
    voice: "Ono Anna, Japanese native",
    lang: "ja",
    quote: "音声はすべて、このMacの上で生成されます。台本も声も、どこにもアップロードされません。",
    duration: "0:09",
    delivery: "Neutral",
    src: "/assets/voice-samples/custom-voice-ono-anna-japanese.wav",
    wave: [0.2, 0.36, 0.22, 0.34, 0.06, 0.06, 0.51, 1, 0.54, 0.63, 0.42, 0.3, 0.45, 0.26, 0.38, 0.06, 0.06, 0.06, 0.06, 0.08, 0.32, 0.31, 0.3, 0.53, 0.18, 0.06, 0.06, 0.67, 0.99, 0.84, 0.58, 0.93, 0.39, 0.46, 0.29, 0.37, 0.06, 0.06, 0.06, 0.06],
  },
  {
    id: "narration",
    name: "Ryan",
    mode: "Built-in Voice",
    color: "var(--gold-300)",
    voice: "Ryan, English native",
    quote: "Chapter one. The harbor was quiet at that hour, and the water held the last of the light. She walked the length of the pier with her notes in one hand…",
    duration: "0:31",
    delivery: "Calm",
    src: "/assets/voice-samples/custom-voice-ryan-calm-narration.wav",
    wave: [0.7, 0.41, 0.7, 0.81, 0.54, 0.85, 0.94, 0.68, 0.37, 0.5, 0.64, 0.5, 0.67, 0.52, 0.61, 1, 0.71, 0.32, 0.55, 0.58, 0.48, 0.6, 0.52, 0.88, 0.64, 0.63, 0.79, 0.74, 0.86, 0.21, 0.46, 0.72, 0.56, 0.46, 0.56, 0.2, 0.48, 0.68, 0.6, 0.49],
  },
];

/* The delivery roster as the app's delivery menu groups and orders it: the
   distinct deliveries (EmotionPreset.distinctDeliveryIDs, the release notes'
   measured group) first, then the directional hints. */
export const DELIVERY_GROUPS = [
  { id: "distinct", label: "Distinct deliveries" },
  { id: "hint", label: "Directional hints" },
];

export const DELIVERIES = [
  { label: "Neutral", color: "var(--emotion-neutral)", group: "distinct" },
  { label: "Sad", color: "var(--emotion-sad)", group: "distinct" },
  { label: "Calm", color: "var(--emotion-calm)", group: "distinct" },
  { label: "Whisper", color: "var(--emotion-whisper)", group: "distinct" },
  { label: "Happy", color: "var(--emotion-happy)", group: "hint" },
  { label: "Angry", color: "var(--emotion-angry)", group: "hint" },
  { label: "Fearful", color: "var(--emotion-fearful)", group: "hint" },
  { label: "Surprised", color: "var(--emotion-surprised)", group: "hint" },
];

export const DELIVERY_COLORS = {
  Neutral: "#8C8F9B",
  Happy: "#F2C74D",
  Sad: "#8C9EC7",
  Angry: "#C75233",
  Fearful: "#9E80C7",
  Surprised: "#5FB8C2",
  Whisper: "#9E9EA8",
  Dramatic: "#C785A8",
  Calm: "#9EBC9E",
  Excited: "#EB9452",
};
