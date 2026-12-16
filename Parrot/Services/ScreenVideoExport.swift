import Foundation
import AVFoundation

/// One movie of a call to share — the screen recording with
/// both sides of the audio, lined up the way the meeting page plays them.
///
/// First choice: HEVC video and the two tracks mixed into one AAC track, an
/// .mp4 any player plays. If that encode fails (the AAC encoder has failed to
/// start on some macOS versions, see AudioCaptureManager), a passthrough .mov
/// keeps the original video and both audio tracks as they are; QuickTime
/// plays them together.
enum ScreenVideoExport {

    enum Failure: LocalizedError {
        case noVideo
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noVideo: "This meeting has no screen recording."
            case .failed(let why): "Couldn't export the video: \(why)"
            }
        }
    }

    static func hasVideo(_ meeting: Meeting) -> Bool {
        guard let path = meeting.screenVideoPath?.nilIfEmpty else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    /// Writes the movie to Downloads and returns where it went.
    static func export(_ meeting: Meeting) async throws -> URL {
        guard let videoPath = meeting.screenVideoPath?.nilIfEmpty,
              FileManager.default.fileExists(atPath: videoPath) else { throw Failure.noVideo }

        let composition = AVMutableComposition()
        let video = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        guard let sourceVideo = try await video.loadTracks(withMediaType: .video).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure.noVideo }
        let videoDuration = try await video.load(.duration)
        let offset = CMTime(seconds: max(0, meeting.screenVideoOffset ?? 0), preferredTimescale: 600)
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: sourceVideo, at: offset)
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)

        var mixInputs: [AVMutableAudioMixInputParameters] = []
        for path in [meeting.systemAudioPath.nilIfEmpty, meeting.micAudioPath?.nilIfEmpty].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: path) {
            let audio = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let sourceAudio = try await audio.loadTracks(withMediaType: .audio).first,
                  let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let duration = try await audio.load(.duration)
            try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sourceAudio, at: .zero)
            let input = AVMutableAudioMixInputParameters(track: audioTrack)
            input.setVolume(1, at: .zero)
            mixInputs.append(input)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = mixInputs

        let name = meeting.title.replacingOccurrences(of: " ", with: "_")
        do {
            let url = ExportService.downloadsURL(filename: name, extension: "mp4")
            try await run(composition, preset: AVAssetExportPresetHEVCHighestQuality, fileType: .mp4,
                          audioMix: mix, to: url)
            return url
        } catch {
            NSLog("Parrot: video export re-encode failed (\(error.localizedDescription)), saving passthrough .mov")
            let url = ExportService.downloadsURL(filename: name, extension: "mov")
            try await run(composition, preset: AVAssetExportPresetPassthrough, fileType: .mov,
                          audioMix: nil, to: url)
            return url
        }
    }

    private static func run(_ asset: AVAsset, preset: String, fileType: AVFileType,
                            audioMix: AVAudioMix?, to url: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw Failure.failed("no exporter for \(preset)")
        }
        session.outputURL = url
        session.outputFileType = fileType
        session.audioMix = audioMix
        session.shouldOptimizeForNetworkUse = true
        await session.export()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw Failure.failed(session.error?.localizedDescription ?? "export didn't finish")
        }
    }
}
