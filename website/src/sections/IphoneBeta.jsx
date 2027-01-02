import React, { useEffect, useRef, useState } from "react";
import { Icon } from "../components/Icon.jsx";
import { APP_STORE, IOS_SHOWCASE } from "../data/credits.js";

const MEDIA_EVENT = "vocello:media-play";

export const IphoneBeta = () => {
  const [started, setStarted] = useState(false);
  const videoRef = useRef(/** @type {HTMLVideoElement | null} */ (null));

  useEffect(() => {
    const onExternalPlay = (/** @type {Event} */ event) => {
      const detail = /** @type {CustomEvent<{ source?: string }>} */ (event).detail;
      if (detail?.source !== "iphone-video") videoRef.current?.pause();
    };
    window.addEventListener(MEDIA_EVENT, onExternalPlay);
    return () => window.removeEventListener(MEDIA_EVENT, onExternalPlay);
  }, []);

  const startDemo = () => {
    const video = videoRef.current;
    if (!video) return;
    setStarted(true);
    window.dispatchEvent(new CustomEvent(MEDIA_EVENT, { detail: { source: "iphone-video" } }));
    video.play().catch(() => {});
    video.focus({ preventScroll: true });
  };

  return (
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
            Vocello 3.2.1 for iPhone is live on the App Store across 174 territories, including the
            European Union. It uses the same models as the Mac app, with the engine of version 3;
            the new engine of 4.0 comes to the iPhone in a later version. Generation, listening,
            History, Saved Voices and Built-in Voice export are free; an optional one-time purchase
            unlocks exporting Voice Design and Voice Cloning audio.
          </p>
          <div className="hero-ctas iphone-ctas">
            <a tabIndex={0} className="btn btn-primary" href={APP_STORE} target="_blank" rel="noreferrer">
              <Icon name="apple" size={16} />
              Download on the App Store
            </a>
          </div>
          <p className="iphone-meta">iPhone 15 Pro or newer (and eligible 8 GB+ iPads) · iOS 26 or later · Available across 174 territories including the EU</p>
        </div>
        <figure className="iphone-stage">
          <div className="iphone-aura" aria-hidden="true" />
          <div className="phone-frame phone-frame--video">
            <video
              ref={videoRef}
              className="iphone-shot iphone-video"
              src={IOS_SHOWCASE.src}
              poster={IOS_SHOWCASE.poster}
              width={IOS_SHOWCASE.width}
              height={IOS_SHOWCASE.height}
              preload="none"
              playsInline
              controls={started}
              aria-label="Real-time Vocello 3.2 iPhone demo showing Built-in Voice, Voice Design, local transcription, Voice Cloning and History"
              onPlay={({ currentTarget }) => {
                if (currentTarget.paused) return;
                setStarted(true);
                window.dispatchEvent(new CustomEvent(MEDIA_EVENT, { detail: { source: "iphone-video" } }));
              }}
            >
              <track
                kind="captions"
                src={IOS_SHOWCASE.captions}
                srcLang="en"
                label="English"
              />
            </video>
            {!started ? (
              <button
                type="button"
                tabIndex={0}
                className="iphone-video-trigger"
                aria-label={`Play real-time iPhone demo (${IOS_SHOWCASE.duration}, with audio)`}
                onClick={startDemo}
              >
                <span className="iphone-video-trigger-icon" aria-hidden="true">
                  <Icon name="play" size={14} />
                </span>
                <span className="iphone-video-trigger-label">Watch {IOS_SHOWCASE.duration} demo</span>
              </button>
            ) : null}
          </div>
          <figcaption className="iphone-shot-caption">
            Real-time capture on iPhone 17 Pro, uncut ({IOS_SHOWCASE.duration}, with audio): Built-in
            Voice, Voice Design, local transcription, Voice Cloning and History.
          </figcaption>
        </figure>
      </div>
    </section>
  );
};
