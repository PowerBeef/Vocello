"""Serve one verified local listening slot. Only a human submission writes a final ballot."""
from __future__ import annotations

import fcntl
import hashlib
import http.server
import json
from pathlib import Path
import re
import threading

from qc import bridge_panel, clone_identity, clone_panel, korean_panel, multimodal, review_panel, store
from qc.speech_cache import check, identity, locked

MEDIA = ("audio", "context", "reference", "first", "second")
STAGES = ("blind", "fidelity", "identity")


def verified(layout: store.Layout, study: str, stage: str, slot: str) -> Ballot:
    """Rebuild the actual template with each study's reader. Never create a stage here."""
    check(slot in review_panel.RATERS and stage in STAGES and (stage != "identity" or study == "clone"))
    params = store.read_json(layout.config / "listening-studies.json")[study]
    name = multimodal.validate_session_name(params["session"])
    root = layout.private / ("bridge-panels" if study == "paired" else "multimodal") / name
    check(root.is_dir() and root.resolve() == root.absolute())
    templates = {}

    def read(path: Path, template: dict) -> None:
        check(path.parent == root / stage and path.stem == template["slot"] and path.stem not in templates)
        templates[path.stem] = template

    with locked(layout) as head:
        if study == "korean":
            rows, receipt = korean_panel._sources(layout, params["original"], params["run"],
                                                 params["control"], params["secondary"])
            korean_panel._study(root, rows, receipt, stage, reader=read)
        elif study == "paired":
            rows, _ = bridge_panel._sources(layout, params["original"], params["followup"])
            copies, _ = bridge_panel._copies(rows)
            bridge_panel._study(root, rows, copies, stage, reader=read)
        else:
            check(study == "clone")
            rule, rows, takes, _, receipt = clone_identity._sources(
                layout, head, params["directory"], params["isolation"], params["run"], params["references"])
            clone_panel.study(root, clone_panel.select(rule, rows, takes), receipt, stage, reader=read)
        check(set(templates) == set(review_panel.RATERS))
        return Ballot(root, stage, templates[slot])


class Ballot:
    def __init__(self, root: Path, stage: str, template: dict):
        self.root = root
        self.stage = stage
        self.template = template
        self.file = root / stage / (template["slot"] + ".json")
        self.draft = self.file.with_suffix(".draft.json")
        self.lock = threading.Lock()
        self.dependencies = {root / "key.json": template["packetSHA256"]}
        for earlier in STAGES[:STAGES.index(stage)]:
            hashes = template[earlier + "BallotSHA256"]
            for slot, digest in zip(review_panel.RATERS, hashes, strict=True):
                self.dependencies[root / earlier / f"{slot}.json"] = digest
        self.media: dict[str, tuple[Path, str]] = {}
        self.items = []
        for i, row in enumerate(template["items"]):
            public = {k: row[k] for k in ("language", "intendedText")} if stage == "fidelity" else {}
            for field in MEDIA:
                if field in row:
                    # Use only the regenerated, source-verified template. Paths never come from the browser.
                    path = root / row[field]
                    check(path.parent.parent == root and path.resolve() == path.absolute() and path.suffix == ".wav")
                    address = f"/clips/{i}/{field}"
                    self.media[address] = (path, store.sha256_file(path))
                    public[field] = address
            self.items.append(public)
        self._check_inputs()
        self.state()

    def _check_inputs(self) -> None:
        for path, digest in self.dependencies.items():
            check(path.resolve() == path.absolute() and identity(store.read_json(path)) == digest)
        for path, digest in set(self.media.values()):
            check(path.resolve() == path.absolute() and store.sha256_file(path) == digest)

    def _state(self) -> dict:
        check(self.file.resolve() == self.file.absolute() and self.draft.resolve() == self.draft.absolute())
        saved = store.read_json(self.file)
        finished = saved != self.template
        if finished:
            review_panel._votes(self.template, saved)
        elif self.draft.exists():
            saved = store.read_json(self.draft)
        check(dict(saved, items=[]) == dict(self.template, items=[]))
        answers = []
        for row, expected in zip(saved["items"], self.template["items"], strict=True):
            vote = row["vote"]
            check(dict(row, vote=None) == expected and (vote is None or vote in self.template["choices"]))
            answers.append(vote)
        return {"phase": self.stage, "slot": self.template["slot"], "revision": identity([saved, finished]),
                "items": self.items, "choices": self.template["choices"], "answers": answers, "finished": finished}

    def state(self) -> dict:
        with self.lock:
            return self._state()

    def save(self, payload: dict) -> dict:
        with self.lock, self.root.joinpath("key.json").open("rb") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            current = self._state()
            check(not current["finished"] and payload["revision"] == current["revision"])
            rows = [dict(item, vote=vote) for item, vote in zip(self.template["items"], current["answers"], strict=True)]
            updated = dict(self.template, items=rows)
            if payload.get("submit") is True:
                check(set(payload) == {"revision", "submit"})
                self._check_inputs()
                review_panel._votes(self.template, updated)
                store.write_json_atomic(self.file, updated)
            else:
                check(set(payload) == {"revision", "index", "vote"})
                i, vote = payload["index"], payload["vote"]
                check(type(i) is int and 0 <= i < len(rows) and vote in self.template["choices"])
                rows[i]["vote"] = vote
                store.write_json_atomic(self.draft, updated)
            return self._state()


class Listener(http.server.ThreadingHTTPServer):
    def __init__(self, ballot: Ballot, port: int = 0):
        self.ballot = ballot
        super().__init__(("127.0.0.1", port), Handler)
        self.origin = f"http://127.0.0.1:{self.server_port}"


class Handler(http.server.BaseHTTPRequestHandler):
    server: Listener

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        pass

    def _send(self, code: int, body: bytes = b"", mime: str = "text/plain", span: str | None = None) -> None:
        self.send_response(code)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; connect-src 'self'; script-src 'self'; style-src 'self'; "
                         "img-src data:; media-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        if mime == "audio/wav":
            self.send_header("Accept-Ranges", "bytes")
        if span:
            self.send_header("Content-Range", span)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _local(self) -> bool:
        return (self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}"
                and self.headers.get("Origin", self.server.origin) == self.server.origin)

    def do_GET(self) -> None:  # noqa: N802
        if not self._local():
            return self._send(403)
        pages = {"/": ("index.html", "text/html"), "/listen.css": ("listen.css", "text/css"),
                 "/listen.js": ("listen.js", "text/javascript")}
        try:
            if self.path in pages:
                file, mime = pages[self.path]
                return self._send(200, (Path(__file__).parent / "listener" / file).read_bytes(), mime + "; charset=utf-8")
            ballot = self.server.ballot
            if self.path == "/state":
                return self._send(200, json.dumps(ballot.state()).encode(), "application/json")
            if self.path in ballot.media:
                path, digest = ballot.media[self.path]
                check(path.resolve() == path.absolute())
                data = path.read_bytes()
                check(hashlib.sha256(data).hexdigest() == digest)
                header = self.headers.get("Range")
                if not header:
                    return self._send(200, data, "audio/wav")
                size = len(data)
                match = re.fullmatch(r"bytes=(\d{1,16})-(\d{0,16})", header)
                if match:
                    start = int(match[1])
                    end = min(int(match[2]) if match[2] else size - 1, size - 1)
                    if start <= end:
                        return self._send(206, data[start:end + 1], "audio/wav", f"bytes {start}-{end}/{size}")
                return self._send(416, span=f"bytes */{size}")
            self._send(404)
        except (BrokenPipeError, ConnectionResetError):
            return
        except (OSError, TypeError, KeyError, ValueError):
            self._send(409)

    do_HEAD = do_GET

    def do_POST(self) -> None:  # noqa: N802
        if not self._local() or self.headers.get("Origin") != self.server.origin or self.path != "/vote":
            return self._send(403)
        try:
            length = int(self.headers.get("Content-Length") or 0)
            check(0 < length <= 512 and self.headers.get_content_type() == "application/json")
            payload = json.loads(self.rfile.read(length))
            check(isinstance(payload, dict))
            saved = self.server.ballot.save(payload)
            self._send(200, json.dumps(saved).encode(), "application/json")
        except (BrokenPipeError, ConnectionResetError):
            return
        except (OSError, TypeError, KeyError, ValueError):
            self._send(409)


def serve(ballot: Ballot, port: int) -> None:
    with Listener(ballot, port) as server:
        print(f"Open {server.origin}/ on this Mac. Press Control-C to stop.", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
