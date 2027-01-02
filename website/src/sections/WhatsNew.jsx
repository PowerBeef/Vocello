import React from "react";
import { Icon } from "../components/Icon.jsx";
import { RELEASE_NOTES } from "../data/credits.js";
import { HIGHLIGHTS, IPHONE_NOTE, UPGRADE_NOTE, WHATS_NEW_VERSION } from "../data/whatsnew.js";

// The home page names the changes people notice; the release notes carry every one.
const ON_HOME = [
  "The speech of 3.2.1 on a new engine",
  "Faster takes",
  "Much lighter on memory",
  "A live preview that suits your Mac",
  "Long projects play as they go",
  "No new model download",
];
const highlights = ON_HOME.map((k) => HIGHLIGHTS.find((item) => item.k === k)).filter((item) => item !== undefined);

export const WhatsNew = () => (
  <section className="section whatsnew-section" id="whats-new" aria-labelledby="whatsnew-title">
    <div className="container">
      <header className="section-head">
        <p className="section-note">Released January 2027</p>
        <h2 id="whatsnew-title" className="section-title">What's new in {WHATS_NEW_VERSION}</h2>
        <p className="section-sub">
          The Mac app and the command line speak like 3.2.1, on a new engine that is faster and
          needs much less memory, with no model download from 3.1 or 3.2.x.{" "}
          {IPHONE_NOTE}
        </p>
      </header>
      <ul className="whatsnew-grid" role="list">
        {highlights.map((item, index) => (
          <li className="whatsnew-item" key={item.k} style={{ "--i": index }}>
            <h3 className="whatsnew-k">{item.k}</h3>
            <p className="whatsnew-v">{item.short}</p>
          </li>
        ))}
      </ul>
      <p className="whatsnew-upgrade">{UPGRADE_NOTE}</p>
      <p className="section-more">
        <a tabIndex={0} className="more-link" href={RELEASE_NOTES} target="_blank" rel="noreferrer">
          Read every change in the release notes
          <Icon name="arrow-right" size={16} />
        </a>
      </p>
    </div>
  </section>
);
