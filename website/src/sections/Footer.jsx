import React from "react";
import { RELEASES, RELEASE_NOTES, REPO } from "../data/credits.js";

// Home sections are plain anchors on the home page and "/#id" elsewhere.
const PRODUCT_LINKS = [
  { hash: "#workflows", label: "Voices" },
  { hash: "#listen", label: "Listen" },
  { hash: "#how-it-runs", label: "Privacy" },
  { hash: "#iphone", label: "iPhone" },
  { hash: "#whats-new", label: "What's new" },
  { path: "/cli/", label: "Command line" },
  { path: "/engineering/", label: "Engineering" },
  { hash: "#download", label: "Download", everyPage: true },
  { path: "/support/", label: "Support" },
  { path: "/privacy/", label: "Privacy policy" },
  { path: "/terms/", label: "Terms of use" },
];

/** @param {{ page?: string }} props */
export const Footer = ({ page = "home" }) => (
  <footer className="footer">
    <div className="container">
      <div className="footer-inner">
        <div className="footer-brand">
          <div className="brand">
            <img className="brand-mark brand-mark--footer" src="/assets/vocello-header-mark.png" width={84} height={72} alt="" />
            <span className="brand-name brand-name--footer">Vocello</span>
          </div>
          <p>
            A local, private AI voice studio for Apple Silicon Macs and iPhones, with a command
            line for scripts and AI agents. Vocello is the continuation of QwenVoice, signed for
            macOS 26 and iOS 26.
          </p>
        </div>

        <div className="footer-cols">
          <div className="footer-col">
            <h2>Product</h2>
            <ul>
              {PRODUCT_LINKS.map((link) => (
                <li key={link.label}>
                  <a href={link.path ?? (page === "home" || link.everyPage ? link.hash : `/${link.hash}`)}>
                    {link.label}
                  </a>
                </li>
              ))}
            </ul>
          </div>
          <div className="footer-col">
            <h2>Open source</h2>
            <ul>
              <li><a href={REPO} target="_blank" rel="noreferrer">GitHub</a></li>
              <li><a href={RELEASE_NOTES} target="_blank" rel="noreferrer">Release notes</a></li>
              <li><a href={RELEASES} target="_blank" rel="noreferrer">Releases</a></li>
              <li><a href={`${REPO}/blob/main/docs/reference/qwen3-tts-prompting-guide.md`} target="_blank" rel="noreferrer">Docs</a></li>
              <li><a href={`${REPO}/blob/main/LICENSE`} target="_blank" rel="noreferrer">MIT License</a></li>
            </ul>
          </div>
        </div>
      </div>

      <div className="footer-legal">
        <span>© 2026 Vocello. Released under the MIT License.</span>
        <span>Voice cloning is for voices you own or have permission to use.</span>
      </div>
    </div>
  </footer>
);
