import React from "react";

/*
  Measured performance, from the repository's tracked benchmark records:
  - RTF bars: the warm-take medians `python3 scripts/generate_readme_charts.py` prints, pooled
    over up to five canonical records that share the comparison key and app build of the newest
    one (the anchor). The provenance line below mirrors the chart footer, as the generator prints
    it: "Record <anchor>" for one record, "Median of N records through <anchor>" for more.
    The generator's `--check` fails when a new canonical record changes the charts.
    RTF is the standard real-time factor: seconds of generation per second of audio, lower is
    faster, below 1.0 audio is produced quicker than it plays.
  - The records of 3.2.1 (375ee3af) and of the first Metal 4 engine (b34627be, which also says
    4.0.0 build 37) stay as history in benchmarks/HISTORY.md. Neither describes this release.
  Values are warm-take medians measured on the Mac mini M6 (16 GB), the canonical host since
  2026-09-22 (roadmap AV-17). The Mac mini M2 (8 GB) remains the support floor; its records are an
  earlier series, never compared with the M6's.
  This section is a maintained whole-package surface (docs/reference/macos-release-qa.md
  "Technical sections are maintained surfaces"): refresh facts each release, never a
  single-release billboard.
  The comparison with 3.2.1 (196 recordings), the command line figures for time, energy and memory
  and their dates are in docs/releases/v4.0.0.md and docs/reference/claude-takeover-plan.md.
*/
const MODES = [
  { name: "Built-in Voice", tone: "var(--mode-custom)", takes: [0.33, 0.24, 0.23] },
  { name: "Voice Design", tone: "var(--mode-design)", takes: [0.31, 0.24, 0.22] },
  { name: "Voice Cloning", tone: "var(--mode-clone)", takes: [0.32, 0.25, 0.22] },
];
const LENGTHS = ["short", "medium", "long"];
const RTF_SCALE_MAX = 1.2;
const RTF_TICKS = [0.25, 0.5, 0.75, 1.0];

const LEDGER = [
  {
    k: "Swift and Metal 4",
    v: "Vocello's own engine runs the model inside the app, with no Python and no local server. Up to 3.2.1 the engine ran on Apple's MLX. 4.0 runs MLX's GPU programs compiled ahead of time for Metal 4, and joins many of their small steps into one without changing a rounding.",
  },
  {
    k: "The speech of 3.2.1",
    v: "The same request and seed give the take that 3.2.1 gives on a Mac with an M5 or later. On a Mac mini M6, all 196 recordings of the comparison have the same samples, 72.5 million in all: three modes, ten languages, long scripts and batches. They matched with the neural accelerators of that Mac on and off. No other Mac has been compared yet.",
  },
  {
    k: "Faster than 3.2.1",
    v: "On the Mac mini M6, a take from the command line needs about 22 percent less time than with 3.2.1 (RTF 0.22 against 0.28), and the GPU uses about a quarter less energy.",
  },
  {
    k: "One model per mode",
    v: "Each mode runs a single mixed-precision model, so there is no Speed or Quality choice to make. It keeps the 4-bit model's size and puts its attention layers at 8 bits, about 180 MB more. It was chosen for 3.1 by machine screens whose decision rules were recorded before their takes were generated: 192 clone takes in six languages, 72 long-form projects and 144 single takes, against both 3.0 models. It finished 65 of the 72 long-form projects, against 56 for the 3.0 Speed model and 68 for Quality, and its download is 2.23 GB per mode, against 2.05 GB and 2.82 GB.",
  },
  {
    k: "One engine for app and terminal",
    v: "The Mac app runs the engine in-process, with no separate service. The vocello command line hosts the same engine through the Mac app's engine store, with the same admission and memory checks and no UI. The engine trims its caches under memory pressure and unloads an idle model. The iPhone app on the App Store still has the engine of 3.2.1.",
  },
  {
    k: "Light on memory",
    v: "Audio leaves the engine chunk by chunk through a bounded queue, and the model is read straight from its verified file. In a normal take from the command line on the Mac mini M6, Vocello's own memory peaks at 174 to 188 MiB, where 3.2.1 needed 2.3 to 2.8 GiB. The Mac app peaks at about 0.3 GiB instead of 2.6 GiB. With the model, about 2.0 GiB is in use during a take from the command line, against 2.0 to 2.4 GiB.",
  },
  {
    k: "Reproducible by construction",
    v: "Every request carries its own seed and sampler state, so the same request and seed reproduce a take. A change to the engine must leave every sample of the recordings with fixed seeds as it was. What this means for seeds from earlier versions is listed under the limitations.",
  },
  {
    k: "Honest benchmarks",
    v: "Published records are pass-only with a strict privacy allowlist, and each take carries typed quality verdicts. The lane once caught its own measurement bias: disabling the harness's screen recording moved the same take by 55 percent.",
  },
];

// The speed chart is HTML, not a fixed-width SVG: its bars reflow with the
// panel, so labels keep their size on a phone instead of shrinking with a
// scaled drawing. Bar lengths and gridlines share one scale (--rtf, 0 to 1 of
// RTF_SCALE_MAX).
const scale = (value) => Math.min(value, RTF_SCALE_MAX) / RTF_SCALE_MAX;

const RtfChart = () => (
  <div
    className="rtf-chart"
    role="img"
    aria-label="Warm real-time factor of each mode's model by script length, lower is faster, measured on a Mac mini M6 with 16 GB. Built-in Voice 0.23 to 0.33, Voice Design 0.22 to 0.31, Voice Cloning 0.22 to 0.32. Every bar sits below the real-time line at 1.0."
  >
    {MODES.map((mode) => (
      <div className="rtf-group" key={mode.name} style={{ "--bar-tone": mode.tone }}>
        <p className="rtf-mode">
          <span className="rtf-dot" aria-hidden="true" />
          {mode.name}
        </p>
        {mode.takes.map((value, i) => (
          <div className="rtf-row" key={LENGTHS[i]}>
            <span className="rtf-len">{LENGTHS[i]}</span>
            <span className="rtf-track" style={{ "--rtf": scale(value) }}>
              <span className="rtf-bar" />
              <span className="rtf-val">{value.toFixed(2)}</span>
            </span>
          </div>
        ))}
      </div>
    ))}
    <div className="rtf-row rtf-axis" aria-hidden="true">
      <span />
      <span className="rtf-track">
        {RTF_TICKS.map((tick) => (
          <span
            key={tick}
            className={`rtf-tick${tick === 1.0 ? " rtf-tick--realtime" : ""}`}
            style={{ "--rtf": scale(tick) }}
          >
            {tick === 1.0 ? (
              <>
                1.0<span className="rtf-tick-note"> real time</span>
              </>
            ) : tick.toFixed(2)}
          </span>
        ))}
      </span>
    </div>
  </div>
);

const SpeedPanel = () => (
  <figure className="perf-panel">
    <RtfChart />
    <figcaption className="perf-caption">
      Warm generation by mode and script length, take medians, with each
      mode's one model in Vocello 4.0 (build 37).
      Translucent app surfaces render solid while audio generates, which leaves
      the GPU to the voice.
    </figcaption>
  </figure>
);

// /engineering/: the full engineering story.
export const EngineeringDetail = () => (
  <section className="section engineering-section" aria-labelledby="eng-title">
    <div className="container">
      <header className="perf-head page-head">
        <p className="section-note">Measured, not promised</p>
        <h1 id="eng-title" className="section-title page-title">A first-party engine, measured take by take.</h1>
        <p className="section-sub">
          The speed chart comes from a canonical record on Vocello's benchmark host, a Mac mini M6
          with 16 GB: Vocello 4.0 (build 37) with each mode's one model, measured on
          January 2, 2027 with Xcode 27.3, the version that builds the release.
          The comparisons with 3.2.1 come from the command line on the same Mac, measured on
          development builds of December 2026. Other Macs can be slower.
          Speed is the real-time factor: seconds of generation per second of audio.
          Below 1.0, audio generates ahead of playback. The chart traces to a tracked record
          in the open repository, and the release notes describe the comparisons with 3.2.1.
        </p>
      </header>
      <div className="perf-layout">
        <SpeedPanel />
        <dl className="eng-ledger" aria-label="How the Vocello engine is built">
          {LEDGER.map((row) => (
            <div className="eng-row" key={row.k}>
              <dt className="eng-k">{row.k}</dt>
              <dd className="eng-v">{row.v}</dd>
            </div>
          ))}
        </dl>
      </div>
      <p className="perf-provenance">
        Record <span className="perf-mono">4b1f1aa6</span> in{" "}
        <a href="https://github.com/PowerBeef/Vocello/blob/main/benchmarks/HISTORY.md" target="_blank" rel="noreferrer">
          benchmarks/HISTORY.md
        </a>
        , reproducible with the repository's benchmark lanes.
      </p>
    </div>
  </section>
);
