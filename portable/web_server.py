"""Loopback-only browser UI for Magic Cut. Python 3.4+ standard library."""
from __future__ import print_function

import binascii
import hmac
import json
import mimetypes
import os
import shutil
import socketserver
import tempfile
import threading
import uuid
import webbrowser
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

import magiccut_core as core

WEB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "web")
MAX_AUDIO = 16 * 1024 * 1024 * 1024
EXTENSIONS = {"audio": (".mp3",), "tracklist": (".txt",), "artwork": (".jpg", ".jpeg", ".png")}


def identifier():
    return uuid.uuid4().hex


class State(object):
    def __init__(self, root, tools):
        self.root = root
        self.tools = tools
        self.token = binascii.hexlify(os.urandom(32)).decode("ascii")
        self.files = {}
        self.jobs = {}
        self.lock = threading.Lock()

    def start(self, work):
        key = identifier()
        job = {"state": "running", "message": "Starting", "progress": 0, "cancel": threading.Event()}
        def execute():
            try:
                result = work(job)
                with self.lock:
                    job["result"] = result
                    job["state"] = "done"
            except core.Cancelled as exc:
                with self.lock:
                    job["state"], job["message"] = "cancelled", str(exc)
            except Exception as exc:
                with self.lock:
                    job["state"], job["message"] = "error", str(exc)
        thread = threading.Thread(target=execute)
        thread.daemon = True
        job["thread"] = thread
        with self.lock:
            self.jobs[key] = job
        thread.start()
        return key

    def update(self, job, message, progress):
        with self.lock:
            job["message"], job["progress"] = message, progress

    def file(self, key, kind):
        with self.lock:
            item = self.files.get(key)
        if not item or item["kind"] != kind:
            raise core.CutError("Missing or invalid " + kind + " upload.")
        return item

    def analyze(self, payload):
        sources = payload.get("sources")
        if not isinstance(sources, list) or not 1 <= len(sources) <= 256:
            raise core.CutError("Choose between 1 and 256 albums.")
        try:
            threshold, gap = float(payload.get("threshold", -45)), float(payload.get("gap", 0.75))
        except (TypeError, ValueError):
            raise core.CutError("Invalid silence settings.")
        if not -90 <= threshold <= -10 or not 0.1 <= gap <= 30:
            raise core.CutError("Invalid silence settings.")
        records, seen = [], set()
        for src in sources:
            if not isinstance(src, dict):
                raise core.CutError("Invalid source.")
            audio = self.file(src.get("audio"), "audio")
            if audio["name"].lower() in seen:
                raise core.CutError("Album filenames must be unique in a batch.")
            seen.add(audio["name"].lower())
            listing = self.file(src["tracklist"], "tracklist") if src.get("tracklist") else None
            art = self.file(src["artwork"], "artwork") if src.get("artwork") else None
            records.append((src["audio"], audio, listing, art))
        def work(job):
            albums = []
            for i, (key, audio, listing, art) in enumerate(records):
                self.update(job, "Analyzing " + audio["name"], float(i) / len(records))
                info, tracks = core.analyze(audio["path"], audio["name"], self.tools,
                                            listing["path"] if listing else None, threshold, gap,
                                            allow_single=True, cancel=job["cancel"])
                albums.append({"id": key, "name": audio["name"], "duration": info["duration"],
                               "tracks": tracks, "has_tracklist": bool(listing)})
            return {"albums": albums, "records": records}
        return self.start(work)

    def export(self, payload):
        with self.lock:
            analysis = self.jobs.get(payload.get("analysis"))
            if not analysis or analysis["state"] != "done" or "records" not in analysis.get("result", {}):
                raise core.CutError("Analyze the albums first.")
            result = analysis["result"]
        edited = payload.get("tracks")
        if not isinstance(edited, dict):
            raise core.CutError("Missing reviewed tracks.")
        records = result["records"]
        albums = result["albums"]
        for album in albums:
            core.validate(edited.get(album["id"]), album["duration"])
        titles = bool(payload.get("titles", False))
        def work(job):
            folder = tempfile.mkdtemp(prefix="export-", dir=self.root)
            count = 0
            try:
                for i, (key, audio, listing, art) in enumerate(records):
                    info = core.inspect(audio["path"], self.tools, job["cancel"])
                    def progress(done, total):
                        self.update(job, "Exporting " + audio["name"] + " · {0}/{1}".format(done, total),
                                    (i + float(done) / total) / len(records))
                    outputs = core.export(audio["path"], audio["name"], info, edited[key], folder,
                                          self.tools, art["path"] if art else None, titles, progress, job["cancel"])
                    count += len(outputs)
                archive = os.path.join(folder, "magic-cut-tracks.zip")
                with zipfile.ZipFile(archive, "w", zipfile.ZIP_STORED, allowZip64=True) as zf:
                    for directory, dirs, files in os.walk(folder):
                        for filename in files:
                            path = os.path.join(directory, filename)
                            if path != archive:
                                zf.write(path, os.path.relpath(path, folder))
                return {"count": count, "archive": archive}
            except BaseException:
                shutil.rmtree(folder, ignore_errors=True)
                raise
        return self.start(work)

    def public_job(self, key):
        with self.lock:
            job = self.jobs.get(key)
            if not job:
                raise core.CutError("Unknown job.")
            result = dict((k, job[k]) for k in ("state", "message", "progress"))
            if job["state"] == "done":
                data = job["result"]
                result["result"] = {"albums": data["albums"]} if "albums" in data else {"count": data["count"]}
            return result

    def stop(self):
        with self.lock:
            jobs = list(self.jobs.values())
        for job in jobs:
            job["cancel"].set()
        for job in jobs:
            job["thread"].join(5)


class Server(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = False


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    @property
    def state(self):
        return self.server.state

    def valid_host(self):
        port = self.server.server_address[1]
        return self.headers.get("Host", "") in ("127.0.0.1:{0}".format(port), "localhost:{0}".format(port))

    def headers_for(self, status, content_type, length):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'self'; media-src 'self' blob:; object-src 'none'; frame-ancestors 'none'")
        self.end_headers()

    def send_bytes(self, status, kind, data):
        self.headers_for(status, kind, len(data))
        self.wfile.write(data)

    def send_json(self, status, data):
        self.send_bytes(status, "application/json; charset=utf-8", json.dumps(data).encode("utf-8"))

    def token_ok(self, value):
        return isinstance(value, str) and hmac.compare_digest(value, self.state.token)

    def do_GET(self):
        if not self.valid_host():
            self.send_json(403, {"error": "Invalid host."})
            return
        url = urlparse(self.path)
        query = parse_qs(url.query)
        if url.path in ("/", "/app.js", "/style.css"):
            name = {"/": "index.html", "/app.js": "app.js", "/style.css": "style.css"}[url.path]
            with open(os.path.join(WEB, name), "rb") as handle:
                data = handle.read()
            if name == "index.html":
                data = data.replace(b"__TOKEN__", self.state.token.encode("ascii"))
            self.send_bytes(200, mimetypes.guess_type(name)[0] or "application/octet-stream", data)
            return
        if not self.token_ok(query.get("token", [""])[0]):
            self.send_json(403, {"error": "Invalid session."})
            return
        key = query.get("id", [""])[0]
        try:
            if url.path == "/status":
                self.send_json(200, self.state.public_job(key))
            elif url.path == "/audio":
                self.stream_file(self.state.file(key, "audio")["path"], "audio/mpeg", True)
            elif url.path == "/download":
                with self.state.lock:
                    job = self.state.jobs.get(key)
                    archive = job.get("result", {}).get("archive") if job and job["state"] == "done" else None
                if not archive:
                    raise core.CutError("Export is not ready.")
                self.stream_file(archive, "application/zip", False)
            else:
                self.send_json(404, {"error": "Not found."})
        except core.CutError as exc:
            self.send_json(400, {"error": str(exc)})

    def stream_file(self, path, kind, ranges):
        size = os.path.getsize(path)
        start, end = 0, size - 1
        range_header = self.headers.get("Range") if ranges else None
        if range_header:
            import re
            match = re.match(r"^bytes=(\d+)-(\d*)$", range_header)
            if not match:
                self.send_json(416, {"error": "Unsupported range."})
                return
            start = int(match.group(1))
            end = min(int(match.group(2)), end) if match.group(2) else end
            if start > end or start >= size:
                self.send_json(416, {"error": "Invalid range."})
                return
        self.send_response(206 if range_header else 200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Cache-Control", "no-store")
        if ranges:
            self.send_header("Accept-Ranges", "bytes")
        else:
            self.send_header("Content-Disposition", 'attachment; filename="magic-cut-tracks.zip"')
        if range_header:
            self.send_header("Content-Range", "bytes {0}-{1}/{2}".format(start, end, size))
        self.end_headers()
        with open(path, "rb") as handle:
            handle.seek(start)
            remaining = end - start + 1
            while remaining:
                block = handle.read(min(1024 * 1024, remaining))
                if not block:
                    break
                self.wfile.write(block)
                remaining -= len(block)

    def do_POST(self):
        port = self.server.server_address[1]
        origins = ("http://127.0.0.1:{0}".format(port), "http://localhost:{0}".format(port))
        origin = self.headers.get("Origin")
        if not self.valid_host() or (origin and origin not in origins) or not self.token_ok(self.headers.get("X-Magic-Cut-Token", "")):
            self.send_json(403, {"error": "Invalid session."})
            return
        url = urlparse(self.path)
        try:
            length = int(self.headers.get("Content-Length", "-1"))
            if url.path == "/upload":
                query = parse_qs(url.query)
                kind = query.get("kind", [""])[0]
                name = query.get("name", [""])[0].replace("\\", "/").split("/")[-1]
                ext = os.path.splitext(name)[1].lower()
                limit = MAX_AUDIO if kind == "audio" else (8 * 1024 * 1024 if kind == "tracklist" else 32 * 1024 * 1024)
                if kind not in EXTENSIONS or ext not in EXTENSIONS[kind] or not 0 < length <= limit or len(name) > 255:
                    raise core.CutError("Invalid file type or size.")
                key = identifier()
                path = os.path.join(self.state.root, key + ext)
                try:
                    with open(path, "wb") as handle:
                        remaining = length
                        while remaining:
                            block = self.rfile.read(min(1024 * 1024, remaining))
                            if not block:
                                raise core.CutError("Incomplete upload.")
                            handle.write(block)
                            remaining -= len(block)
                    with self.state.lock:
                        self.state.files[key] = {"kind": kind, "name": name, "path": path}
                except BaseException:
                    if os.path.exists(path):
                        os.remove(path)
                    raise
                self.send_json(200, {"id": key})
                return
            if not 0 < length <= 4 * 1024 * 1024:
                raise core.CutError("Invalid request size.")
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            if not isinstance(payload, dict):
                raise core.CutError("Invalid request.")
            if url.path == "/analyze":
                key = self.state.analyze(payload)
            elif url.path == "/export":
                key = self.state.export(payload)
            elif url.path == "/cancel":
                with self.state.lock:
                    job = self.state.jobs.get(payload.get("id"))
                    if job:
                        job["cancel"].set()
                self.send_json(200, {"ok": True})
                return
            else:
                self.send_json(404, {"error": "Not found."})
                return
            self.send_json(200, {"id": key})
        except (core.CutError, ValueError, TypeError, OSError) as exc:
            self.send_json(400, {"error": str(exc)})


def serve(tools, port=0, open_browser=True):
    root = tempfile.mkdtemp(prefix="magic-cut-")
    server = None
    try:
        server = Server(("127.0.0.1", port), Handler)
        server.state = State(root, tools)
        url = "http://127.0.0.1:{0}/".format(server.server_address[1])
        print("Magic Cut is running at " + url)
        print("Keep this window open. Press Ctrl+C to stop and remove temporary files.")
        if open_browser:
            webbrowser.open(url)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
    finally:
        if server:
            server.state.stop()
            server.server_close()
        shutil.rmtree(root, ignore_errors=True)
