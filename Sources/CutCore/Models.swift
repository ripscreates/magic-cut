import Foundation

public struct CutError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Track: Identifiable, Codable, Sendable {
    public var id: UUID
    public var start: Double
    public var title: String
    public init(start: Double, title: String, id: UUID = UUID()) {
        self.id = id
        self.start = start
        self.title = title
    }
}

public struct AudioInfo: Sendable {
    public var duration: Double
    public var hasArtwork: Bool
    public var album: String?
    public var artist: String?
    public init(duration: Double, hasArtwork: Bool = false, album: String? = nil, artist: String? = nil) {
        self.duration = duration
        self.hasArtwork = hasArtwork
        self.album = album
        self.artist = artist
    }
}

public struct Silence: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public init(start: Double, end: Double) { self.start = start; self.end = end }
}

public enum Timecode {
    public static func parse(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let seconds = Double(parts.last!), seconds.isFinite, seconds >= 0, seconds < 60 else { return nil }
        let whole = parts.dropLast().compactMap { Int($0) }
        guard whole.count == parts.count - 1, whole.allSatisfy({ $0 >= 0 }) else { return nil }
        if parts.count == 3 && whole[1] >= 60 { return nil }
        return parts.count == 2 ? Double(whole[0]) * 60 + seconds : Double(whole[0]) * 3600 + Double(whole[1]) * 60 + seconds
    }

    public static func display(_ seconds: Double, precise: Bool = false) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1_000_000_000 else { return "0:00" }
        let ms = Int((seconds * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms / 60_000) % 60
        let s = (ms / 1000) % 60
        let base = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
        return precise ? base + String(format: ".%03d", ms % 1000) : base
    }
}

public enum Tracklist {
    public static func parse(_ text: String) throws -> [Track] {
        let pattern = #"^\s*(\d+:\d{2}(?::\d{2})?(?:\.\d+)?)\s*(?:[-–—]\s*|\t+)(.+?)\s*$"#
        let regex = try NSRegularExpression(pattern: pattern)
        let candidate = try NSRegularExpression(pattern: #"^\s*\d+:"#)
        var tracks: [Track] = []
        for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
            let line = raw as NSString
            let range = NSRange(location: 0, length: line.length)
            if let match = regex.firstMatch(in: raw, range: range) {
                let time = line.substring(with: match.range(at: 1))
                let title = line.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let start = Timecode.parse(time), !title.isEmpty else {
                    throw CutError("Invalid timestamp or title on line \(index + 1).")
                }
                if let previous = tracks.last, start <= previous.start {
                    throw CutError("Track starts must increase. Check line \(index + 1).")
                }
                tracks.append(Track(start: start, title: title))
            } else if candidate.firstMatch(in: raw, range: range) != nil {
                throw CutError("Unrecognized track entry on line \(index + 1). Use 0:00 - Title.")
            }
        }
        guard !tracks.isEmpty else { throw CutError("No timestamped tracks found in the tracklist.") }
        return tracks
    }

    public static func read(_ url: URL) throws -> [Track] {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw CutError("The tracklist must be UTF-8 or UTF-16 text.")
        }
        return try parse(text.replacingOccurrences(of: "\u{feff}", with: ""))
    }

    public static func validate(_ tracks: [Track], duration: Double) throws {
        guard duration.isFinite, duration > 0, !tracks.isEmpty else { throw CutError("No valid audio or tracks to export.") }
        for (index, track) in tracks.enumerated() {
            guard track.start.isFinite, track.start >= 0, track.start < duration,
                  !track.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CutError("Track \(index + 1) has an invalid start or title.")
            }
            if index > 0 && track.start <= tracks[index - 1].start {
                throw CutError("Track starts must be in increasing order.")
            }
        }
    }
}

public enum SilenceParser {
    public static func intervals(in log: String, duration: Double) -> [Silence] {
        let regex = try! NSRegularExpression(pattern: #"silence_(start|end):\s*(-?\d+(?:\.\d+)?)"#)
        let ns = log as NSString
        var pending: Double?
        var result: [Silence] = []
        for match in regex.matches(in: log, range: NSRange(location: 0, length: ns.length)) {
            guard let value = Double(ns.substring(with: match.range(at: 2))) else { continue }
            if ns.substring(with: match.range(at: 1)) == "start" {
                pending = max(0, value)
            } else if let start = pending {
                let end = min(duration, value)
                if end > start { result.append(Silence(start: start, end: end)) }
                pending = nil
            }
        }
        if let start = pending, duration > start { result.append(Silence(start: start, end: duration)) }
        return result
    }

    public static func tracks(from gaps: [Silence], duration: Double) -> [Track] {
        let cuts = gaps.filter { $0.start > 0.05 && $0.end < duration - 0.05 }
            .map { ($0.start + $0.end) / 2 }
            .filter { $0 > 0.5 && $0 < duration - 0.5 }
            .sorted()
        var starts = [0.0]
        for cut in cuts where cut > starts.last! + 0.5 { starts.append(cut) }
        return starts.enumerated().map { Track(start: $0.element, title: String(format: "Track %02d", $0.offset + 1)) }
    }
}
