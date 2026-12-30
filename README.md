# Magic Cut

A native macOS app for splitting long MP3 albums into individual tracks. Magic Cut uses FFmpeg locally to export tracks without another lossy encode.

...basically i got tired of manually rewinding the track to my favorite jams
   ...and also got too lazy to cut out the samples myself with quicktime, or fission, or audacity, etc.

why not make an app to help do it for me?

## Features

- Choose or drag in an MP3 album, or process a folder of albums.
- Import timestamped TXT tracklists and embed JPEG or PNG cover artwork.
- Detect silent gaps when a tracklist is unavailable.
- Review and edit cut times and titles, preview a boundary, or add a cut manually.
- Name files after the source with a track number, or use numbered track titles.
- Keep existing outputs safe by adding a suffix when a filename already exists.

## Requirements

- macOS 13 or later
- FFmpeg and ffprobe installed locally
- Swift 5.9 or newer and macOS command-line developer tools to build from source

With Homebrew, install FFmpeg with `brew install ffmpeg`. The app checks the usual Homebrew locations and the launch environment's PATH.

## Build

From the repository directory, run

    ./build-app.sh

The app bundle is created at `dist/Magic Cut.app`. The script creates an ad-hoc signature for local use. Full Xcode is optional when the installed command-line tools include the macOS SDK and SwiftUI.

## Use

1. Open **Magic Cut.app** and choose an MP3 or a folder.
2. Optionally choose a TXT tracklist and a cover image. A same-name TXT beside an MP3 is detected automatically.
3. Choose an output location or use the default. Adjust silence settings when needed.
4. Use **Review Cuts** to check or edit boundaries.
5. Press **Magic Cut**. When no tracklist is present, confirm the silence-based or reviewed cuts.
6. Select **Show in Finder** to open the output folder.

Folder mode scans the top level for MP3 files and uses matching TXT files when available. A selected cover is embedded in every exported track. Without a replacement, existing embedded artwork is retained.

## Tracklists and output

Use one timestamp and title per line

    0:00 - Opening
    4:15 - Second track
    1:02:03 - Final track

Each timestamp marks a track start. The next timestamp determines its end, and the last track ends at the audio duration. Headings and URLs are ignored. Invalid or unordered timestamps stop processing for that album. Audio before the first timestamp is excluded.

Default filenames look like `Album - 01.mp3`. The title option produces names such as `01 - Opening.mp3`. Track titles and numbers are also written to MP3 metadata.

## Screenshots

### Import and configure

Choose an album, add a tracklist and artwork, and set the export folder.

![Magic Cut import and metadata screen](docs/screenshots/01-import.png)

### Review cuts

Edit start times and titles, preview boundaries, and save the reviewed cuts.

![Review cuts dialog](docs/screenshots/02-review.png)

### Export and verify

<details>
<summary>See the reviewed, exporting, and finished states</summary>

![Reviewed cuts ready for export](docs/screenshots/03-reviewed.png)

![Export progress](docs/screenshots/04-export.png)

![Completed export](docs/screenshots/05-finished.png)

</details>

The exported tracks appear in Finder with numbered filenames and embedded artwork.

![Exported MP3 tracks in Finder](docs/screenshots/06-output.png)

Local paths have been hidden in the screenshots.

## Limitations

Silence detection can miss transitions in continuous mixes or detect quiet passages within a track. Review cuts when precision matters. MP3 stream-copy cuts are limited by audio frame boundaries and may differ slightly from the requested times.

Processing stays on the Mac. Source files are never overwritten. Cancelling leaves completed tracks in place. The app uses the installed FFmpeg and does not bundle FFmpeg binaries.

## Checks

Run

    swift run CutCoreChecks

The checks cover timestamp and silence parsing, a synthetic FFmpeg round trip, artwork embedding, filenames, and collision handling. FFmpeg and ffprobe are required. The generated test files are removed after the checks.

## Project layout

- `Sources/CutCore` contains parsing, FFmpeg execution, and export.
- `Sources/MagicCut` contains the SwiftUI interface.
- `Sources/CutCoreChecks` contains the command-line checks.

## Distribution

The local build is ad-hoc signed. Distribution outside your own Mac may require Developer ID signing and notarization. Review FFmpeg licensing before bundling any FFmpeg build.
