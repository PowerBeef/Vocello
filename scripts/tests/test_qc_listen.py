"""Exercise the loopback player only on temporary, silent ballots."""
from __future__ import annotations

from http.client import HTTPConnection
import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_panel, listen, review_panel, store  # noqa: E402


def silence(path: Path, frames: int) -> bytes:
    with wave.open(str(path), "wb") as dest:
        dest.setparams((1, 2, 24000, 0, "NONE", ""))
        dest.writeframes(bytes(frames * 2))
    return path.read_bytes()


def packet(directory: Path) -> tuple:
    copies = [silence(directory / "clip.wav", n) for n in (4000, 5000)]
    rows = [{"pair": "p", "arm": arm, "take": {"audioSHA256": str(n), "text": "<example>", "language": "korean"}}
            for n, arm in enumerate(bridge_panel.ARMS)]
    root = directory / "study"
    bridge_panel._study(root, rows, copies, "blind")
    return root, rows, copies


def open_slot(source: tuple, stage="blind", slot="a") -> listen.Ballot:
    root, rows, copies = source
    ballots = {}
    bridge_panel._study(root, rows, copies, stage, reader=lambda path, data: ballots.update({path.stem: data}))
    return listen.Ballot(root, stage, ballots[slot])


def respond(ballot, **kwargs):
    return ballot.save({"revision": ballot.state()["revision"], **kwargs})


class ListeningTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.source = packet(Path(tmp.name).resolve())
        self.ballot = open_slot(self.source)

    def test_drafts_are_local_and_final_is_explicit_complete_and_immutable(self):
        b = self.ballot
        first = b.state()
        self.assertEqual(first["items"], [{"audio": "/clips/0/audio"}, {"audio": "/clips/1/audio"}])
        for hidden in ("token", "arm", "<example>", "korean", "wav", "packetSHA256"):
            self.assertNotIn(hidden, str(first))
        draft = respond(b, index=0, vote="uncertain")
        self.assertEqual(draft["answers"], ["uncertain", None])
        self.assertEqual(open_slot(self.source).state(), draft)
        self.assertEqual(open_slot(self.source, slot="b").state()["answers"], [None, None])
        self.assertEqual(store.read_json(b.file), b.template)
        with self.assertRaises(ValueError):
            b.save({"revision": first["revision"], "index": 0, "vote": "objectionable"})
        with self.assertRaises(ValueError):
            respond(b, submit=True)
        for i, vote in ((False, "acceptable"), (-1, "acceptable"), (2, "acceptable"), (0, "faithful")):
            with self.assertRaises(ValueError):
                respond(b, index=i, vote=vote)
        respond(b, index=0, vote="acceptable")
        respond(b, index=1, vote="objectionable")
        self.assertEqual(store.read_json(b.file), b.template)
        self.assertTrue(respond(b, submit=True)["finished"])
        final = open_slot(self.source)
        self.assertEqual(final.state()["answers"], ["acceptable", "objectionable"])
        with self.assertRaises(ValueError):
            respond(final, index=1, vote="uncertain")

    def test_fidelity_requires_three_frozen_ballots(self):
        with self.assertRaises(ValueError):
            open_slot(self.source, "fidelity")
        self.assertFalse((self.source[0] / "fidelity").exists())
        for slot in review_panel.RATERS:
            b = open_slot(self.source, slot=slot)
            for i in range(2):
                respond(b, index=i, vote="uncertain")
            respond(b, submit=True)
        root, rows, copies = self.source
        bridge_panel._study(root, rows, copies, "fidelity")
        script = open_slot(self.source, "fidelity")
        self.assertEqual(script.state()["items"][0]["intendedText"], "<example>")
        for i in range(2):
            respond(script, index=i, vote="mismatch")
        earlier = store.read_json(self.ballot.file)
        earlier["items"][0]["vote"] = "acceptable"
        store.write_json_atomic(self.ballot.file, earlier)
        with self.assertRaises(ValueError):
            respond(script, submit=True)
        with self.assertRaises(ValueError):
            open_slot(self.source, "fidelity")

    def test_tamper_draft_and_media(self):
        b = self.ballot
        respond(b, index=0, vote="uncertain")
        respond(b, index=1, vote="uncertain")
        path = b.media["/clips/0/audio"][0]
        path.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            respond(b, submit=True)
        draft = store.read_json(b.draft)
        draft["items"].reverse()
        store.write_json_atomic(b.draft, draft)
        with self.assertRaises(ValueError):
            b.state()
        with self.assertRaises(ValueError):
            open_slot(self.source)

    def test_local_server_has_no_directory_or_generic_file_access(self):
        b = self.ballot
        with listen.Listener(b) as server:
            thread = threading.Thread(target=server.serve_forever, args=(0.01,))
            thread.start()

            def request(path="/state", method="GET", body=None, **headers):
                con = HTTPConnection("127.0.0.1", server.server_port, timeout=3)
                try:
                    con.request(method, path, body, headers)
                    reply = con.getresponse()
                    return reply.status, reply.read(), reply.headers
                finally:
                    con.close()

            try:
                for path in ("/", "/listen.js", "/listen.css", "/state"):
                    code, _, headers = request(path)
                    self.assertEqual(code, 200)
                    self.assertEqual(headers["Cache-Control"], "no-store")
                for path in ("/key.json", "/clips/../key.json", "/blind/b.json", "/clips/0/reference"):
                    self.assertEqual(request(path)[0], 404)
                self.assertEqual(request(Host="outside")[0], 403)
                self.assertEqual(request(Origin="null")[0], 403)
                path = "/clips/0/audio"
                self.assertEqual(request(path, "HEAD")[:2], (200, b""))
                code, data, headers = request(path, Range="bytes=0-3")
                self.assertEqual((code, data), (206, b"RIFF"))
                self.assertTrue(headers["Content-Range"].startswith("bytes 0-3/"))
                self.assertEqual(request(path, Range="bytes=8-2")[0], 416)
                payload = json.dumps({"revision": b.state()["revision"], "index": 0, "vote": "acceptable"})
                args = ("/vote", "POST", payload)
                self.assertEqual(request(*args)[0], 403)
                origin = {"Origin": server.origin, "Content-Type": "application/json"}
                self.assertEqual(request(*args, **origin)[0], 200)
                self.assertEqual(request(*args, **origin)[0], 409)
                self.assertEqual(store.read_json(b.file), b.template)
                b.media[path][0].write_bytes(b"changed")
                self.assertEqual(request(path)[0], 409)
            finally:
                server.shutdown()
                thread.join()
