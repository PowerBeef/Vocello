"use strict";

const el = id => document.getElementById(id);
const labels = {
  acceptable: "Acceptable", objectionable: "Objectionable", uncertain: "Uncertain",
  faithful: "Faithful", mismatch: "Mismatch", first: "First", second: "Second",
  "both-close": "Both close", "neither-close": "Neither close",
};
const tracks = {audio: "Recording", context: "Full context", reference: "Reference", first: "First", second: "Second"};
const questions = {
  blind: ["Blind listening", "Is the speech acceptable?",
    "Listen for audible problems. Choose uncertain if you cannot judge the recording."],
  fidelity: ["Script fidelity", "Does the speech follow the script?",
    "Check the entire recording against the text. Listen for missing, added or changed words."],
  identity: ["Speaker identity", "Which voice sounds closer to the reference?",
    "Listen to all three recordings. Compare the speaker’s voice, even when the language or words change."],
};
let state, index, audio, selected, busy = false;
const heard = new Set();

function status(text, error = false) {
  el("status").textContent = text;
  el("status").classList.toggle("error", error);
}

function button(text, onClick) {
  const b = document.createElement("button");
  b.textContent = text;
  b.onclick = onClick;
  return b;
}

function clock(t) {
  return Math.floor(t / 60) + ":" + String(Math.floor(t % 60)).padStart(2, "0");
}

function transport() {
  const active = audio && !audio.paused;
  const label = active ? "Pause" : "Play";
  el("play").textContent = label;
  el("play").setAttribute("aria-label", label);
  const now = audio?.currentTime || 0;
  const end = audio?.duration;
  el("duration").textContent = clock(now) + (end ? " / " + clock(end) : "");
  el("position").value = end ? now / end : 0;
}

function stop() {
  const previous = audio;
  audio = null;
  if (previous) {
    previous.pause();
    previous.removeAttribute("src");
    previous.load();
  }
  transport();
}

function setLevel() {
  const volume = Number(el("volume").value);
  el("level").textContent = volume + "%";
  if (audio) audio.volume = volume / 100;
}

function play(restart) {
  if (!audio) {
    const clip = new Audio();
    audio = clip;
    clip.preload = "none";
    setLevel();
    for (const event of ["play", "pause", "timeupdate", "loadedmetadata"]) {
      clip.addEventListener(event, transport);
    }
    clip.onended = () => {
      if (audio !== clip) return;
      heard.add(selected);
      transport();
      controls();
    };
    clip.src = state.items[index][selected];
  }
  if (restart) audio.currentTime = 0;
  if (!restart && !audio.paused) return audio.pause();
  const current = audio;
  current.play().catch(() => {
    if (audio !== current) return;
    stop();
    status("Could not play this recording. Check the local session and retry.", true);
  });
}

function controls() {
  const item = state.items[index];
  const keys = Object.keys(tracks).filter(key => item[key]);
  const missing = keys.filter(k => k !== "context" && !heard.has(k));
  const saved = state.answers[index];
  const locked = busy || !el("confirm").hidden;
  const buttons = keys.map(key => {
    const title = key === "audio" && item.context ? "Excerpt" : tracks[key];
    const b = button(title + (heard.has(key) ? " ✓" : ""), () => {
      if (selected === key) return;
      stop();
      selected = key;
      controls();
    });
    b.setAttribute("aria-pressed", String(key === selected));
    b.disabled = locked;
    return b;
  });
  el("tracks").hidden = keys.length === 1;
  el("tracks").replaceChildren(...buttons);
  el("options").replaceChildren(...state.choices.map((vote, i) => {
    const b = button(labels[vote], () => save({ index, vote }));
    b.setAttribute("aria-pressed", String(vote === saved));
    const k = document.createElement("kbd");
    k.textContent = i + 1;
    b.prepend(k);
    b.disabled = locked || (!saved && missing.length > 0);
    return b;
  }));
  el("hint").textContent = saved ? "Saved. Select a different answer to change it." :
    missing.length ? "Play " + (item.context ? "the excerpt" : missing.map(k => tracks[k].toLowerCase()).join(", ")) +
      " to the end before voting." : "Choose an answer to save it and move to the next open item.";
  el("prev").disabled = locked || index === 0;
  el("next").disabled = locked || index === state.items.length - 1;
  el("submit").hidden = state.answers.includes(null) || !el("confirm").hidden;
  el("next").hidden = !el("submit").hidden && index === state.items.length - 1;
  for (const id of ["play", "restart", "submit"]) el(id).disabled = locked;
  for (const b of el("index").children) b.disabled = locked;
  el("finish").disabled = el("cancel").disabled = busy;
}

function show(i) {
  stop();
  heard.clear();
  index = i;
  const item = state.items[index];
  selected = item.reference ? "reference" : "audio";
  const [title, prompt, instruction] = questions[state.phase];
  const answered = state.answers.filter(Boolean).length;
  el("slot").textContent = "· " + state.slot.toUpperCase();
  el("title").textContent = title;
  el("count").textContent = answered + " / " + state.items.length + " answered";
  el("total").max = state.items.length;
  el("total").value = answered;
  el("trial").hidden = el("keys").hidden = state.finished;
  el("thanks").hidden = !state.finished;
  el("index").replaceChildren();
  if (state.finished) return;
  el("index").replaceChildren(...state.answers.map((answer, n) => {
    const b = button(n + 1, () => show(n));
    b.setAttribute("aria-label", "Item " + (n + 1) + (answer ? ", answered" : ", unanswered"));
    if (index === n) b.setAttribute("aria-current", "true");
    if (answer) b.classList.add("done");
    return b;
  }));
  el("number").textContent = "Item " + (i + 1) + (item.language ? " · " + item.language : "");
  el("prompt").textContent = prompt;
  el("instruction").textContent = item.context ?
    "Judge the excerpt. Ignore cuts at its edges. Use the full context if needed." : instruction;
  el("script").hidden = !item.intendedText;
  el("script").textContent = item.intendedText || "";
  el("script").lang = ({korean: "ko", french: "fr", japanese: "ja", english: "en", german: "de"})[item.language] || "";
  controls();
}

async function save(change) {
  if (busy) return;
  stop();
  busy = true;
  controls();
  status("Saving…");
  try {
    const result = await fetch("/vote", {method: "POST", headers: {"Content-Type": "application/json"},
      body: JSON.stringify({...change, revision: state.revision})});
    if (!result.ok) throw new Error();
    state = await result.json();
    const next = state.answers.findIndex((a, i) => !a && i > index);
    const pending = next < 0 ? state.answers.indexOf(null) : next;
    busy = false;
    show(pending < 0 ? index : pending);
    status(state.finished ? "Submitted" : pending < 0 ? "All answers saved. Review or finish." : "Saved locally");
  } catch {
    status("Save could not be confirmed. Reload this page to check your answers.", true);
  }
}

el("volume").value = 5;
setLevel();
el("volume").oninput = setLevel;
el("play").onclick = () => play(false);
el("restart").onclick = () => play(true);
el("prev").onclick = () => show(index - 1);
el("next").onclick = () => show(index + 1);
el("submit").onclick = () => {
  stop();
  el("confirm").hidden = false;
  controls();
  el("cancel").focus();
};
el("cancel").onclick = () => {
  el("confirm").hidden = true;
  controls();
  el("submit").focus();
};
el("finish").onclick = () => save({submit: true});
document.addEventListener("keydown", e => {
  if (!state || state.finished || busy || !el("confirm").hidden || e.altKey || e.ctrlKey || e.metaKey ||
      e.shiftKey || e.target === el("volume")) return;
  const action = ({" ": "play", r: "restart", ArrowLeft: "prev", ArrowRight: "next"})[e.key];
  const b = action ? el(action) : el("options").children[Number(e.key) - 1];
  if (!b) return;
  e.preventDefault();
  if (!e.repeat && !b.disabled) b.click();
});
window.addEventListener("pagehide", stop);
fetch("/state").then(result => {
  if (!result.ok) throw new Error();
  return result.json();
}).then(initial => {
  state = initial;
  show(Math.max(0, state.answers.indexOf(null)));
  status(state.finished ? "Submitted" : state.answers.some(Boolean) ? "Saved answers restored" : "Ready · Playback starts at 5%");
}).catch(() => status("Could not open the ballot. Verify the local session and reload.", true));
