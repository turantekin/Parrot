import AVFoundation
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
