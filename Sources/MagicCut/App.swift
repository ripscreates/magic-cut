import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers
import CutCore

@main
struct MagicCutApp: App {
    var body: some Scene {
        WindowGroup("Magic Cut") {
            ContentView()
                .frame(minWidth: 690, minHeight: 610)
        }
        .defaultSize(width: 800, height: 720)
    }
}

struct ReviewRow: Identifiable {
    var id = UUID()
    var time: String
    var title: String
    init(_ track: Track) {
        time = Timecode.display(track.start, precise: true)
        title = track.title
    }
    init(time: String, title: String) { self.time = time; self.title = title }
}

@MainActor
final class CutModel: ObservableObject {
    @Published var source: URL?
    @Published var isFolder = false
    @Published var tracklist: URL?
    @Published var artwork: URL?
    @Published var destination: URL?
    @Published var noise = -45.0
    @Published var gap = 0.75
    @Published var useTitles = false
    @Published var busy = false
    @Published var progress: Double?
    @Published var status = "Select an MP3 album or a folder to begin."
    @Published var errorMessage: String?
    @Published var reviewed: [Track]?
    @Published var duration = 0.0
    @Published var lastOutput: URL?
    @Published var showReminder = false
    @Published var showReview = false
    private var runner: ProcessRunner?
    private var player: AVAudioPlayer?
    private var previewTask: Task<Void, Never>?

    var outputRoot: URL? {
        if let destination { return destination }
        guard let source else { return nil }
        return isFolder ? source.appendingPathComponent("Split Tracks", isDirectory: true) : source.deletingLastPathComponent()
    }

    func chooseSource(_ url: URL, folder: Bool) {
        source = url
        isFolder = folder
        tracklist = nil
        destination = nil
        reviewed = nil
        lastOutput = nil
        if !folder {
            let sidecar = url.deletingPathExtension().appendingPathExtension("txt")
            if FileManager.default.fileExists(atPath: sidecar.path) { tracklist = sidecar }
        }
        status = folder ? "Folder selected. Matching TXT files will be used when available." : "Album selected. Ready to cut."
    }

    func chooseTracklist(_ url: URL?) {
        tracklist = url
        reviewed = nil
        status = url == nil ? "Tracklist removed. Silence detection will be used." : "Tracklist selected."
    }

    func pick(_ types: [UTType], directory: Bool = false, completion: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowsMultipleSelection = false
        if !directory { panel.allowedContentTypes = types }
        if panel.runModal() == .OK, let url = panel.url { completion(url) }
    }

    func drop(_ urls: [URL]) -> Bool {
        guard !busy else { return false }
        let fm = FileManager.default
        // Process the album first so a dropped TXT or image can attach to it.
        if let first = urls.first(where: { $0.pathExtension.lowercased() == "mp3" }) {
            chooseSource(first, folder: false)
        } else if let folder = urls.first(where: {
            var flag: ObjCBool = false
            return fm.fileExists(atPath: $0.path, isDirectory: &flag) && flag.boolValue
        }) {
            chooseSource(folder, folder: true)
        }
        for url in urls {
            switch url.pathExtension.lowercased() {
            case "txt" where !isFolder: chooseTracklist(url)
            case "jpg", "jpeg", "png": artwork = url
            default: break
            }
        }
        return true
    }

    func jobs(source: URL, folder: Bool, list: URL?) throws -> [(URL, URL?)] {
        if !folder { return [(source, list)] }
        let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        let albums = files.filter {
            $0.pathExtension.lowercased() == "mp3" && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !albums.isEmpty else { throw CutError("No MP3 files found at the top level of this folder.") }
        return albums.map { album in
            let sidecar = album.deletingPathExtension().appendingPathExtension("txt")
            return (album, FileManager.default.fileExists(atPath: sidecar.path) ? sidecar : nil)
        }
    }

    func requestCut() {
        guard let source else { return }
        do {
            let queue = try jobs(source: source, folder: isFolder, list: tracklist)
            if queue.contains(where: { $0.1 == nil }) {
                showReminder = true
            } else {
                start(reviewOnly: false)
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func start(reviewOnly: Bool) {
        guard !busy, let source, let root = outputRoot else { return }
        if reviewOnly && isFolder { return }
        let tools: ToolPaths
        let queue: [(URL, URL?)]
        do {
            tools = try .discover()
            queue = try jobs(source: source, folder: isFolder, list: tracklist)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        stopPreview()
        let runner = ProcessRunner()
        self.runner = runner
        let image = artwork
        let noise = self.noise
        let gap = self.gap
        let useTitles = self.useTitles
        let saved = isFolder ? nil : reviewed
        let isFolder = self.isFolder
        busy = true
        progress = nil
        lastOutput = nil
        status = "Inspecting audio…"
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> WorkResult in
                let engine = CutEngine(tools: tools, runner: runner)
                var result = WorkResult()
                for (jobIndex, job) in queue.enumerated() {
                    do {
                        try runner.check()
                        await MainActor.run {
                            self.progress = nil
                            self.status = "Analyzing \(job.0.lastPathComponent) · \(jobIndex + 1)/\(queue.count)"
                        }
                        let (info, tracks): (AudioInfo, [Track])
                        if let saved {
                            info = try engine.inspect(job.0)
                            try Tracklist.validate(saved, duration: info.duration)
                            tracks = saved
                        } else {
                            (info, tracks) = try engine.analyze(job.0, tracklist: job.1, noiseDB: noise,
                                                                minimumGap: gap, allowSingleTrack: reviewOnly)
                        }
                        if reviewOnly {
                            result.review = tracks
                            result.duration = info.duration
                            return result
                        }
                        let outputs = try engine.export(source: job.0, info: info, tracks: tracks, root: root,
                                                        artwork: image, useTitles: useTitles) { done, total in
                            Task { @MainActor in
                                guard self.busy else { return }
                                self.progress = (Double(jobIndex) + Double(done) / Double(total)) / Double(queue.count)
                                self.status = "Cutting \(job.0.lastPathComponent) · \(done)/\(total) tracks"
                            }
                        }
                        result.count += outputs.count
                        result.lastFolder = CutEngine.outputFolder(source: job.0, root: root)
                    } catch is CancellationError {
                        result.cancelled = true
                        break
                    } catch {
                        result.errors.append("\(job.0.lastPathComponent): \(error.localizedDescription)")
                        if !isFolder { break }
                    }
                }
                return result
            }.value
            self.busy = false
            self.runner = nil
            self.progress = nil
            if let tracks = result.review {
                self.reviewed = tracks
                self.duration = result.duration
                self.status = "\(tracks.count) cuts ready to review."
                self.showReview = true
            } else if result.cancelled {
                self.status = "Cancelled. Completed files remain in the output folder."
                self.lastOutput = root
            } else {
                self.lastOutput = result.lastFolder ?? root
                self.status = "Finished · \(result.count) tracks exported."
                if !result.errors.isEmpty {
                    self.status = "Finished with errors · \(result.count) tracks exported."
                    self.errorMessage = result.errors.joined(separator: "\n\n")
                }
            }
        }
    }

    func cancel() {
        status = "Stopping…"
        runner?.cancel()
    }

    func saveReview(_ tracks: [Track]) {
        reviewed = tracks
        status = "\(tracks.count) reviewed cuts ready for export."
        showReview = false
    }

    func preview(_ time: Double) {
        stopPreview()
        guard let source, !isFolder else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: source)
            player.currentTime = max(0, min(time - 2, max(0, player.duration - 0.1)))
            player.play()
            self.player = player
            previewTask = Task {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if !Task.isCancelled { self.stopPreview() }
            }
        } catch { errorMessage = "Preview failed: \(error.localizedDescription)" }
    }

    func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        player?.stop()
        player = nil
    }
}

private struct WorkResult: Sendable {
    var count = 0
    var errors: [String] = []
    var cancelled = false
    var lastFolder: URL?
    var review: [Track]?
    var duration = 0.0
}

struct ContentView: View {
    @StateObject private var model = CutModel()
    @State private var advanced = false
    private let mp3 = UTType(filenameExtension: "mp3") ?? .audio

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Button("Choose MP3") {
                                    model.pick([mp3]) { model.chooseSource($0, folder: false) }
                                }
                                Button("Choose Folder") {
                                    model.pick([], directory: true) { model.chooseSource($0, folder: true) }
                                }
                                Spacer()
                            }
                            if let source = model.source {
                                Label(source.lastPathComponent, systemImage: model.isFolder ? "folder.fill" : "waveform")
                                    .font(.headline)
                                Text(source.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            } else {
                                Text("Drop an MP3 album or a folder here.").foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                    } label: {
                        Label("1  Source", systemImage: "tray.and.arrow.down")
                    }
                    GroupBox {
                        VStack(alignment: .leading, spacing: 14) {
                            if !model.isFolder {
                                HStack {
                                    Image(systemName: "list.bullet.rectangle")
                                    Text(model.tracklist?.lastPathComponent ?? "No tracklist selected")
                                        .lineLimit(1).foregroundStyle(model.tracklist == nil ? .secondary : .primary)
                                    Spacer()
                                    Button("Choose TXT") { model.pick([.plainText]) { model.chooseTracklist($0) } }
                                    if model.tracklist != nil {
                                        Button { model.chooseTracklist(nil) } label: { Image(systemName: "xmark") }
                                            .help("Remove tracklist")
                                    }
                                }
                            } else {
                                Text("Folder mode uses matching .txt files beside each MP3. Files without a match use silence detection after confirmation.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                if let artwork = model.artwork, let image = NSImage(contentsOf: artwork) {
                                    Image(nsImage: image).resizable().scaledToFill()
                                        .frame(width: 46, height: 46).clipShape(RoundedRectangle(cornerRadius: 6))
                                } else {
                                    Image(systemName: "photo").font(.title2).frame(width: 46, height: 46)
                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                                }
                                Text(model.artwork?.lastPathComponent ?? "Artwork optional")
                                    .lineLimit(1).foregroundStyle(model.artwork == nil ? .secondary : .primary)
                                Spacer()
                                Button("Choose Image") { model.pick([.jpeg, .png]) { model.artwork = $0 } }
                                if model.artwork != nil {
                                    Button { model.artwork = nil } label: { Image(systemName: "xmark") }
                                        .help("Remove artwork")
                                }
                            }
                            Text(model.artwork == nil ? "Existing embedded artwork is kept when available." : "This image will be embedded in every exported track.")
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(6)
                    } label: {
                        Label("2  Tracklist & Artwork", systemImage: "square.stack")
                    }
                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(model.outputRoot?.path ?? "Next to the source")
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                                Spacer()
                                Button("Choose Folder") { model.pick([], directory: true) { model.destination = $0 } }
                                if model.destination != nil {
                                    Button("Default") { model.destination = nil }
                                }
                            }
                            Toggle("Use track titles in filenames", isOn: $model.useTitles)
                            if !model.useTitles {
                                Text("Names follow the source, such as Album - 01.mp3.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            DisclosureGroup("Silence settings", isExpanded: $advanced) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Threshold")
                                        Slider(value: $model.noise, in: -80 ... -20, step: 1)
                                        Text("\(Int(model.noise)) dB").monospacedDigit().frame(width: 65)
                                    }
                                    HStack {
                                        Text("Minimum gap")
                                        Slider(value: $model.gap, in: 0.25 ... 5, step: 0.25)
                                        Text(String(format: "%.2f s", model.gap)).monospacedDigit().frame(width: 65)
                                    }
                                }.padding(.top, 6)
                            }
                            if model.reviewed != nil {
                                Label("Reviewed cuts will be used.", systemImage: "checkmark.circle")
                                    .font(.caption).foregroundStyle(.green)
                            }
                        }.padding(6)
                    } label: {
                        Label("3  Export", systemImage: "folder")
                    }
                }.padding(20)
            }.disabled(model.busy)
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.status).font(.callout).lineLimit(2)
                    if model.busy {
                        if let progress = model.progress {
                            ProgressView(value: progress)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                Spacer()
                if model.busy {
                    Button("Cancel") { model.cancel() }
                } else {
                    if let output = model.lastOutput {
                        Button("Show in Finder") { NSWorkspace.shared.open(output) }
                    }
                    if !model.isFolder {
                        Button("Review Cuts") {
                            if model.reviewed != nil { model.showReview = true }
                            else { model.start(reviewOnly: true) }
                        }.disabled(model.source == nil)
                    }
                    Button {
                        model.requestCut()
                    } label: {
                        Label("Magic Cut", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.source == nil)
                }
            }.padding(16)
        }
        .dropDestination(for: URL.self) { urls, _ in model.drop(urls) }
        .disabled(false)
        .onChange(of: model.noise) { _ in if model.tracklist == nil { model.reviewed = nil } }
        .onChange(of: model.gap) { _ in if model.tracklist == nil { model.reviewed = nil } }
        .alert("No tracklist provided", isPresented: $model.showReminder) {
            if !model.isFolder {
                Button("Choose Tracklist") {
                    model.pick([.plainText]) { model.chooseTracklist($0) }
                }
            }
            Button(model.reviewed != nil ? "Use Reviewed Cuts" : "Use Silence Detection") { model.start(reviewOnly: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.isFolder
                 ? "Some albums have no matching TXT. Magic Cut will find silent gaps in those files. Continue?"
                 : "Would you like to add a timestamped TXT first? Silence detection can miss transitions in continuous music.")
        }
        .alert("Magic Cut", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .sheet(isPresented: $model.showReview, onDismiss: { model.stopPreview() }) {
            if let tracks = model.reviewed {
                ReviewView(model: model, tracks: tracks, duration: model.duration)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 27, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 55, height: 55)
                .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 2) {
                Text("Magic Cut").font(.largeTitle.bold())
                Text("Split an MP3 album into individual tracks.").foregroundStyle(.secondary)
            }
        }.padding(.bottom, 4)
    }
}

struct ReviewView: View {
    @ObservedObject var model: CutModel
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ReviewRow]
    @State private var issue: String?
    let duration: Double

    init(model: CutModel, tracks: [Track], duration: Double) {
        self.model = model
        self.duration = duration
        _rows = State(initialValue: tracks.map(ReviewRow.init))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review cuts").font(.title.bold())
            Text("Edit each start time and title. The last track ends at \(Timecode.display(duration, precise: true)).")
                .foregroundStyle(.secondary)
            HStack {
                Text("#").frame(width: 30)
                Text("Start").frame(width: 105, alignment: .leading)
                Text("Title")
                Spacer()
            }.font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach($rows) { $row in
                        HStack {
                            Text("\((rows.firstIndex(where: { $0.id == row.id }) ?? 0) + 1)")
                                .font(.caption.monospacedDigit()).frame(width: 30)
                            TextField("0:00.000", text: $row.time).frame(width: 105)
                            TextField("Title", text: $row.title)
                            Button {
                                if let time = Timecode.parse(row.time) { model.preview(time) }
                            } label: { Image(systemName: "play.fill") }.help("Preview around this cut")
                            Button {
                                rows.removeAll { $0.id == row.id }
                            } label: { Image(systemName: "minus.circle") }.help("Remove this cut")
                        }
                    }
                }
            }
            HStack {
                Button("Add Cut") {
                    let last = rows.last.flatMap { Timecode.parse($0.time) } ?? 0
                    rows.append(ReviewRow(time: Timecode.display(min(last + 10, max(0, duration - 0.1)), precise: true),
                                          title: "Track \(rows.count + 1)"))
                }
                Spacer()
                Button("Stop Preview") { model.stopPreview() }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Cuts") { save() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            if let issue { Text(issue).foregroundStyle(.red).font(.caption) }
        }.padding(22).frame(width: 650, height: 460)
    }

    private func save() {
        do {
            let tracks = try rows.map { row -> Track in
                guard let time = Timecode.parse(row.time) else { throw CutError("Invalid time: \(row.time)") }
                return Track(start: time, title: row.title.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            try Tracklist.validate(tracks, duration: duration)
            model.saveReview(tracks)
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
