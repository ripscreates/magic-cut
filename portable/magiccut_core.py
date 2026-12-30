"""Portable Magic Cut engine. Keep syntax compatible with CPython 3.4."""
from __future__ import print_function

import json
import math
import os
import re
import shutil
import subprocess
import tempfile
import time
import uuid


class CutError(Exception):
    pass


class Cancelled(CutError):
    pass


def find_tools(ffmpeg=None, ffprobe=None):
    result = []
    for name, override in (("ffmpeg", ffmpeg), ("ffprobe", ffprobe)):
        value = override or os.environ.get("MAGIC_CUT_" + name.upper()) or shutil.which(name)
        if not value or not os.path.isfile(value):
            raise CutError("{0} was not found. Install it or set MAGIC_CUT_{1}.".format(name, name.upper()))
        result.append(os.path.abspath(value))
    return tuple(result)


def run(args, cancel=None):
    if cancel is not None and cancel.is_set():
        raise Cancelled("Cancelled.")
    proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        while True:
            try:
                out, err = proc.communicate(timeout=0.25)
                break
            except subprocess.TimeoutExpired:
                if cancel is not None and cancel.is_set():
                    proc.terminate()
                    try:
                        proc.communicate(timeout=2)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.communicate()
                    raise Cancelled("Cancelled.")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
    out = out.decode("utf-8", "replace")
    err = err.decode("utf-8", "replace")
    if proc.returncode:
        raise CutError(err[-3000:].strip() or "Command failed with exit code {0}.".format(proc.returncode))
    return out, err


def parse_time(value):
    parts = value.strip().split(":")
    if len(parts) not in (2, 3):
        raise CutError("Use M:SS or H:MM:SS timestamps.")
    try:
        whole = [int(x) for x in parts[:-1]]
        seconds = float(parts[-1])
    except (ValueError, TypeError):
        raise CutError("Invalid timestamp: " + value)
    if any(x < 0 for x in whole) or not math.isfinite(seconds) or not 0 <= seconds < 60:
        raise CutError("Invalid timestamp: " + value)
    if len(parts) == 3 and whole[1] >= 60:
        raise CutError("Invalid timestamp: " + value)
    return (whole[0] * 60 + seconds) if len(parts) == 2 else (whole[0] * 3600 + whole[1] * 60 + seconds)


ENTRY = re.compile(r"^\s*(\d+:\d{2}(?::\d{2})?(?:\.\d+)?)\s*(?:[-–—]\s*|\t+)(.+?)\s*$")
CANDIDATE = re.compile(r"^\s*\d+:")


def parse_tracklist(text):
    tracks = []
    for index, line in enumerate(text.lstrip("\ufeff").splitlines()):
        match = ENTRY.match(line)
        if match:
            start, title = parse_time(match.group(1)), match.group(2).strip()
            if tracks and start <= tracks[-1]["start"]:
                raise CutError("Track starts must increase. Check line {0}.".format(index + 1))
            tracks.append({"start": start, "title": title})
        elif CANDIDATE.match(line):
            raise CutError("Unrecognized track entry on line {0}. Use 0:00 - Title.".format(index + 1))
    if not tracks:
        raise CutError("No timestamped tracks found in the tracklist.")
    return tracks


def read_tracklist(path):
    with open(path, "rb") as handle:
        data = handle.read()
    try:
        if data.startswith((b"\xff\xfe", b"\xfe\xff")):
            return parse_tracklist(data.decode("utf-16"))
        return parse_tracklist(data.decode("utf-8-sig"))
    except UnicodeError:
        raise CutError("The tracklist must be UTF-8 or UTF-16 with a byte order mark.")


def validate(tracks, duration):
    if not math.isfinite(duration) or duration <= 0 or not isinstance(tracks, list) or not tracks:
        raise CutError("No valid audio or tracks to export.")
    previous = -1
    for i, track in enumerate(tracks):
        try:
            start, title = float(track["start"]), track["title"]
        except (KeyError, TypeError, ValueError):
            raise CutError("Invalid track {0}.".format(i + 1))
        if not math.isfinite(start) or start < 0 or start >= duration or start <= previous:
            raise CutError("Track starts must increase and fall within the audio.")
        if not isinstance(title, str) or not title.strip() or "\x00" in title:
            raise CutError("Track {0} needs a valid title.".format(i + 1))
        previous = start


def silence_tracks(log, duration, stem):
    pending = None
    gaps = []
    for match in re.finditer(r"silence_(start|end):\s*(-?\d+(?:\.\d+)?)", log):
        value = float(match.group(2))
        if match.group(1) == "start":
            pending = max(0, value)
        elif pending is not None:
            end = min(duration, value)
            if end > pending:
                gaps.append((pending, end))
            pending = None
    if pending is not None and duration > pending:
        gaps.append((pending, duration))
    starts = [0.0]
    for cut in sorted((a + b) / 2 for a, b in gaps if a > 0.05 and b < duration - 0.05):
        if cut > starts[-1] + 0.5 and cut < duration - 0.5:
            starts.append(cut)
    return [{"start": start, "title": "{0} - {1:02d}".format(stem, i + 1)}
            for i, start in enumerate(starts)]


def inspect(source, tools, cancel=None):
    out, unused = run([tools[1], "-v", "error", "-show_format", "-show_streams", "-of", "json", source], cancel)
    try:
        data = json.loads(out)
        streams = data.get("streams", [])
        audio = next(s for s in streams if s.get("codec_type") == "audio")
        fmt = data.get("format", {})
        duration = float(fmt.get("duration") or audio.get("duration") or 0)
        if not math.isfinite(duration) or duration <= 0:
            raise ValueError()
    except (ValueError, TypeError, StopIteration):
        raise CutError("Could not determine the audio duration.")
    tags = dict((k.lower(), v) for k, v in fmt.get("tags", {}).items())
    return {"duration": duration, "artwork": any(s.get("disposition", {}).get("attached_pic") == 1 for s in streams),
            "album": tags.get("album"), "artist": tags.get("artist")}


def analyze(source, name, tools, tracklist=None, threshold=-45, gap=0.75, allow_single=False, cancel=None):
    info = inspect(source, tools, cancel)
    if tracklist:
        tracks = read_tracklist(tracklist)
    else:
        if not -90 <= threshold <= -10 or not 0.1 <= gap <= 30:
            raise CutError("Use a threshold from -90 to -10 dB and a gap from 0.1 to 30 seconds.")
        unused, log = run([tools[0], "-nostdin", "-hide_banner", "-nostats", "-i", source,
                           "-map", "0:a:0", "-af", "silencedetect=noise={0}dB:d={1}".format(threshold, gap),
                           "-f", "null", "-"], cancel)
        tracks = silence_tracks(log, info["duration"], os.path.splitext(os.path.basename(name))[0])
        if len(tracks) == 1 and not allow_single:
            raise CutError("No internal silence gaps found. Add a tracklist, adjust settings, or allow a single track.")
    validate(tracks, info["duration"])
    return info, tracks


def safe_name(value):
    value = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", value).strip(" .")
    if not value:
        value = "Track"
    if re.match(r"^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)", value, re.I):
        value = "_" + value
    return value


def reserve_file(folder, name):
    stem = os.path.splitext(name)[0]
    count = 1
    while True:
        candidate = os.path.join(folder, name if count == 1 else "{0} ({1}).mp3".format(stem, count))
        try:
            fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            os.close(fd)
            return candidate
        except FileExistsError:
            count += 1


def export(source, name, info, tracks, root, tools, artwork=None, titles=False, progress=None, cancel=None):
    validate(tracks, info["duration"])
    stem = os.path.splitext(os.path.basename(name))[0]
    folder = os.path.join(root, safe_name(stem + " Tracks"))
    if not os.path.isdir(folder):
        os.makedirs(folder)
    outputs = []
    for i, track in enumerate(tracks):
        if cancel is not None and cancel.is_set():
            raise Cancelled("Cancelled.")
        number = "{0:02d}".format(i + 1)
        default = "{0} - {1}".format(stem, number)
        filename = "{0} - {1}".format(number, track["title"]) if titles and track["title"] != default else default
        target = reserve_file(folder, safe_name(filename) + ".mp3")
        temp = None
        try:
            fd, temp = tempfile.mkstemp(prefix=".magiccut-", suffix=".mp3", dir=folder)
            os.close(fd)
            end = tracks[i + 1]["start"] if i + 1 < len(tracks) else info["duration"]
            args = [tools[0], "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                    "-ss", "{0:.6f}".format(track["start"]), "-i", source]
            if artwork:
                args += ["-i", artwork]
            args += ["-t", "{0:.6f}".format(end - track["start"]), "-map", "0:a:0"]
            if artwork or info["artwork"]:
                args += ["-map", "1:v:0" if artwork else "0:v:0", "-c:v", "copy", "-disposition:v:0", "attached_pic"]
            args += ["-c:a", "copy", "-map_metadata", "-1", "-id3v2_version", "3",
                     "-metadata", "title=" + track["title"], "-metadata", "track={0}/{1}".format(i + 1, len(tracks))]
            for key in ("album", "artist"):
                if info.get(key):
                    args += ["-metadata", key + "=" + info[key]]
            args += [temp]
            run(args, cancel)
            if os.path.getsize(temp) == 0:
                raise CutError("FFmpeg produced an empty track.")
            os.replace(temp, target)
            temp = None
            outputs.append(target)
            if progress:
                progress(i + 1, len(tracks))
        except BaseException:
            if os.path.exists(target):
                os.remove(target)
            raise
        finally:
            if temp and os.path.exists(temp):
                os.remove(temp)
    return outputs
