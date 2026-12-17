import Foundation
import AVFoundation
import Observation
import CameraLinkMedia

struct TakeMetadata: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var project: String
    var created: Date
    var duration: Double
    var files: [String]           // segment file names, in order
    var notes: String
    var preset: String?
    var width: Int
    var height: Int
    var codec: String
    var fps: Int
    var audioSource: String
    var status: Status
    enum Status: String, Codable { case recording, complete, recovered }
}

/// Owns the take lifecycle: file naming and folders, the active `MovieRecorder` segment(s), pause/resume,
/// segment rollover on disconnect or format change, MP4 remux, sidecar metadata and crash recovery.
@MainActor @Observable
final class TakeRecorder {
    enum State: Equatable { case idle, countdown(Int), recording, paused, finishing }
    enum Container: String, CaseIterable, Codable { case mov, mp4 }

    private(set) var state: State = .idle { didSet { if state != oldValue { onStateChange?(state) } } }
    @ObservationIgnored var onStateChange: ((State) -> Void)?
    private(set) var elapsed: TimeInterval = 0
    private(set) var lastError: String?
    private(set) var takes: [TakeMetadata] = []
    private(set) var freeBytes: Int64 = 0
    private(set) var segmentCount = 0

    /// Off for automated test runs so a temp folder never becomes the user's recording folder.
    @ObservationIgnored var persistDestination = true
    var destination: URL = UserDefaults.standard.url(forKey: "destination")
        ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("CameraLink") {
        didSet { if persistDestination { UserDefaults.standard.set(destination, forKey: "destination") }; refreshTakes() }
    }
    var project: String = UserDefaults.standard.string(forKey: "project") ?? "Untitled" {
        didSet { if persistDestination { UserDefaults.standard.set(project, forKey: "project") } }
    }
    var container: Container = Container(rawValue: UserDefaults.standard.string(forKey: "container") ?? "") ?? .mp4 {
        didSet { UserDefaults.standard.set(container.rawValue, forKey: "container") }
    }
    var audioCodec: MovieRecorder.AudioCodec = .aac
    var countdownSeconds: Int = UserDefaults.standard.object(forKey: "countdown") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(countdownSeconds, forKey: "countdown") }
    }

    /// Recording queue state (touched only on `queue`).
    private let queue = DispatchQueue(label: "camlink.recorder", qos: .userInitiated)
    nonisolated(unsafe) private var writer: MovieRecorder?
    nonisolated(unsafe) private var segmentArmed = false
    nonisolated(unsafe) private var audioFormat: CMFormatDescription?
    nonisolated(unsafe) private var audioOffset = CMTime.zero
    nonisolated(unsafe) private var takeDir: URL?
    nonisolated(unsafe) private var baseName = ""
    nonisolated(unsafe) private var segmentIndex = 0
    nonisolated(unsafe) private var finishedSegments: [(Int, URL)] = []
    private let finishGroup = DispatchGroup()
    nonisolated(unsafe) private var pausedFlag = false
    nonisolated(unsafe) private var lastKeyframeRequest = Date.distantPast
    nonisolated(unsafe) private var priorSegmentsDuration: Double = 0

    private var current: TakeMetadata?
    private var timer: Timer?
    private var countdownTask: Task<Void, Never>?

    /// Asks the phone for a keyframe (needed at segment start and on resume).
    var requestKeyframe: (() -> Void)?

    init() {
        refreshTakes()
        refreshDiskSpace()
    }

    var takeFolder: URL {
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        return destination.appendingPathComponent(day).appendingPathComponent(sanitize(project))
    }

    // MARK: Control (main actor)

    func startWithCountdown(metadata: TakeMetadata, audioFormat: CMFormatDescription?) {
        guard state == .idle else { return }
        guard countdownSeconds > 0 else { start(metadata: metadata, audioFormat: audioFormat); return }
        countdownTask = Task {
            for n in stride(from: countdownSeconds, to: 0, by: -1) {
                state = .countdown(n)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { state = .idle; return }
            }
            start(metadata: metadata, audioFormat: audioFormat)
        }
    }

    func cancelCountdown() { countdownTask?.cancel(); countdownTask = nil; if case .countdown = state { state = .idle } }

    private func start(metadata: TakeMetadata, audioFormat af: CMFormatDescription?) {
        let dir = takeFolder
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            lastError = "Cannot create folder \(dir.path): \(error.localizedDescription)"; state = .idle; return
        }
        let n = nextTakeNumber(in: dir)
        var meta = metadata
        meta.name = "\(sanitize(project)) Take \(n)"
        meta.project = project
        meta.status = .recording
        current = meta
        writeSidecar(meta, dir: dir)
        let name = meta.name
        queue.sync {
            takeDir = dir; baseName = name; segmentIndex = 0; finishedSegments = []; priorSegmentsDuration = 0
            audioFormat = af; pausedFlag = false; segmentArmed = true; writer = nil
        }
        lastError = nil
        state = .recording
        elapsed = 0
        startTimer()
        requestKeyframe?()
    }

    func pause() {
        guard state == .recording else { return }
        state = .paused
        queue.async { self.pausedFlag = true; self.writer?.pause() }
    }

    func resume() {
        guard state == .paused else { return }
        state = .recording
        queue.async { self.pausedFlag = false; self.writer?.resume() }
        requestKeyframe?()
    }

    func stop() async {
        guard state == .recording || state == .paused else { cancelCountdown(); return }
        state = .finishing
        timer?.invalidate()
        let urls: [URL] = await withCheckedContinuation { cont in
            queue.async {
                if let w = self.writer { self.finishSegment(w, index: self.segmentIndex) }
                self.writer = nil
                self.segmentArmed = false
                // Wait for every segment (including ones rolled earlier) to be fully written.
                self.finishGroup.notify(queue: self.queue) {
                    cont.resume(returning: self.finishedSegments.sorted { $0.0 < $1.0 }.map(\.1))
                }
            }
        }
        var finalURLs = urls
        if container == .mp4 {
            finalURLs = []
            for u in urls {
                let mp4 = u.deletingPathExtension().appendingPathExtension("mp4")
                do {
                    try await MovieExport.remuxToMP4(u, to: mp4)
                    try? FileManager.default.removeItem(at: u)
                    finalURLs.append(mp4)
                } catch {
                    lastError = "MP4 remux failed, kept MOV: \(error.localizedDescription)"
                    finalURLs.append(u)
                }
            }
        }
        if var meta = current, let dir = queue.sync(execute: { takeDir }) {
            meta.files = finalURLs.map(\.lastPathComponent)
            meta.duration = elapsed
            meta.status = .complete
            if finalURLs.isEmpty { lastError = lastError ?? "Nothing was recorded (no video frames arrived)." }
            writeSidecar(meta, dir: dir)
        }
        current = nil
        state = .idle
        refreshTakes()
        refreshDiskSpace()
    }

    /// The stream format changed (camera switch) or the link dropped: close the current segment; the next
    /// keyframe starts "part N+1" of the same take, so nothing already recorded is put at risk.
    func rollSegment(reason: String) {
        guard state == .recording || state == .paused else { return }
        Log.recorder.info("rolling segment: \(reason)")
        queue.async {
            guard let w = self.writer else { return }
            self.priorSegmentsDuration += w.duration.seconds
            self.finishSegment(w, index: self.segmentIndex)
            self.writer = nil
            self.segmentArmed = true
        }
        requestKeyframe?()
    }

    /// Callable from any queue (the phone-audio path calls it on the media queue). Only before a segment's writer exists.
    nonisolated func setAudioFormat(_ f: CMFormatDescription?) { queue.async { if self.writer == nil, f != nil { self.audioFormat = f } } }
    func setAudioOffset(ms: Double) { queue.async { self.audioOffset = CMTime(seconds: ms / 1000, preferredTimescale: 48000) } }

    // MARK: Sample intake (any queue)

    nonisolated func appendVideo(_ sample: CMSampleBuffer) {
        queue.async { [self] in
            guard segmentArmed || writer != nil else { return }
            if let w = writer, let fmt = CMSampleBufferGetFormatDescription(sample),
               !CMFormatDescriptionEqual(fmt, otherFormatDescription: w.config.videoFormat) {
                // Parameter sets changed mid-take → new segment.
                Task { @MainActor in self.rollSegment(reason: "video format changed") }
                return
            }
            if writer == nil {
                guard sample.isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sample), let dir = takeDir else {
                    throttleKeyframeRequest(); return
                }
                segmentIndex += 1
                let suffix = segmentIndex > 1 ? " part \(segmentIndex)" : ""
                let url = dir.appendingPathComponent("\(baseName)\(suffix).mov")
                do {
                    writer = try MovieRecorder(.init(url: url, videoFormat: fmt, audioFormat: audioFormat, audioCodec: .aac))
                    segmentArmed = false
                    if pausedFlag { writer?.pause() }
                    Task { @MainActor in self.segmentCount = self.queue.sync { self.segmentIndex } }
                } catch {
                    let msg = "Recorder: \(error)"
                    Task { @MainActor in self.lastError = msg }
                    return
                }
            }
            writer?.appendVideo(sample)
            if writer?.needsKeyframe == true { throttleKeyframeRequest() }
            if case .failed(let msg) = writer?.state {
                writer = nil
                segmentArmed = true
                Task { @MainActor in self.lastError = "Recording segment failed: \(msg) — continuing in a new segment." }
            }
        }
    }

    nonisolated func appendAudio(_ sample: CMSampleBuffer) {
        queue.async { [self] in
            guard let w = writer else { return }
            if audioOffset == .zero { w.appendAudio(sample); return }
            var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
                                            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample) + audioOffset,
                                            decodeTimeStamp: .invalid)
            var out: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                                  sampleTimingArray: &timing, sampleBufferOut: &out)
            w.appendAudio(out ?? sample)
        }
    }

    /// Must be called on `queue`.
    nonisolated private func finishSegment(_ w: MovieRecorder, index: Int) {
        finishGroup.enter()
        Task {
            do {
                let u = try await w.finish()
                queue.async { self.finishedSegments.append((index, u)); self.finishGroup.leave() }
            } catch {
                let msg = "Segment \(index) failed to finalize: \(error)"
                Task { @MainActor in self.lastError = msg }
                finishGroup.leave()
            }
        }
    }

    nonisolated private func throttleKeyframeRequest() {
        guard Date().timeIntervalSince(lastKeyframeRequest) > 0.5 else { return }
        lastKeyframeRequest = Date()
        Task { @MainActor in self.requestKeyframe?() }
    }

    // MARK: Library

    func refreshTakes() {
        var found: [TakeMetadata] = []
        let fm = FileManager.default
        if let e = fm.enumerator(at: destination, includingPropertiesForKeys: nil) {
            for case let url as URL in e where url.pathExtension == "camlink" {
                guard let data = try? Data(contentsOf: url), var meta = try? JSONDecoder.iso.decode(TakeMetadata.self, from: data) else { continue }
                // A sidecar still marked "recording" means the app quit mid-take: the fragmented MOV
                // segments on disk are playable up to their last 2-second fragment.
                if meta.status == .recording && current?.id != meta.id {
                    let dir = url.deletingLastPathComponent()
                    let segs = (try? fm.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix(meta.name) && ($0.hasSuffix(".mov") || $0.hasSuffix(".mp4")) }.sorted() ?? []
                    meta.files = segs
                    meta.status = .recovered
                    writeSidecar(meta, dir: dir)
                }
                found.append(meta)
            }
        }
        takes = found.sorted { $0.created > $1.created }
    }

    func url(for take: TakeMetadata, file: String? = nil) -> URL? {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: destination, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in e where url.lastPathComponent == "\(take.name).camlink" {
            let dir = url.deletingLastPathComponent()
            guard let f = file ?? take.files.first else { return dir }
            return dir.appendingPathComponent(f)
        }
        return nil
    }

    func update(_ take: TakeMetadata) {
        guard let dir = url(for: take, file: nil)?.deletingLastPathComponent() ?? url(for: take)?.deletingLastPathComponent() else { return }
        writeSidecar(take, dir: dir)
        refreshTakes()
    }

    func rename(_ take: TakeMetadata, to newName: String) {
        let clean = sanitize(newName)
        guard !clean.isEmpty, let first = url(for: take) else { return }
        let dir = first.deletingLastPathComponent()
        var meta = take
        var newFiles: [String] = []
        for f in take.files {
            let newFile = f.replacingOccurrences(of: take.name, with: clean)
            try? FileManager.default.moveItem(at: dir.appendingPathComponent(f), to: dir.appendingPathComponent(newFile))
            newFiles.append(newFile)
        }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(take.name).camlink"))
        meta.name = clean
        meta.files = newFiles
        writeSidecar(meta, dir: dir)
        refreshTakes()
    }

    func refreshDiskSpace() {
        let probe = FileManager.default.fileExists(atPath: destination.path) ? destination : destination.deletingLastPathComponent()
        let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        freeBytes = v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    // MARK: Helpers

    private func startTimer() {
        timer?.invalidate()
        let start = Date()
        var pausedTotal: TimeInterval = 0
        var pausedSince: Date?
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.state == .paused { if pausedSince == nil { pausedSince = Date() } } else if let p = pausedSince { pausedTotal += Date().timeIntervalSince(p); pausedSince = nil }
                self.elapsed = Date().timeIntervalSince(start) - pausedTotal - (pausedSince.map { Date().timeIntervalSince($0) } ?? 0)
                if Int(self.elapsed * 10) % 50 == 0 { self.refreshDiskSpace() }
            }
        }
    }

    private func nextTakeNumber(in dir: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let prefix = "\(sanitize(project)) Take "
        let nums = files.compactMap { f -> Int? in
            guard f.hasPrefix(prefix) else { return nil }
            return Int(f.dropFirst(prefix.count).prefix { $0.isNumber })
        }
        return (nums.max() ?? 0) + 1
    }

    private func writeSidecar(_ meta: TakeMetadata, dir: URL) {
        let url = dir.appendingPathComponent("\(meta.name).camlink")
        do { try JSONEncoder.iso.encode(meta).write(to: url, options: .atomic) } catch {
            lastError = "Could not save take info: \(error.localizedDescription)"
        }
    }

    private func sanitize(_ s: String) -> String {
        s.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-").trimmingCharacters(in: .whitespaces)
    }
}

extension JSONEncoder {
    static let iso: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
}
extension JSONDecoder {
    static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}
