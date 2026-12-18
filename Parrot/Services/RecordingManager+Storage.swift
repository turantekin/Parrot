import Foundation
import SwiftData

/// Audio storage (#160): compress finished calls in place.
extension RecordingManager {
    static let compressKey = "compressAudioAfterCall"

    struct StorageProgress: Equatable {
        var label: String
        var done: Int
        var total: Int
    }

    struct CompressJob: Equatable {
        let meetingID: UUID
        let path: String
    }

    /// What the selection rule needs to know about a meeting.
    struct StorageItem {
        let id: UUID
        let status: MeetingStatus
        let paths: [String]
        let isCurrent: Bool
        let failed: Bool
    }

    static var compressAfterCallOn: Bool {
        UserDefaults.standard.object(forKey: compressKey) as? Bool ?? true
    }

    /// Finished meetings only (a salvaged `.failed` call too), never the call
    /// being recorded, never one whose compression failed its check before.
    /// Whether a file is still uncompressed is checked when it's its turn.
    nonisolated static func tracksToCompress(_ items: [StorageItem]) -> [CompressJob] {
        items.flatMap { item -> [CompressJob] in
            guard item.status == .done || item.status == .failed, !item.isCurrent, !item.failed else { return [] }
            return item.paths.filter { !$0.isEmpty }.map { CompressJob(meetingID: item.id, path: $0) }
        }
    }

    /// After a call is saved, when the setting is on (it is by default).
    func compressAfterCall(_ meeting: Meeting) {
        guard Self.compressAfterCallOn else { return }
        enqueueCompression(for: [meeting], showProgress: false)
    }

    /// Settings → Storage → Compress Now: every older recording.
    func compressExisting() {
        guard let modelContext else { return }
        let meetings = (try? modelContext.fetch(FetchDescriptor<Meeting>())) ?? []
        enqueueCompression(for: meetings, showProgress: true)
    }

    /// Sums what's still uncompressed, for the Storage settings.
    func refreshUncompressedBytes() async {
        guard let modelContext else { return }
        let meetings = (try? modelContext.fetch(FetchDescriptor<Meeting>())) ?? []
        let paths = Self.tracksToCompress(meetings.map(storageItem)).map(\.path)
        uncompressedBytes = await Task.detached(priority: .utility) {
            paths.reduce(Int64(0)) { sum, path in
                guard AudioCompressor.needsCompression(URL(fileURLWithPath: path)) else { return sum }
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
                return sum + size
            }
        }.value
    }

    private func storageItem(_ m: Meeting) -> StorageItem {
        StorageItem(id: m.id, status: m.status,
                    paths: AudioStorage.localPaths([m.systemAudioPath, m.micAudioPath ?? ""], archive: AudioStorage.archiveChosen),
                    isCurrent: isRecording && currentMeeting?.id == m.id, failed: m.audioCompressFailed)
    }

    private func enqueueCompression(for meetings: [Meeting], showProgress: Bool) {
        let queued = Set(compressQueue.map(\.path))
        let jobs = Self.tracksToCompress(meetings.map(storageItem)).filter { !queued.contains($0.path) }
        guard !jobs.isEmpty else { return }
        compressQueue += jobs
        if showProgress {
            storageProgress = StorageProgress(label: "Compressing", done: 0, total: compressQueue.count)
        }
        runCompression()
    }

    /// One file at a time, off the main thread. Never during a call (it would
    /// compete with live transcription): a batch stops at the next file and
    /// carries on after the next call is saved.
    func runCompression() {
        guard compressTask == nil else { return }
        compressTask = Task { [weak self] in
            var saved: Int64 = 0
            var count = 0
            while let self, !self.compressQueue.isEmpty, !self.isRecording, !self.isMovingAudio {
                let job = self.compressQueue.removeFirst()
                let result = await Task.detached(priority: .utility) { () -> Result<AudioCompressor.Saved?, Error> in
                    let url = URL(fileURLWithPath: job.path)
                    guard AudioCompressor.needsCompression(url) else { return .success(nil) }
                    return Result { try AudioCompressor.compress(url) }
                }.value
                switch result {
                case .success(let s?):
                    saved += s.before - s.after
                    count += 1
                case .success(nil):
                    break
                case .failure(let error):
                    NSLog("Parrot: compression skipped \((job.path as NSString).lastPathComponent): \(error)")
                    self.markCompressFailed(job.meetingID)
                }
                self.storageProgress?.done += 1
            }
            guard let self else { return }
            self.compressTask = nil
            self.storageProgress = nil
            if count > 0 {
                NSLog("Parrot: compressed \(count) track(s), saved \(ByteCountFormatter.string(fromByteCount: saved, countStyle: .file))")
                await self.refreshUncompressedBytes()
            }
        }
    }

    private func markCompressFailed(_ id: UUID) {
        guard let modelContext,
              let meeting = try? modelContext.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })).first
        else { return }
        meeting.audioCompressFailed = true
        try? modelContext.save()
    }

    // MARK: Moving recordings

    /// Finished meetings with a file outside `folder`, never the call being recorded.
    private func meetingsToMove(into folder: URL) -> [Meeting] {
        guard let modelContext else { return [] }
        let meetings = (try? modelContext.fetch(FetchDescriptor<Meeting>())) ?? []
        return meetings.filter { m in
            (m.status == .done || m.status == .failed)
                && !(isRecording && currentMeeting?.id == m.id)
                && AudioStorage.plannedMoves(paths: Self.filePaths(m), into: folder)
                    .contains { FileManager.default.fileExists(atPath: $0.from) }
        }
    }

    /// A meeting's files, leaving out what's already archived: changing the
    /// audio folder doesn't pull archived audio back out.
    private static func filePaths(_ m: Meeting) -> [String] {
        AudioStorage.localPaths([m.systemAudioPath, m.micAudioPath ?? "", m.screenVideoPath ?? ""],
                                archive: AudioStorage.archiveChosen)
    }

    /// For the confirmation: how many recordings and how much would move.
    func audioToMove(into folder: URL) -> (count: Int, bytes: Int64) {
        let meetings = meetingsToMove(into: folder)
        let bytes = meetings.flatMap(Self.filePaths).filter { !$0.isEmpty }.reduce(Int64(0)) { sum, path in
            sum + ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0)
        }
        return (meetings.count, bytes)
    }

    /// Moves every finished meeting's files into `folder`, one meeting at a time.
    func moveAudio(to folder: URL) async -> (moved: Int, failed: Int) {
        await relocateAll(meetingsToMove(into: folder), into: folder, label: "Moving")
    }

    /// Clean-up's "Move it to a folder": the due meetings' audio to the archive.
    func archiveAudio(_ meetings: [Meeting], into folder: URL) async -> (moved: Int, failed: Int) {
        await relocateAll(meetings, into: folder, label: "Archiving")
    }

    private func relocateAll(_ meetings: [Meeting], into folder: URL, label: String) async -> (moved: Int, failed: Int) {
        guard !isMovingAudio else { return (0, 0) }  // one batch at a time
        isMovingAudio = true
        await compressTask?.value
        defer {
            isMovingAudio = false
            storageProgress = nil
            runCompression()
        }
        storageProgress = StorageProgress(label: label, done: 0, total: meetings.count)
        var moved = 0, failed = 0
        for meeting in meetings {
            do {
                if try await relocate(meeting, into: folder) { moved += 1 }
            } catch {
                failed += 1
                NSLog("Parrot: couldn't move audio for a meeting: \(error.localizedDescription)")
            }
            storageProgress?.done += 1
        }
        NSLog("Parrot: \(label.lowercased()) audio of \(moved) meeting(s), \(failed) failed")
        return (moved, failed)
    }

    /// Copy (checked), point the meeting at the copies, save, then delete the
    /// originals: a crash at any step leaves a meeting that plays. A file
    /// that's already missing keeps its path. True when something moved.
    @discardableResult
    func relocate(_ meeting: Meeting, into folder: URL) async throws -> Bool {
        // Deleted while the batch ran: don't read it.
        guard meeting.modelContext != nil, !meeting.isDeleted else { return false }
        let moves = AudioStorage.plannedMoves(paths: Self.filePaths(meeting), into: folder)
            .filter { FileManager.default.fileExists(atPath: $0.from) }
        guard !moves.isEmpty else { return false }
        try await Task.detached(priority: .utility) {
            var copied: [String] = []
            do {
                for move in moves {
                    try AudioStorage.copyVerified(from: move.from, to: move.to)
                    copied.append(move.to)
                }
            } catch {
                copied.forEach { try? FileManager.default.removeItem(atPath: $0) }
                throw error
            }
        }.value
        // Deleted while copying: drop the copies, touch nothing else.
        guard meeting.modelContext != nil, !meeting.isDeleted else {
            moves.forEach { try? FileManager.default.removeItem(atPath: $0.to) }
            return false
        }
        let to = Dictionary(moves.map { ($0.from, $0.to) }, uniquingKeysWith: { a, _ in a })
        if let path = to[meeting.systemAudioPath] { meeting.systemAudioPath = path }
        if let mic = meeting.micAudioPath, let path = to[mic] { meeting.micAudioPath = path }
        if let video = meeting.screenVideoPath, let path = to[video] { meeting.screenVideoPath = path }
        try modelContext?.save()
        await Task.detached(priority: .utility) {
            moves.forEach { try? FileManager.default.removeItem(atPath: $0.from) }
        }.value
        return true
    }
}
