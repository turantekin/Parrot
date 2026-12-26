import AVFoundation
import SwiftData
import Foundation

/// Audio storage (#160): compressing finished tracks, choosing the folder,
/// archiving. Real files in a temp folder; no app state touched.
extension ProfileTest {
    /// A Parrot-shaped track: Float32 16 kHz mono PCM .caf, tone plus noise.
    static func writePCMTrack(_ url: URL, seconds: Int) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = 16000 * seconds
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = buffer.floatChannelData![0]
        for i in 0..<frames {
            let t = Float(i) / 16000
            samples[i] = 0.3 * sin(2 * .pi * (220 + 80 * sin(t)) * t) + Float.random(in: -0.02...0.02)
        }
        try file.write(from: buffer)
    }

    static func storageTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parrot-storage-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func testAudioCompressor() {
        let dir = storageTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("system_test.caf")
        let m4a = dir.appendingPathComponent("import_test.m4a")
        do {
            try writePCMTrack(url, seconds: 120)
            do {
                let aac = try AVAudioFile(forWriting: m4a, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                ], commonFormat: .pcmFormatFloat32, interleaved: false)
                let src = try AVAudioFile(forReading: url)
                let buffer = AVAudioPCMBuffer(pcmFormat: src.processingFormat, frameCapacity: 16000)!
                try src.read(into: buffer)
                try aac.write(from: buffer)
            }
        } catch {
            check("compress: test tracks written (\(error))", false)
            return
        }

        check("compress: PCM needs it", AudioCompressor.needsCompression(url))
        check("compress: an m4a is left alone", !AudioCompressor.needsCompression(m4a))
        check("compress: a missing file is left alone",
              !AudioCompressor.needsCompression(dir.appendingPathComponent("gone.caf")))

        // Open a reader on the PCM first: it must finish on the old file
        // even though the path is swapped under it.
        let openReader = try? AVAudioFile(forReading: url)

        guard let saved = try? AudioCompressor.compress(url) else {
            check("compress: compress succeeds", false)
            return
        }
        // 2 min at 24 kbps is 360 KB, plus the ~235 KB the CAF writer reserves
        // for its packet table: a wrong bitrate (the encoder default is ~88 kbps)
        // would land well above.
        check("compress: about 24 kbps", saved.after < 120 * 24_000 / 8 + 300_000 && saved.after * 10 < saved.before)
        let back = try? AVAudioFile(forReading: url)
        check("compress: same path, Opus inside",
              (back?.fileFormat.settings[AVFormatIDKey] as? NSNumber)?.uint32Value == kAudioFormatOpus)
        check("compress: frames kept", AudioCompressor.framesMatch(source: 1_920_000, output: back?.length ?? 0))
        check("compress: done twice is a no-op", !AudioCompressor.needsCompression(url))
        check("compress: frames within a packet",
              AudioCompressor.framesMatch(source: 1000, output: 700)
                  && !AudioCompressor.framesMatch(source: 1000, output: 600))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        check("compress: no temp file left", Set(names) == ["system_test.caf", "import_test.m4a"])

        var framesRead: AVAudioFramePosition = 0
        if let openReader,
           let buffer = AVAudioPCMBuffer(pcmFormat: openReader.processingFormat, frameCapacity: 1 << 16) {
            while openReader.framePosition < openReader.length {
                guard (try? openReader.read(into: buffer)) != nil, buffer.frameLength > 0 else { break }
                framesRead += AVAudioFramePosition(buffer.frameLength)
            }
        }
        check("compress: an open reader finishes on the old file", framesRead == 1_920_000)
    }
}

extension ProfileTest {
    @MainActor
    static func testCompressSelection() {
        typealias S = RecordingManager.StorageItem
        let id = UUID()
        func item(_ status: MeetingStatus, _ paths: [String], current: Bool = false, failed: Bool = false) -> S {
            S(id: id, status: status, paths: paths, isCurrent: current, failed: failed)
        }
        let pick = RecordingManager.tracksToCompress
        check("compress pick: still processing is skipped", pick([item(.processing, ["/a.caf"])]).isEmpty)
        check("compress pick: still recording is skipped", pick([item(.recording, ["/a.caf"])]).isEmpty)
        check("compress pick: the current recording is skipped", pick([item(.done, ["/a.caf"], current: true)]).isEmpty)
        check("compress pick: a meeting that failed before is skipped", pick([item(.done, ["/a.caf"], failed: true)]).isEmpty)
        check("compress pick: empty paths are skipped", pick([item(.done, ["", ""])]).isEmpty)
        let both = pick([item(.done, ["/system.caf", "/mic.caf"])])
        check("compress pick: a done meeting gives both tracks, in order",
              both.map(\.path) == ["/system.caf", "/mic.caf"] && both.allSatisfy { $0.meetingID == id })
        check("compress pick: a failed call (salvaged) is compressed too", pick([item(.failed, ["/a.caf"])]).count == 1)
    }
}

extension ProfileTest {
    static func testAudioFolder() {
        let dir = storageTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("Chosen", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("mic_a.caf").path, contents: Data([1]))

        let moves = AudioStorage.plannedMoves(
            paths: ["/old/system_a.caf", "/old/mic_a.caf", folder.appendingPathComponent("system_b.caf").path, ""],
            into: folder)
        check("folder: a path already inside is not moved", !moves.contains { $0.from.hasSuffix("system_b.caf") })
        check("folder: empty paths are not moved", !moves.contains { $0.from.isEmpty })
        check("folder: a free name keeps its name",
              moves.first { $0.from == "/old/system_a.caf" }?.to == folder.appendingPathComponent("system_a.caf").path)
        check("folder: a clash gets a number",
              moves.first { $0.from == "/old/mic_a.caf" }?.to == folder.appendingPathComponent("mic_a 2.caf").path)
        let twice = AudioStorage.plannedMoves(paths: ["/x/system_c.caf", "/y/system_c.caf"], into: folder)
        check("folder: two files with one name in one batch don't clash",
              Set(twice.map(\.to)).count == 2)

        // Copy, then check the copy, before anything points at it.
        let src = dir.appendingPathComponent("system_src.caf")
        FileManager.default.createFile(atPath: src.path, contents: Data(repeating: 7, count: 4096))
        let dst = folder.appendingPathComponent("system_src.caf")
        check("folder: a verified copy lands", (try? AudioStorage.copyVerified(from: src.path, to: dst.path)) != nil
              && FileManager.default.fileExists(atPath: dst.path))
        check("folder: the original stays until the meeting points at the copy",
              FileManager.default.fileExists(atPath: src.path))
        check("folder: copying a missing file fails cleanly",
              (try? AudioStorage.copyVerified(from: dir.appendingPathComponent("gone.caf").path,
                                              to: folder.appendingPathComponent("gone.caf").path)) == nil
              && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("gone.caf").path))

        check("folder: with no folder chosen, recordings use the built-in one",
              AudioStorage.directory(chosen: nil) == AudioStorage.builtIn())
        check("folder: an unreachable chosen folder falls back to the built-in one",
              AudioStorage.directory(chosen: dir.appendingPathComponent("Unplugged")) == AudioStorage.builtIn())
        check("folder: a reachable chosen folder is used", AudioStorage.directory(chosen: folder) == folder)

        check("recovery: a missing file keeps its paths (drive not connected)",
              !RecordingManager.shouldDropAudioPaths(fileExists: false, opens: false))
        check("recovery: a broken file drops its paths", RecordingManager.shouldDropAudioPaths(fileExists: true, opens: false))
        check("recovery: a good file keeps its paths", !RecordingManager.shouldDropAudioPaths(fileExists: true, opens: true))
    }
}

extension ProfileTest {
    /// The real manager on an in-memory store and real files: move a
    /// meeting's recordings, then compress them where they landed.
    @MainActor
    static func testMoveAndCompressMeetings() {
        let schema = Schema([Meeting.self, TranscriptSegment.self, CallInsight.self, CallProfile.self, SpeakerProfile.self])
        guard let container = try? ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        ) else { check("move: container", false); return }
        let context = container.mainContext
        let rm = RecordingManager(memory: MeetingMemory(directory: nil), chats: AskChatStore(directory: nil))
        rm.attachForHarness(modelContext: context)

        let dir = storageTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("Old", isDirectory: true)
        let new = dir.appendingPathComponent("New", isDirectory: true)
        for d in [old, new] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let system = old.appendingPathComponent("system_x.caf"), mic = old.appendingPathComponent("mic_x.caf")
        do {
            try writePCMTrack(system, seconds: 5)
            try writePCMTrack(mic, seconds: 5)
        } catch { check("move: tracks written", false); return }

        let done = Meeting(title: "Done call", systemAudioPath: system.path, micAudioPath: mic.path)
        done.status = .done
        let busy = Meeting(title: "Still processing", systemAudioPath: old.appendingPathComponent("system_y.caf").path)
        busy.status = .processing
        FileManager.default.createFile(atPath: busy.systemAudioPath, contents: Data([1, 2, 3]))
        let gone = Meeting(title: "File gone", systemAudioPath: old.appendingPathComponent("system_gone.caf").path)
        gone.status = .done
        [done, busy, gone].forEach(context.insert)
        try? context.save()

        let preview = rm.audioToMove(into: new)
        check("move: the confirmation counts finished meetings with files only", preview.count == 1 && preview.bytes > 0)

        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor in
            let result = await rm.moveAudio(to: new)
            check("move: one meeting moved, none failed", result.moved == 1 && result.failed == 0)
            check("move: the meeting points at the new folder",
                  done.systemAudioPath == new.appendingPathComponent("system_x.caf").path
                      && done.micAudioPath == new.appendingPathComponent("mic_x.caf").path)
            check("move: the files are there", FileManager.default.fileExists(atPath: done.systemAudioPath)
                  && FileManager.default.fileExists(atPath: done.micAudioPath ?? ""))
            check("move: the originals are gone", !FileManager.default.fileExists(atPath: system.path)
                  && !FileManager.default.fileExists(atPath: mic.path))
            check("move: a meeting still processing stays put",
                  busy.systemAudioPath.hasPrefix(old.path) && FileManager.default.fileExists(atPath: busy.systemAudioPath))
            check("move: a missing file keeps its path", gone.systemAudioPath == old.appendingPathComponent("system_gone.caf").path)
            check("move: progress clears", rm.storageProgress == nil)

            UserDefaults.standard.setVolatileDomain([RecordingManager.compressKey: true], forName: UserDefaults.argumentDomain)
            rm.compressAfterCall(done)
            await rm.compressTask?.value
            check("compress after call: both tracks compressed in the new folder",
                  !AudioCompressor.needsCompression(URL(fileURLWithPath: done.systemAudioPath))
                      && !AudioCompressor.needsCompression(URL(fileURLWithPath: done.micAudioPath ?? ""))
                      && (try? AVAudioFile(forReading: URL(fileURLWithPath: done.systemAudioPath)))?.length ?? 0 > 79_000)
            check("compress after call: nothing marked failed", !done.audioCompressFailed)
            sem.signal()
        }
        while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: .now + 0.01) }
        UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
    }
}

extension ProfileTest {
    static func testArchiveRules() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        let archived = UUID(), local = UUID(), whole = UUID()
        let items = [
            Retention.Item(id: archived, date: now - 40 * day, hasAudio: true, finished: true, archived: true),
            Retention.Item(id: local, date: now - 40 * day, hasAudio: true, finished: true),
            Retention.Item(id: whole, date: now - 400 * day, hasAudio: true, finished: true, archived: true),
        ]
        let due = Retention.due(items, now: now, audioDays: 30, meetingDays: 365)
        check("archive: audio already in the archive isn't due again", !due.audio.contains(archived))
        check("archive: old local audio is due", due.audio.contains(local))
        check("archive: deleting whole meetings still wins", due.meetings == [whole])
        check("archive: off does nothing",
              Retention.due(items, now: now, audioDays: 0, meetingDays: 0) == (audio: [UUID](), meetings: [UUID]()))
        check("archive: delete stays the default", Retention.audioAction(nil) == .delete)
        check("archive: a stored choice is read", Retention.audioAction("archive") == .archive)

        let folder = URL(fileURLWithPath: "/Volumes/Cloud/Parrot Archive", isDirectory: true)
        check("archive: files inside the folder count as archived",
              Retention.isArchived(paths: ["/Volumes/Cloud/Parrot Archive/system_a.caf", "",
                                           "/Volumes/Cloud/Parrot Archive/mic_a.caf"], archive: folder))
        check("archive: one file outside means not archived",
              !Retention.isArchived(paths: ["/Volumes/Cloud/Parrot Archive/system_a.caf", "/old/mic_a.caf"], archive: folder))
        check("archive: a sibling folder with the same prefix doesn't count",
              !Retention.isArchived(paths: ["/Volumes/Cloud/Parrot Archive 2/system_a.caf"], archive: folder))
        check("archive: no archive folder, nothing is archived",
              !Retention.isArchived(paths: ["/Volumes/Cloud/Parrot Archive/system_a.caf"], archive: nil))
        check("archive: no files, nothing is archived", !Retention.isArchived(paths: ["", ""], archive: folder))
    }
}

/// Findings from the branch review (#160).
extension ProfileTest {
    @MainActor
    static func testStorageReviewFixes() {
        let dir = storageTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("A", isDirectory: true), b = dir.appendingPathComponent("B", isDirectory: true)
        for d in [a, b] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

        // 1. Leaving a folder must not lose access to recordings still in it.
        let suite = "parrot-storage-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try? AudioStorage.setFolder(a, defaults: defaults)
        try? AudioStorage.setFolder(b, defaults: defaults)
        AudioStorage.clearFolder(defaults: defaults)
        let known = Set(AudioStorage.rememberedFolders(defaults: defaults).map(\.standardizedFileURL.path))
        check("review: a folder you leave is still opened at launch",
              known.contains(a.standardizedFileURL.path) && known.contains(b.standardizedFileURL.path))
        check("review: leaving the folder goes back to built-in", AudioStorage.chosen == nil)

        // 2 + 3. Archived audio stays out of folder moves and compression.
        let archive = dir.appendingPathComponent("Archive", isDirectory: true)
        let paths = [archive.appendingPathComponent("system_old.caf").path, "/old/mic_new.caf", ""]
        check("review: archived files are left out of moves and compression",
              AudioStorage.localPaths(paths, archive: archive) == ["/old/mic_new.caf", ""])
        check("review: with no archive, every path counts", AudioStorage.localPaths(paths, archive: nil) == paths)

        // 5. An imported WAV keeps being a WAV.
        let wav = dir.appendingPathComponent("import_x.wav")
        if let f = try? AVAudioFile(forWriting: wav, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ]), let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 1600) {
            buffer.frameLength = 1600
            try? f.write(from: buffer)
        }
        check("review: an imported WAV isn't rewritten as Opus", !AudioCompressor.needsCompression(wav))

        // 4. A meeting deleted while a batch is running is skipped, not read.
        let schema = Schema([Meeting.self, TranscriptSegment.self, CallInsight.self, CallProfile.self, SpeakerProfile.self])
        guard let container = try? ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        ) else { check("review: container", false); return }
        let context = container.mainContext
        let rm = RecordingManager(memory: MeetingMemory(directory: nil), chats: AskChatStore(directory: nil))
        rm.attachForHarness(modelContext: context)
        let src = dir.appendingPathComponent("system_del.caf")
        FileManager.default.createFile(atPath: src.path, contents: Data([1, 2, 3]))
        let gone = Meeting(title: "Deleted mid-batch", systemAudioPath: src.path)
        gone.status = .done
        context.insert(gone)
        try? context.save()
        context.delete(gone)
        try? context.save()
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor in
            let moved = (try? await rm.relocate(gone, into: b)) ?? true
            check("review: a deleted meeting is skipped", moved == false
                  && FileManager.default.fileExists(atPath: src.path)
                  && !FileManager.default.fileExists(atPath: b.appendingPathComponent("system_del.caf").path))
            sem.signal()
        }
        while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: .now + 0.01) }
    }
}

/// Found by running the sandboxed app with a drive unplugged (#160).
extension ProfileTest {
    @MainActor
    static func testUnreachableFolders() {
        // The real path, as the folder picker gives it (/private/var, not /var).
        let temp = storageTempDir()
        let dir = URL(fileURLWithPath: realpath(temp.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? temp.path,
                      isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "parrot-storage-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            AudioStorage.openScopes(defaults: defaults)  // both folders back to nil
        }
        let audio = dir.appendingPathComponent("Audio", isDirectory: true)
        let archive = dir.appendingPathComponent("Archive", isDirectory: true)
        for d in [audio, archive] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try? AudioStorage.setFolder(audio, defaults: defaults)
        try? AudioStorage.setArchive(archive, defaults: defaults)
        let archived = archive.appendingPathComponent("system_a.caf").path

        // Both folders vanish (drive unplugged), then Parrot launches.
        for d in [audio, archive] { try? FileManager.default.removeItem(at: d) }
        AudioStorage.openScopes(defaults: defaults)
        check("unplugged: the archive is still known", AudioStorage.archiveChosen?.lastPathComponent == "Archive")
        check("unplugged: its recordings still count as archived",
              Retention.isArchived(paths: [archived], archive: AudioStorage.archiveChosen))
        check("unplugged: nothing is moved into it", AudioStorage.archiveFolder() == nil)
        check("unplugged: the chosen folder keeps its name for the note",
              AudioStorage.chosen?.lastPathComponent == "Audio" && AudioStorage.usingFallback)
        check("unplugged: new recordings go to the built-in folder", AudioStorage.directory() == AudioStorage.builtIn())
        check("unplugged: looking for a folder never mounts a disk",
              AudioStorage.resolveOptions.contains(.withoutMounting) && AudioStorage.resolveOptions.contains(.withSecurityScope))

        let leaving = SettingsView.FolderChoice(url: nil, count: 0, bytes: 0, unreachable: "Audio")
        check("unplugged: leaving the folder doesn't offer to move what can't move", leaving.confirm == "Change")
        check("unplugged: it says the recordings stay on the drive",
              leaving.message.contains("already in Audio stay there"))
        check("folder dialog: one recording is singular",
              SettingsView.FolderChoice(url: audio, count: 1, bytes: 10).message.contains("move 1 recording ("))

        // Plugged back in while Parrot is open.
        for d in [audio, archive] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        AudioStorage.openScopes(defaults: defaults)
        check("plugged back in: both folders are used again",
              !AudioStorage.usingFallback && AudioStorage.archiveFolder()?.lastPathComponent == "Archive")

        // Clean-up set to delete, with the drive still unplugged.
        check("clean-up: files on an unplugged drive are left for later",
              !RecordingManager.canDeleteAudio(paths: ["/Volumes/NotConnected-\(suite)/a.caf", ""]))
        check("clean-up: a file already gone from a folder that's there can be cleared",
              RecordingManager.canDeleteAudio(paths: [dir.appendingPathComponent("gone.caf").path]))
    }
}

/// Findings from the PR review (#181).
extension ProfileTest {
    static func testCopyAndOffloadGuards() {
        let dir = storageTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let from = dir.appendingPathComponent("system_a.caf"), taken = dir.appendingPathComponent("taken.caf")
        let theirs = Data("someone else's file".utf8)
        try? Data(repeating: 7, count: 4096).write(to: from)
        try? theirs.write(to: taken)
        // The file turned up (iCloud sync) after the move was planned.
        check("copy: a taken name fails", (try? AudioStorage.copyVerified(from: from.path, to: taken.path)) == nil)
        check("copy: a file it didn't make is left alone", (try? Data(contentsOf: taken)) == theirs)
        check("copy: the recording is still there", FileManager.default.fileExists(atPath: from.path))
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        check("copy: nothing half-made is left", names == ["system_a.caf", "taken.caf"])

        let onlyMic: (URL) -> Bool = { $0.lastPathComponent == "mic.caf" }
        check("offloaded: the mic track alone counts",
              AudioStorage.anyOffloaded(["/a/system.caf", "/a/mic.caf"], isOffloaded: onlyMic))
        check("offloaded: both here is fine",
              !AudioStorage.anyOffloaded(["/a/system.caf", nil, ""], isOffloaded: onlyMic))
    }
}
