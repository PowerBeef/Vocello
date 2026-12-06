import React from "react";
import { Screenshot } from "../components/Screenshot.jsx";
import { Icon } from "../components/Icon.jsx";
import { APP_STORE } from "../data/credits.js";

export const IphoneBeta = () => (
  <section className="section iphone-section" id="iphone" aria-labelledby="iphone-title">
    <div className="container iphone-layout">
      <div className="iphone-copy">
        <p className="section-note">Vocello for iPhone</p>
        <h2 id="iphone-title" className="section-title">The same studio, in your pocket.</h2>
        <p className="section-sub">
          Built-in Voice, Voice Design and Voice Cloning run locally on the phone, with
          microphone recording and local history.
        </p>
        <p className="iphone-status">
          Vocello 3.2 is live on the App Store, running the same local engine as the Mac app.
          Generation, listening, History, Saved Voices and Built-in Voice export are free; an
          optional one-time purchase unlocks exporting Voice Design and Voice Cloning audio.
        </p>
        <div className="hero-ctas iphone-ctas">
          <a className="btn btn-primary" href={APP_STORE} target="_blank" rel="noreferrer">
            <Icon name="apple" size={16} />
            Download on the App Store
          </a>
        </div>
        <p className="iphone-meta">iPhone 15 Pro or newer (and eligible 8 GB+ iPads) · iOS 26 or later · EU availability pending Apple trader verification</p>
      </div>
      <figure className="iphone-stage">
        <div className="iphone-aura" aria-hidden="true" />
        <div className="phone-frame">
          <Screenshot
            className="iphone-shot"
            src="/assets/screens/ios-studio.png"
            width={780} height={1696}
            alt="Vocello 3.2 Studio running on an iPhone, playing a Built-in Voice take with Aiden"
          />
        </div>
      </figure>
    </div>
  </section>
);
