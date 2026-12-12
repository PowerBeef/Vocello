import React, { useEffect, useRef, useState } from "react";
import { Icon } from "../components/Icon.jsx";
import { Waveform } from "../components/Waveform.jsx";
import { SAMPLES, DELIVERIES, DELIVERY_GROUPS } from "../data/samples.js";

const MEDIA_EVENT = "vocello:media-play";

export const Listen = () => {
  const [playing, setPlaying] = useState(/** @type {string | null} */ (null));
  const [unavailable, setUnavailable] = useState(false);
  const audioRef = useRef(/** @type {HTMLAudioElement | null} */ (null));
  const attempt = useRef(0);

  useEffect(() => {
    const onExternalPlay = (/** @type {Event} */ event) => {
      const detail = /** @type {CustomEvent<{ source?: string }>} */ (event).detail;
      if (detail?.source !== "listen") {
        attempt.current += 1;
        audioRef.current?.pause();
        setPlaying(null);
      }
    };
    window.addEventListener(MEDIA_EVENT, onExternalPlay);
    return () => {
      attempt.current += 1;
      window.removeEventListener(MEDIA_EVENT, onExternalPlay);
    };
  }, []);

  const announcePlay = () => {
    window.dispatchEvent(new CustomEvent(MEDIA_EVENT, { detail: { source: "listen" } }));
  };

  const stop = () => {
    attempt.current += 1;
    setPlaying(null);
  };

  const failed = () => {
    stop();
    setUnavailable(true);
  };

  const togglePlay = (sample) => {
    const audio = audioRef.current;
    if (!audio) return;
    const sameSource = audio.getAttribute("src") === sample.src;
    if (sameSource && !audio.paused && !audio.ended && !audio.error) {
      stop();
      audio.pause();
      return;
    }
    const request = ++attempt.current;
    setUnavailable(false);
    announcePlay();
    if (!sameSource || audio.error) audio.src = sample.src;
    setPlaying(sample.id);
    // Replacing the source rejects the previous play promise asynchronously.
    audio.play().catch(() => {
      if (request === attempt.current) failed();
    });
  };

  return (
    <section className="section listen-section" id="listen" aria-labelledby="listen-title">
      <audio
        ref={audioRef}
        preload="none"
        onPlay={({ currentTarget }) => {
          if (currentTarget.paused || currentTarget.ended || currentTarget.error) return;
          const sample = SAMPLES.find((s) => s.src === currentTarget.getAttribute("src"));
          if (!sample) return;
          announcePlay();
          setPlaying(sample.id);
          setUnavailable(false);
        }}
        onPause={({ currentTarget }) => {
          if (currentTarget.paused) stop();
        }}
        onEnded={({ currentTarget }) => {
          if (currentTarget.ended) stop();
        }}
        onError={({ currentTarget }) => {
          if (currentTarget.error) failed();
        }}
      />
      <div className="container">
        <div className="section-head listen-head">
          <p className="section-note">Listen first</p>
          <h2 id="listen-title" className="section-title">Hear it before you install.</h2>
          <p className="section-sub">
            Four takes made locally, from a built-in speaker or a voice described in words,
            including a Japanese line and a 31 second narration. They were made with versions
            before 3.0, so one uses Excited, a delivery folded into Happy since 3.0.
          </p>
        </div>

        <div role="status">
          {unavailable ? <p className="section-sub">This sample couldn’t play. Try again or choose another sample.</p> : null}
        </div>
        <ul className="listen-rows" role="list">
          {SAMPLES.map((s) => {
            const isPlaying = playing === s.id;
            return (
              <li
                key={s.id}
                className={`listen-row ${isPlaying ? "is-playing" : ""}`}
                style={{ "--row-mode": s.color }}
              >
                <div className="listen-row-meta">
                  <span className="listen-mode">
                    <span className="swatch" aria-hidden="true" />
                    {s.mode}
                  </span>
                  <span className="listen-voice" title={s.voice}>{s.voice}</span>
                </div>
                <blockquote className="listen-quote" lang={s.lang}>
                  &ldquo;{s.quote}&rdquo;
                </blockquote>
                <div className="listen-row-controls">
                  {/* Explicit tab order keeps WebKit in Listen after a section jump. */}
                  <button
                    tabIndex={0}
                    type="button"
                    className="play-btn"
                    aria-label={`${isPlaying ? "Pause" : "Play"} ${s.mode} sample: ${s.name}`}
                    aria-pressed={isPlaying}
                    onClick={() => togglePlay(s)}
                  >
                    <Icon name={isPlaying ? "pause" : "play"} size={14} />
                  </button>
                  <div className="listen-row-wave" aria-hidden="true">
                    <Waveform playing={isPlaying} color={s.color} wave={s.wave} bars={40} />
                  </div>
                  <span className="listen-row-stats">
                    {s.delivery}<span className="listen-sep" aria-hidden="true">·</span>{s.duration}
                  </span>
                </div>
              </li>
            );
          })}
        </ul>

        <div className="listen-deliveries">
          <p className="listen-deliveries-sub">
            Built-in Voice and Voice Design shape each take with a delivery preset, or one you
            describe in your own words. The hints shape energy and pace; the named emotion may
            not come through on every take.
          </p>
          {DELIVERY_GROUPS.map((group) => (
            <React.Fragment key={group.id}>
              <div className="vc-label" id={`delivery-${group.id}-label`}>{group.label}</div>
              <div className="try-chips" role="list" aria-labelledby={`delivery-${group.id}-label`}>
                {DELIVERIES.filter((d) => d.group === group.id).map((d) => (
                  <span key={d.label} role="listitem" className="chip" style={{ "--chip-color": d.color }}>
                    <span className="swatch" aria-hidden="true" />
                    {d.label}
                  </span>
                ))}
              </div>
            </React.Fragment>
          ))}
        </div>
      </div>
    </section>
  );
};
