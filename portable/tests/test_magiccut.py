from __future__ import print_function

import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import magiccut_core as core
import web_server


def png():
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(b"\x00" + b"\x80\x20\x90" * 2 + b"\x00" + b"\x80\x20\x90" * 2)) +
            chunk(b"IEND", b""))


class CoreTests(unittest.TestCase):
    def test_tracklist(self):
        tracks = core.parse_tracklist("Album\nhttps://example.com\n0:00 - Opening\n1:02:03.125 – Finale")
        self.assertEqual([t["start"] for t in tracks], [0, 3723.125])
        for text in ("0:10 - One\n0:05 - Two", "0:60 - Bad", "0:00 Missing delimiter", "No tracks"):
            with self.assertRaises(core.CutError):
                core.parse_tracklist(text)
        with self.assertRaises(core.CutError):
            core.validate(tracks, 300)

    def test_silence(self):
        log = "silence_start: 0\nsilence_end: 1\nsilence_start: 4\nsilence_end: 5\nsilence_start: 9"
        tracks = core.silence_tracks(log, 10, "Album")
        self.assertEqual([t["start"] for t in tracks], [0, 4.5])
        self.assertEqual(tracks[1]["title"], "Album - 02")

    def test_names(self):
        self.assertEqual(core.safe_name("CON"), "_CON")
        self.assertEqual(core.safe_name("a/b:c?"), "a_b_c_")
        folder = tempfile.mkdtemp()
        try:
            first = core.reserve_file(folder, "Track.mp3")
            second = core.reserve_file(folder, "Track.mp3")
            self.assertNotEqual(first, second)
        finally:
            shutil.rmtree(folder)

    def test_utf16(self):
        folder = tempfile.mkdtemp()
        try:
            path = os.path.join(folder, "list.txt")
            with open(path, "wb") as handle:
                handle.write("0:00 - Première".encode("utf-16"))
            self.assertEqual(core.read_tracklist(path)[0]["title"], "Première")
        finally:
            shutil.rmtree(folder)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg and ffprobe required")
class RoundTripTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.tools = core.find_tools()
        self.audio = os.path.join(self.root, "Album.mp3")
        self.art = os.path.join(self.root, "cover.png")
        with open(self.art, "wb") as handle:
            handle.write(png())
        core.run([self.tools[0], "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=1.2",
                  "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=1",
                  "-f", "lavfi", "-i", "sine=frequency=660:duration=1.2",
                  "-filter_complex", "[0:a][1:a][2:a]concat=n=3:v=0:a=1[a]", "-map", "[a]",
                  "-c:a", "libmp3lame", self.audio])

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def test_export_and_collision(self):
        info, tracks = core.analyze(self.audio, "Album.mp3", self.tools, gap=0.5)
        self.assertEqual(len(tracks), 2)
        self.assertAlmostEqual(tracks[1]["start"], 1.7, delta=0.2)
        outputs = core.export(self.audio, "Album.mp3", info, tracks, self.root, self.tools, self.art)
        self.assertTrue(core.inspect(outputs[0], self.tools)["artwork"])
        repeated = core.export(self.audio, "Album.mp3", info, tracks, self.root, self.tools)
        self.assertNotEqual(outputs[0], repeated[0])
        self.assertTrue(os.path.isfile(self.audio))

    def test_cli_batch(self):
        source = os.path.join(self.root, "albums")
        output = os.path.join(self.root, "output")
        os.mkdir(source)
        for name in ("One", "Two"):
            shutil.copyfile(self.audio, os.path.join(source, name + ".mp3"))
            with open(os.path.join(source, name + ".txt"), "wb") as handle:
                handle.write(b"0:00 - First\n0:02 - Second\n")
        cli = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "magic_cut.py")
        subprocess.check_call([sys.executable, cli, "split", source, "--output", output, "--titles"])
        for name in ("One", "Two"):
            self.assertTrue(os.path.isfile(os.path.join(output, name + " Tracks", "02 - Second.mp3")))

    def test_web_roundtrip(self):
        try:
            server = web_server.Server(("127.0.0.1", 0), web_server.Handler)
        except PermissionError:
            self.skipTest("This environment blocks loopback listeners")
        server.state = web_server.State(self.root, self.tools)
        thread = threading.Thread(target=server.serve_forever)
        thread.daemon = True
        thread.start()
        base = "http://127.0.0.1:{0}".format(server.server_address[1])
        token = server.state.token

        def get(path):
            return urllib.request.urlopen(base + path, timeout=30).read()

        def post(path, data, raw=False):
            payload = data if raw else json.dumps(data).encode("utf-8")
            req = urllib.request.Request(base + path, data=payload, headers={"X-Magic-Cut-Token": token})
            return json.loads(urllib.request.urlopen(req, timeout=30).read().decode("utf-8"))

        def upload(path, name, kind):
            with open(path, "rb") as handle:
                return post("/upload?" + urllib.parse.urlencode({"name": name, "kind": kind}),
                            handle.read(), True)["id"]

        def wait(key):
            for unused in range(300):
                result = json.loads(get("/status?" + urllib.parse.urlencode({"id": key, "token": token})).decode("utf-8"))
                if result["state"] == "done":
                    return result["result"]
                if result["state"] != "running":
                    self.fail(result["message"])
                time.sleep(0.1)
            self.fail("Job timed out")

        try:
            with self.assertRaises(urllib.error.HTTPError):
                urllib.request.urlopen(urllib.request.Request(base + "/analyze", data=b"{}"), timeout=10)
            audio = upload(self.audio, "Album.mp3", "audio")
            art = upload(self.art, "cover.png", "artwork")
            listing = os.path.join(self.root, "list.txt")
            with open(listing, "wb") as handle:
                handle.write(b"0:00 - First\n0:02 - Second\n")
            list_id = upload(listing, "Album.txt", "tracklist")
            analysis = post("/analyze", {"sources": [{"audio": audio, "tracklist": list_id, "artwork": art}]})["id"]
            album = wait(analysis)["albums"][0]
            self.assertEqual(album["tracks"][1]["title"], "Second")
            job = post("/export", {"analysis": analysis, "tracks": {audio: album["tracks"]}, "titles": True})["id"]
            self.assertEqual(wait(job)["count"], 2)
            data = get("/download?" + urllib.parse.urlencode({"id": job, "token": token}))
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                self.assertIn("Album Tracks/01 - First.mp3", archive.namelist())
            req = urllib.request.Request(base + "/audio?" + urllib.parse.urlencode({"id": audio, "token": token}),
                                         headers={"Range": "bytes=0-9"})
            response = urllib.request.urlopen(req, timeout=10)
            self.assertEqual(response.status, 206)
            self.assertEqual(len(response.read()), 10)
        finally:
            server.shutdown()
            server.state.stop()
            server.server_close()
            thread.join()

    def test_web_jobs_without_socket(self):
        state = web_server.State(self.root, self.tools)
        state.files["audio"] = {"kind": "audio", "name": "Album.mp3", "path": self.audio}
        state.files["art"] = {"kind": "artwork", "name": "cover.png", "path": self.art}

        def wait(key):
            state.jobs[key]["thread"].join(30)
            result = state.public_job(key)
            self.assertEqual(result["state"], "done", result["message"])
            return result["result"]

        try:
            analysis = state.analyze({"sources": [{"audio": "audio", "artwork": "art"}], "gap": 0.5})
            album = wait(analysis)["albums"][0]
            self.assertEqual(len(album["tracks"]), 2)
            job = state.export({"analysis": analysis, "tracks": {"audio": album["tracks"]}, "titles": False})
            self.assertEqual(wait(job)["count"], 2)
            with zipfile.ZipFile(state.jobs[job]["result"]["archive"]) as archive:
                self.assertIn("Album Tracks/Album - 01.mp3", archive.namelist())
        finally:
            state.stop()


if __name__ == "__main__":
    unittest.main()
