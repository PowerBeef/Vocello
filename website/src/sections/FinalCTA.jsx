import React from "react";
import { Icon } from "../components/Icon.jsx";
import {
  APP_STORE,
  CLI_PKG,
  CREDITS,
  MAC_DMG,
  RELEASES,
  RELEASE_FALLBACK,
  RELEASE_NOTES,
} from "../data/credits.js";
import { FALLBACK_MAC_RELEASE, STABLE_MAC_RELEASE } from "../data/release.js";

export const FinalCTA = () => (
  <section id="download" className="final-cta-section" aria-labelledby="download-title">
    <div className="container cta-block">
      <div className="cta-aura" aria-hidden="true" />
      <img className="cta-icon" src="/assets/apple-touch-icon.png" width={180} height={180} alt="" />
      <h2 id="download-title" className="cta-title">Local by design. Yours to keep.</h2>
      <p className="cta-body">
        Vocello {STABLE_MAC_RELEASE.version} for Mac. Free and open source, signed and notarized,
        and it updates itself.
      </p>
      <div className="hero-ctas cta-actions">
        <a tabIndex={0} className="btn btn-primary btn-large" href={MAC_DMG}>
          <Icon name="apple" size={17} />
          Download for Mac
        </a>
      </div>
      <p className="cta-alt">
        <a className="cta-meta-link" href={APP_STORE} target="_blank" rel="noreferrer">Download for iPhone on the App Store</a>
        <span className="cta-meta-sep" aria-hidden="true">·</span>
        <a className="cta-meta-link" href={CLI_PKG}>Get the command line package</a>
      </p>
      <p className="cta-models">
        Needs macOS 26 on Apple Silicon with 8 GB of memory, 16 GB or more for long projects.
        Open the disk image and drag Vocello to Applications. Models are not bundled: each mode's
        model downloads once from Hugging Face, about 2.2 GB on its own. Coming from 3.2.0 or 3.1,
        your installed models stay ready with no new download; coming from 3.0, the Mac app updates
        the models you installed, about 4.7 GB for all three.
      </p>
      <p className="cta-meta">
        <a href={RELEASE_NOTES} target="_blank" rel="noreferrer" className="cta-meta-link">Release notes</a>
        <span className="cta-meta-sep" aria-hidden="true">·</span>
        <a href={RELEASES} target="_blank" rel="noreferrer" className="cta-meta-link">All releases</a>
        <span className="cta-meta-sep" aria-hidden="true">·</span>
        <span>
          On macOS 15:{" "}
          <a href={RELEASE_FALLBACK} target="_blank" rel="noreferrer" className="cta-meta-link">
            QwenVoice {FALLBACK_MAC_RELEASE.version}
          </a>
        </span>
      </p>
      <div className="cta-credits">
        <span className="cta-credits-label">Built on</span>
        <ul className="cta-credits-list" role="list">
          {CREDITS.map((c) => (
            <li key={c.name}>
              <a href={c.href} target="_blank" rel="noreferrer">{c.name}</a>
            </li>
          ))}
        </ul>
      </div>
    </div>
  </section>
);
