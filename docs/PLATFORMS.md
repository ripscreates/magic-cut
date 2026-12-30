# Platform setup

Magic Cut has two interfaces. The SwiftUI app is the native macOS edition. The portable edition shares one Python engine between a command-line interface and a local browser interface. All editions call the installed FFmpeg and ffprobe executables.

## macOS

The native app requires macOS 13 or later. On a Mac with Swift 5.9+ and the macOS SDK installed, run one of these commands from the repository root.

    ./build-app.sh native
    ./build-app.sh x86_64
    ./build-app.sh arm64
    ./build-app.sh universal

The app is written to `dist/Magic Cut.app`. The universal build combines both architectures with `lipo`. Install FFmpeg with `brew install ffmpeg` or make both executables available on PATH. An Intel app needs Intel FFmpeg, and an Apple Silicon app needs matching tools. The app also checks the standard Homebrew paths. To override discovery, set `MAGIC_CUT_FFMPEG` and `MAGIC_CUT_FFPROBE` to the full executable paths in the app's launch environment.

The build uses an ad-hoc signature. Test on each target architecture before distributing. For public distribution, arrange Developer ID signing and notarization as appropriate.

## Linux

Install Python 3, FFmpeg and ffprobe using your distribution's package manager. No Python packages or compilation are required.

    python3 portable/magic_cut.py serve

Alternatively, run `./portable/start-web.sh`. The terminal prints a loopback URL and attempts to open the default browser. Use `serve --no-browser` if no desktop browser is available.

For a headless machine, use the CLI.

    python3 portable/magic_cut.py split "/path/to/Album.mp3" --tracklist "/path/to/Album.txt"
    python3 portable/magic_cut.py split "/path/to/albums" --output "/path/to/output" --silence --titles
    python3 portable/magic_cut.py split "/path/to/albums" --artwork "/path/to/cover.png" --silence --threshold -45 --gap 0.75

Folder mode scans the top level for MP3s and matching same-name TXT files. Without `--silence`, albums without a TXT are skipped with an error. `--allow-single` explicitly permits one output when no internal silence is found. Existing outputs receive a numeric suffix.

## Windows

Install Python 3 and FFmpeg with ffprobe, then run from the repository root.

    python portable\magic_cut.py serve
    python portable\magic_cut.py split "C:\Music\Album.mp3" --tracklist "C:\Music\Album.txt"

You can also run `portable\start-web.bat`. Keep the console open while using the browser and until the ZIP download finishes. If the tools are outside PATH, set `MAGIC_CUT_FFMPEG` and `MAGIC_CUT_FFPROBE` to their full executable paths or pass `--ffmpeg` and `--ffprobe` after the subcommand.

## Windows XP experimental target

The portable code intentionally avoids syntax and standard-library features newer than Python 3.4. Python 3.4 was the last Python release series to support XP. Python 3.4.4 has an official Windows x86 installer, and the 3.4 series is end-of-life. See [Python 3.4.4](https://www.python.org/downloads/release/python-344/) and [Python Windows guidance](https://docs.python.org/3.7/using/windows.html).

XP also requires an FFmpeg and ffprobe build that actually runs on the target CPU and OS and supports MP3 stream copy, ID3 artwork, JSON probing and `silencedetect`. Current builds generally cannot be assumed to run on XP. Obtain a trusted, appropriately licensed legacy build or build and test one separately. Set the executable paths as described above. No legacy binaries are bundled.

The browser UI uses HTML5 file input, JavaScript and XMLHttpRequest. An XP-compatible browser with those features is required. Audio preview depends on browser MP3 support. The CLI works without a browser. XP, its browsers and Python 3.4 no longer receive security updates. Keep the machine isolated and avoid using it for general internet access. [Microsoft's lifecycle page](https://learn.microsoft.com/en-us/lifecycle/products/windows-xp) records the end of support.

XP compatibility is **not verified**. Before labeling a release XP-compatible, test on a clean XP SP3 VM with the intended 32-bit Python and FFmpeg builds.

1. Check `python --version`, `ffmpeg -version` and `ffprobe -version`.
2. Run `python -m unittest discover -s portable/tests -v`.
3. Split a synthetic MP3 using a TXT and again using silence detection.
4. Verify artwork, Unicode filenames, collision handling and a folder batch.
5. Open the local browser UI, review cuts, export and download the ZIP. Record the exact runtime and browser versions.

## Browser operation and privacy

The browser interface is served by a Python process bound to `127.0.0.1`. It is not a hosted website and cannot be opened by other computers. Albums are copied to a temporary directory for processing. The browser downloads a ZIP after export. Stopping the server removes temporary files, so download the ZIP first. Large batches require enough free disk space for uploads, outputs and the ZIP.

Choose multiple MP3s and matching same-base-name TXT files to process a batch. One optional artwork image applies to all albums in that batch. Analyze first, select each album to review its cuts, and export. When no TXT is supplied, review silence-derived cuts carefully. A single-track result is allowed in the browser for manual editing. The CLI requires `--allow-single` for that case.

The browser and CLI preserve source files. MP3 stream-copy cuts are constrained by frame boundaries. Silence detection can miss transitions or split quiet passages. Files before the first timestamp are excluded.

## Checks and builds

    python3 -m unittest discover -s portable/tests -v
    node --check portable/web/app.js

FFmpeg integration tests run when both tools are on PATH. The HTTP test needs permission to bind a loopback socket. The rest of the tests do not require network access. Node is only needed for the optional JavaScript syntax check.

The **Platform builds** GitHub Actions workflow is manually triggered. It runs portable tests on Linux, Windows and macOS and builds Intel, Apple Silicon and universal Mac archives. Download the resulting workflow artifacts. The workflow does not create a public release or test Windows XP. Private-repository Actions usage may incur charges.

FFmpeg is invoked as an external executable and is not bundled. Review the [FFmpeg licensing guidance](https://ffmpeg.org/legal.html) before redistributing any FFmpeg build.
