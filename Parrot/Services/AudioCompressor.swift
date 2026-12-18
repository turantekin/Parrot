import AVFoundation
import Foundation

/// Re-encodes a finished recording to Opus, in a .caf at the same path (#160).
/// Capture writes Float32 PCM (~230 MB an hour per track); Opus 24 kbps keeps
/// speech clear at about 1/25 of that. The path doesn't change, so every
/// reader (player, diarization, re-transcribe, polish, export) keeps working.
/// The original is only replaced after the copy reads back whole.
enum AudioCompressor {
    struct Saved { let before: Int64; let after: Int64 }
    enum CompressError: Error { case verifyFailed(String) }

    /// One Opus packet is 320 frames at 16 kHz: the encoder may drop at most
    /// that much from the end.
    static let frameTolerance: AVAudioFramePosition = 320

    static func settings(for source: AVAudioFormat) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatOpus,
         AVSampleRateKey: source.sampleRate,
         AVNumberOfChannelsKey: source.channelCount,
         AVEncoderBitRateKey: 24_000 * Int(source.channelCount)]
    }

    /// Only uncompressed .caf tracks: imports (m4a, mp3, wav keep their own
    /// format and name), files done before, and files iCloud has offloaded
    /// (reading one would download it) are left alone.
    static func needsCompression(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "caf",
              FileManager.default.fileExists(atPath: url.path), !AudioStorage.isOffloaded(url),
              let file = try? AVAudioFile(forReading: url),
              let id = file.fileFormat.settings[AVFormatIDKey] as? NSNumber
        else { return false }
        return id.uint32Value == kAudioFormatLinearPCM && file.length > 0
    }

    static func framesMatch(source: AVAudioFramePosition, output: AVAudioFramePosition) -> Bool {
        abs(source - output) <= frameTolerance
    }

    @discardableResult
    static func compress(_ url: URL) throws -> Saved {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).compressing.caf")
        try? fm.removeItem(at: temp)
        do {
            let source = try AVAudioFile(forReading: url)
            let sourceFrames = source.length
            // The writer finalizes its header when it goes away: until then
            // the file reads as 0 frames. Keep it in its own scope.
            do {
                let output = try AVAudioFile(forWriting: temp, settings: settings(for: source.processingFormat),
                                             commonFormat: .pcmFormatFloat32, interleaved: false)
                guard let chunk = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1 << 16) else {
                    throw CompressError.verifyFailed("no buffer")
                }
                while source.framePosition < source.length {
                    try source.read(into: chunk)
                    if chunk.frameLength == 0 { break }
                    try output.write(from: chunk)
                }
            }
            try verify(temp, sourceFrames: sourceFrames)
            // Deleted meanwhile (clean-up, Delete): don't bring it back.
            guard fm.fileExists(atPath: url.path) else { throw CompressError.verifyFailed("original gone") }
            let before = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let after = (try? fm.attributesOfItem(atPath: temp.path)[.size] as? Int64) ?? 0
            _ = try fm.replaceItemAt(url, withItemAt: temp)
            return Saved(before: before, after: after)
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    /// Opus inside, the right length, and it decodes to the end.
    private static func verify(_ url: URL, sourceFrames: AVAudioFramePosition) throws {
        let file = try AVAudioFile(forReading: url)
        guard (file.fileFormat.settings[AVFormatIDKey] as? NSNumber)?.uint32Value == kAudioFormatOpus else {
            throw CompressError.verifyFailed("not Opus")
        }
        guard framesMatch(source: sourceFrames, output: file.length) else {
            throw CompressError.verifyFailed("length \(file.length) vs \(sourceFrames)")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16) else {
            throw CompressError.verifyFailed("no buffer")
        }
        var decoded: AVAudioFramePosition = 0
        while file.framePosition < file.length {
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            decoded += AVAudioFramePosition(buffer.frameLength)
        }
        guard framesMatch(source: sourceFrames, output: decoded) else {
            throw CompressError.verifyFailed("decoded \(decoded) vs \(sourceFrames)")
        }
    }
}
