import Foundation
import CutCore

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CutError("Check failed: " + message) }
}

func checkCore() throws {
    let tracks = try Tracklist.parse("""
    Album
    https://example.com
    0:00 - Opening
    4:15 - Second
    1:01:22 - Final
    """)
    try require(tracks.map(\.start) == [0, 255, 3682], "track timestamps")
    try require(Timecode.parse("1:01:22.125") == 3682.125, "fractional time")
    try require(Timecode.parse("1:60:00") == nil && Timecode.parse("0:60") == nil, "invalid time")
    do {
        _ = try Tracklist.parse("0:10 - A\n0:05 - B")
        throw CutError("Unordered tracklist was accepted")
    } catch let error as CutError where error.message.contains("must increase") {}
    do {
        try Tracklist.validate(tracks, duration: 300)
        throw CutError("Out-of-range track was accepted")
    } catch let error as CutError where error.message.contains("invalid start") {}
    let log = "silence_start: 2\nsilence_end: 3 | silence_duration: 1\nsilence_start: 8"
    let gaps = SilenceParser.intervals(in: log, duration: 10)
    try require(gaps == [Silence(start: 2, end: 3), Silence(start: 8, end: 10)], "silence parsing")
    try require(SilenceParser.tracks(from: gaps, duration: 10).map(\.start) == [0, 2.5], "exclude trailing silence")
    try require(SilenceParser.tracks(from: [Silence(start: 0, end: 2)], duration: 10).count == 1, "exclude leading silence")
}

func checkFFmpeg() throws {
    let tools = try ToolPaths.discover()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MagicCutCheck-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("Test.mp3")
    let cover = dir.appendingPathComponent("Cover.png")
    let runner = ProcessRunner()
    _ = try runner.run(tools.ffmpeg, [
        "-nostdin", "-hide_banner", "-loglevel", "error",
        "-f", "lavfi", "-i", "sine=frequency=440:duration=1.5",
        "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=1",
        "-f", "lavfi", "-i", "sine=frequency=660:duration=1.5",
        "-filter_complex", "[0:a][1:a][2:a]concat=n=3:v=0:a=1[a]",
        "-map", "[a]", "-c:a", "libmp3lame", source.path
    ])
    _ = try runner.run(tools.ffmpeg, [
        "-nostdin", "-hide_banner", "-loglevel", "error",
        "-f", "lavfi", "-i", "color=c=purple:s=64x64",
        "-frames:v", "1", "-update", "1", "-threads", "1", cover.path
    ])
    let engine = CutEngine(tools: tools, runner: runner)
    let (info, tracks) = try engine.analyze(source, tracklist: nil, noiseDB: -45, minimumGap: 0.5)
    try require(tracks.count == 2, "detect two tracks")
    try require(abs(tracks[1].start - 2.0) < 0.15, "silence midpoint")
    let outputs = try engine.export(source: source, info: info, tracks: tracks, root: dir,
                                    artwork: cover, useTitles: false) { _, _ in }
    try require(outputs.map(\.lastPathComponent) == ["Test - 01.mp3", "Test - 02.mp3"], "default names")
    for output in outputs {
        let result = try engine.inspect(output)
        try require(result.duration > 0 && result.hasArtwork, "playable output with artwork")
    }
    let repeated = try engine.export(source: source, info: info, tracks: tracks, root: dir,
                                     artwork: nil, useTitles: false) { _, _ in }
    try require(outputs[0] != repeated[0], "existing output protected")
    try require(FileManager.default.fileExists(atPath: source.path), "source preserved")
    let list = dir.appendingPathComponent("Test.txt")
    try "0:00 - First\n0:02 - Second\n".write(to: list, atomically: true, encoding: .utf8)
    let (_, listed) = try engine.analyze(source, tracklist: list, noiseDB: -45, minimumGap: 0.5)
    try require(listed.map(\.title) == ["First", "Second"], "tracklist takes precedence")
}

do {
    try checkCore()
    try checkFFmpeg()
    print("Magic Cut checks passed.")
} catch {
    FileHandle.standardError.write(Data(("Magic Cut checks failed: " + error.localizedDescription + "\n").utf8))
    exit(1)
}
