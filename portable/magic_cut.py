#!/usr/bin/env python3
"""Command line and local browser entry point. Compatible syntax with Python 3.4."""
from __future__ import print_function

import argparse
import os
import sys

import magiccut_core as core


def main(argv=None):
    parser = argparse.ArgumentParser(description="Split MP3 albums with local FFmpeg.")
    sub = parser.add_subparsers(dest="command")
    serve = sub.add_parser("serve", help="Open the local browser interface")
    serve.add_argument("--port", type=int, default=0, help="Local port, or 0 for an available port")
    serve.add_argument("--no-browser", action="store_true")
    split = sub.add_parser("split", help="Split one MP3 or all MP3s in a folder")
    split.add_argument("input")
    split.add_argument("--output", help="Output root directory")
    split.add_argument("--tracklist", help="TXT for a single input; otherwise matching sidecars are used")
    split.add_argument("--artwork", help="JPEG or PNG to embed in all outputs")
    split.add_argument("--silence", action="store_true", help="Allow silence detection without a tracklist")
    split.add_argument("--allow-single", action="store_true", help="Allow one output when no internal gap is found")
    split.add_argument("--threshold", type=float, default=-45)
    split.add_argument("--gap", type=float, default=0.75)
    split.add_argument("--titles", action="store_true", help="Use numbered track titles in filenames")
    for command in (serve, split):
        command.add_argument("--ffmpeg")
        command.add_argument("--ffprobe")
    args = parser.parse_args(argv if argv is not None else (sys.argv[1:] or ["serve"]))
    if not args.command:
        parser.print_help()
        return 2
    try:
        tools = core.find_tools(args.ffmpeg, args.ffprobe)
        if args.command == "serve":
            if not 0 <= args.port <= 65535:
                raise core.CutError("Invalid port.")
            import web_server
            web_server.serve(tools, args.port, not args.no_browser)
            return 0
        source = os.path.abspath(args.input)
        folder = os.path.isdir(source)
        if folder:
            if args.tracklist:
                raise core.CutError("--tracklist is for a single MP3. Put matching TXT files beside albums in a folder.")
            files = sorted(os.path.join(source, f) for f in os.listdir(source)
                           if f.lower().endswith(".mp3") and os.path.isfile(os.path.join(source, f)))
        else:
            files = [source] if os.path.isfile(source) and source.lower().endswith(".mp3") else []
        if not files:
            raise core.CutError("No MP3 files found.")
        if args.artwork and (not os.path.isfile(args.artwork) or
                             os.path.splitext(args.artwork)[1].lower() not in (".jpg", ".jpeg", ".png")):
            raise core.CutError("Artwork must be a JPEG or PNG file.")
        if args.tracklist and not os.path.isfile(args.tracklist):
            raise core.CutError("Tracklist not found.")
        root = os.path.abspath(args.output or (os.path.join(source, "Split Tracks") if folder else os.path.dirname(source)))
        failed = False
        for path in files:
            sidecar = os.path.splitext(path)[0] + ".txt"
            listing = args.tracklist or (sidecar if os.path.isfile(sidecar) else None)
            try:
                if not listing and not args.silence:
                    raise core.CutError("No tracklist. Supply --silence to use gap detection.")
                print("Analyzing " + os.path.basename(path))
                info, tracks = core.analyze(path, os.path.basename(path), tools, listing,
                                            args.threshold, args.gap, args.allow_single)
                outputs = core.export(path, os.path.basename(path), info, tracks, root, tools,
                                      args.artwork, args.titles,
                                      lambda done, total: print("  {0}/{1}".format(done, total)))
                print("Exported {0} tracks to {1}".format(len(outputs), os.path.dirname(outputs[0])))
            except (core.CutError, OSError) as exc:
                failed = True
                print("{0}: {1}".format(os.path.basename(path), exc), file=sys.stderr)
        return 1 if failed else 0
    except (core.CutError, OSError) as exc:
        print("Magic Cut: " + str(exc), file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Cancelled. Completed tracks remain in the output folder.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
