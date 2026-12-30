import Foundation

public struct ToolPaths: Sendable {
    public let ffmpeg: URL
    public let ffprobe: URL

    public static func discover() throws -> ToolPaths {
        let environment = ProcessInfo.processInfo.environment
        let env = environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        #if arch(x86_64)
        let dirs = ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin"] + env
        #else
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] + env
        #endif
        func find(_ name: String) -> URL? {
            if let override = environment["MAGIC_CUT_" + name.uppercased()] {
                return FileManager.default.isExecutableFile(atPath: override)
                    ? URL(fileURLWithPath: override) : nil
            }
            return dirs.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        guard let ffmpeg = find("ffmpeg"), let ffprobe = find("ffprobe") else {
            throw CutError("FFmpeg and ffprobe were not found. Install FFmpeg with Homebrew or add both tools to PATH.")
        }
        return ToolPaths(ffmpeg: ffmpeg, ffprobe: ffprobe)
    }
}

// Each job owns one runner. Cancellation also stops the currently running child.
public final class ProcessRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Process?
    private var cancelled = false
    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        if let current, current.isRunning { current.terminate() }
        lock.unlock()
    }

    public func check() throws {
        lock.lock()
        let stopped = cancelled
        lock.unlock()
        if stopped { throw CancellationError() }
    }

    public func run(_ executable: URL, _ arguments: [String]) throws -> (out: String, err: String) {
        try check()
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("MagicCut-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let outURL = dir.appendingPathComponent("stdout")
        let errURL = dir.appendingPathComponent("stderr")
        fm.createFile(atPath: outURL.path, contents: nil)
        fm.createFile(atPath: errURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: outURL)
        let errHandle = try FileHandle(forWritingTo: errURL)
        defer { try? outHandle.close(); try? errHandle.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outHandle
        process.standardError = errHandle
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        do {
            try process.run()
            current = process
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        process.waitUntilExit()
        lock.lock()
        current = nil
        lock.unlock()
        try check()
        let out = String(decoding: try Data(contentsOf: outURL), as: UTF8.self)
        let err = String(decoding: try Data(contentsOf: errURL), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw CutError(String(err.suffix(3000)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "\(executable.lastPathComponent) failed (exit \(process.terminationStatus))."
                : String(err.suffix(3000)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (out, err)
    }
}

public struct CutEngine: Sendable {
    public let tools: ToolPaths
    public let runner: ProcessRunner
    public init(tools: ToolPaths, runner: ProcessRunner) {
        self.tools = tools
        self.runner = runner
    }

    public func inspect(_ source: URL) throws -> AudioInfo {
        let result = try runner.run(tools.ffprobe, ["-v", "error", "-show_format", "-show_streams", "-of", "json", source.path])
        guard let json = try JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let audio = streams.first(where: { $0["codec_type"] as? String == "audio" }) else {
            throw CutError("No audio stream in \(source.lastPathComponent).")
        }
        let format = json["format"] as? [String: Any] ?? [:]
        let duration = (format["duration"] as? String).flatMap(Double.init)
            ?? (audio["duration"] as? String).flatMap(Double.init) ?? 0
        guard duration.isFinite, duration > 0 else { throw CutError("Could not determine the audio duration.") }
        let hasArtwork = streams.contains {
            ($0["disposition"] as? [String: Any])?["attached_pic"] as? Int == 1
        }
        let tags = (format["tags"] as? [String: Any] ?? [:]).reduce(into: [String: String]()) {
            if let value = $1.value as? String { $0[$1.key.lowercased()] = value }
        }
        return AudioInfo(duration: duration, hasArtwork: hasArtwork, album: tags["album"], artist: tags["artist"])
    }

    public func analyze(_ source: URL, tracklist: URL?, noiseDB: Double, minimumGap: Double,
                        allowSingleTrack: Bool = false) throws -> (AudioInfo, [Track]) {
        let info = try inspect(source)
        var tracks: [Track]
        if let tracklist {
            tracks = try Tracklist.read(tracklist)
        } else {
            guard noiseDB.isFinite, (-90 ... -10).contains(noiseDB),
                  minimumGap.isFinite, (0.1 ... 30).contains(minimumGap) else {
                throw CutError("Use a silence threshold between -90 and -10 dB and a gap between 0.1 and 30 seconds.")
            }
            let filter = "silencedetect=noise=\(noiseDB)dB:d=\(minimumGap)"
            let log = try runner.run(tools.ffmpeg, [
                "-nostdin", "-hide_banner", "-nostats", "-i", source.path,
                "-map", "0:a:0", "-af", filter, "-f", "null", "-"
            ]).err
            let gaps = SilenceParser.intervals(in: log, duration: info.duration)
            tracks = SilenceParser.tracks(from: gaps, duration: info.duration)
            guard tracks.count > 1 || allowSingleTrack else {
                throw CutError("No internal silence gaps were found. Add a tracklist or adjust the silence settings.")
            }
            let stem = source.deletingPathExtension().lastPathComponent
            tracks = tracks.enumerated().map {
                Track(start: $0.element.start, title: "\(stem) - \(String(format: "%02d", $0.offset + 1))")
            }
        }
        try Tracklist.validate(tracks, duration: info.duration)
        return (info, tracks)
    }

    public static func outputFolder(source: URL, root: URL) -> URL {
        root.appendingPathComponent(source.deletingPathExtension().lastPathComponent + " Tracks", isDirectory: true)
    }

    private func uniqueURL(in directory: URL, filename: String) -> URL {
        let fm = FileManager.default
        var url = directory.appendingPathComponent(filename)
        let stem = url.deletingPathExtension().lastPathComponent
        var suffix = 2
        while fm.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(stem) (\(suffix)).mp3")
            suffix += 1
        }
        return url
    }

    public func export(source: URL, info: AudioInfo, tracks: [Track], root: URL, artwork: URL?,
                       useTitles: Bool, progress: (Int, Int) -> Void) throws -> [URL] {
        try Tracklist.validate(tracks, duration: info.duration)
        let fm = FileManager.default
        let folder = Self.outputFolder(source: source, root: root)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = source.deletingPathExtension().lastPathComponent
        var outputs: [URL] = []
        for (index, track) in tracks.enumerated() {
            try runner.check()
            let end = index + 1 < tracks.count ? tracks[index + 1].start : info.duration
            let number = String(format: "%02d", index + 1)
            let defaultName = "\(stem) - \(number)"
            let rawName = useTitles && track.title != defaultName ? "\(number) - \(track.title)" : defaultName
            let safeName = rawName.replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "\0", with: "_")
            let target = uniqueURL(in: folder, filename: safeName + ".mp3")
            let temp = folder.appendingPathComponent(".magiccut-" + UUID().uuidString + ".mp3")
            defer { try? fm.removeItem(at: temp) }
            var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-n",
                        "-ss", String(format: "%.6f", track.start), "-i", source.path]
            if let artwork { args += ["-i", artwork.path] }
            args += ["-t", String(format: "%.6f", end - track.start), "-map", "0:a:0"]
            if artwork != nil {
                args += ["-map", "1:v:0", "-c:v", "copy", "-disposition:v:0", "attached_pic"]
            } else if info.hasArtwork {
                args += ["-map", "0:v:0", "-c:v", "copy", "-disposition:v:0", "attached_pic"]
            }
            let title = track.title
            args += ["-c:a", "copy", "-map_metadata", "-1", "-id3v2_version", "3",
                     "-metadata", "title=\(title)", "-metadata", "track=\(index + 1)/\(tracks.count)"]
            if let album = info.album { args += ["-metadata", "album=\(album)"] }
            if let artist = info.artist { args += ["-metadata", "artist=\(artist)"] }
            args += [temp.path]
            progress(index, tracks.count)
            _ = try runner.run(tools.ffmpeg, args)
            try runner.check()
            let attributes = try fm.attributesOfItem(atPath: temp.path)
            guard (attributes[.size] as? NSNumber)?.int64Value ?? 0 > 0 else {
                throw CutError("FFmpeg produced an empty file for track \(index + 1).")
            }
            try fm.moveItem(at: temp, to: target)
            outputs.append(target)
            progress(index + 1, tracks.count)
        }
        return outputs
    }
}
