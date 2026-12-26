import SwiftUI
import SwiftData
import CoreGraphics
import AVFoundation
import UserNotifications
import IOKit.ps

/// Orchestrates audio capture, transcription, and storage for a recording session.
@MainActor
@Observable
final class RecordingManager {
    let audioCaptureManager = AudioCaptureManager()
    let screenRecorder = ScreenRecorder()
    let transcriptionEngine = TranscriptionEngine()
    let diarizationEngine = DiarizationEngine()
    /// Live-labels sweep (experimental, "liveSpeakerLabels" default): the
    /// repeating task and the previous run's label→embedding identities.
    private var liveSweepTask: Task<Void, Never>?
    /// Follows the call for the screen recording: the camera, the call window.
    @ObservationIgnored private var screenWatch: Task<Void, Never>?
    /// Checks in a row that found the call app off the mic.
    @ObservationIgnored private var screenMicGoneChecks = 0
    /// The latest screen recording step; the next one waits for it.
    @ObservationIgnored private var screenStep: Task<Void, Never>?
    /// What the call screen's Record screen button shows.
    private(set) var screenState: ScreenState = .off
    /// Why the last start failed (no permission…), for the button's tooltip.
    private(set) var screenError: String?
    /// Busy starting, pausing or resuming: the button waits.
    private(set) var screenBusy = false
    private var liveAnchors: [String: [Float]] = [:]
    /// Live voiceprint matches (label → remembered name), display-only —
    /// bubbles show "Gürkan?" while the stored label stays Speaker N until
    /// the user confirms post-call.
    private(set) var liveSpeakerSuggestions: [String: String] = [:]
    // Routes to Claude / Ollama / a custom server per Settings → Copilot.
    let callAnalysisEngine: CallAnalysisEngine
    /// This call's live nudges (the pill, the Copilot banner, the report timeline).
    let nudges = LiveNudgeSession()
    let knowledgeBase = KnowledgeBaseService()
    /// TypeSafe client for the copilot's "From your docs" excerpts; inert
    /// without a key (see CallAnalysisEngine.fastPathAvailable).
    let docMatcher = JevDocMatcher()
    let profileStore = ProfileStore()
    /// The Mac's calendars (opt-in): names meetings, lists who's on them.
    let calendar = CalendarService()
    /// Notices calls in other apps and offers to record them.
    let callWatcher = CallWatcher()
    /// Every finished meeting, searchable on the Mac (Ask Parrot).
    let memory: MeetingMemory
    /// Ask Parrot's saved chats.
    let chats: AskChatStore
    /// Next steps → Apple Reminders (asks for access on first use).
    let reminders = RemindersService()
    /// The local Ollama server and its one model pull, shared by onboarding,
    /// Settings and the Home card.
    let ollama = OllamaService()
    /// Installs the Ollama app from inside Parrot (onboarding, private path).
    let ollamaInstaller = OllamaInstaller()

    /// Optional one-line context for the next call, set from the dashboard.
    var nextCallBrief = ""

    private(set) var isRecording = false
    private(set) var recordingStartTime: Date?
    private(set) var elapsedTime: TimeInterval = 0
    private(set) var currentMeeting: Meeting?
    /// The call that just stopped, by any path (Stop, menu bar, ⌘., auto
    /// stop): the window opens it and asks for a title and a note. The
    /// window clears it.
    var justFinished: Meeting?
    /// Meetings whose About was asked for this launch: one try each.
    private var aboutTried: Set<UUID> = []

    /// Edits the brief of the call in progress: the copilot uses it from its
    /// next request and the meeting keeps the new text.
    func updateBrief(_ text: String) {
        callAnalysisEngine.updateBrief(text)
        currentMeeting?.brief = text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// Guards against a second startRecording slipping in during the `await`s
    /// before isRecording is set — which would start a duplicate transcription
    /// loop and double every segment.
    private var isStarting = false
    /// Mirror of isStarting for the stop path: stop now drains the transcription
    /// backlog (seconds, not instant), so without this a double-stop would persist
    /// insights twice and run postProcess twice, and a start-during-stop would
    /// cancel the draining loop and share buffers with the old session. Readable
    /// so the live view can show a "Finalizing…" state.
    private(set) var isStopping = false
    /// Post-call chains still writing a report. Counted before their task
    /// starts, so the update notice can't slip in between stop and report.
    private var chainsInFlight = 0
    private var timer: Timer?
    private(set) var modelContext: ModelContext?

    /// "Still recording?" for the forgot-to-stop case (#50: a call left
    /// running for two idle hours). A transcript line is the voice signal;
    /// the voice gate keeps an idle room from producing any.
    private var lastVoiceAt: Date?
    private var lastIdleReminderAt: Date?
    /// PARROT_IDLE_REMINDER_SECONDS shortens it for testing.
    static let idleReminderAfter: TimeInterval = ProcessInfo.processInfo
        .environment["PARROT_IDLE_REMINDER_SECONDS"].flatMap(TimeInterval.init) ?? 15 * 60
    static let idleReminderID = "idle-reminder"

    /// Non-nil while a file import runs — drives the import banner in the UI.
    private(set) var importProgress: ImportProgress?
    /// Audio storage (#160), see RecordingManager+Storage: progress of
    /// Compress Now (later: moving recordings), nil when idle.
    var storageProgress: StorageProgress?
    /// Bytes still uncompressed in finished meetings; refreshed when the
    /// Storage settings open and after a batch.
    var uncompressedBytes: Int64 = 0
    @ObservationIgnored var compressQueue: [CompressJob] = []
    @ObservationIgnored var compressTask: Task<Void, Never>?
    /// Recordings are being moved to another folder: compression waits.
    @ObservationIgnored var isMovingAudio = false
    /// Report rewrites running (or just failed), by meeting id. Here, not in
    /// the sheet, so "Keep working" can close the sheet; see startRewrite.
    var rewrites: [UUID: RewriteRun] = [:]

    struct ImportProgress: Equatable {
        var fileName: String
        var phase: Phase
        enum Phase {
            case transcribing, analyzing
            var label: String {
                switch self {
                case .transcribing: "Transcribing…"
                case .analyzing: "Analyzing…"
                }
            }
        }
    }

    /// `memory`/`chats` are overridable so the `--ask-chat-test` harness can
    /// point them at a scratch directory instead of the real Application
    /// Support store — normal app code keeps calling `RecordingManager()`.
    /// (nil defaults, not `= MeetingMemory()`: a default-argument expression
    /// isn't MainActor-isolated, so it can't call these actor-isolated inits.)
    /// `provider` too: the Ask routing test records every prompt with a stub.
    init(memory: MeetingMemory? = nil, chats: AskChatStore? = nil, provider: AnalysisProvider? = nil) {
        callAnalysisEngine = CallAnalysisEngine(provider: provider ?? SwitchingAnalysisProvider())
        self.memory = memory ?? MeetingMemory()
        self.chats = chats ?? AskChatStore()
        callAnalysisEngine.knowledgeBase = knowledgeBase
        callAnalysisEngine.docMatcher = docMatcher
    }

    /// Dev-harness only (--help-shots): seed a live-looking session so
    /// LiveRecordingView can render offscreen without recording anything.
    func seedForSnapshot(meeting: Meeting, elapsed: TimeInterval, modelContext: ModelContext) {
        self.modelContext = modelContext
        currentMeeting = meeting
        elapsedTime = elapsed
        recordingStartTime = Date().addingTimeInterval(-elapsed)
        isRecording = true
    }

    /// Dev-harness only (--ask-chat-test): a store to ask against, no recording.
    func attachForHarness(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    /// Initialize and load the default WhisperKit model
    func prepare(modelContext: ModelContext) async {
        self.modelContext = modelContext
        // A chosen audio folder needs its scope open before recovery reads paths.
        AudioStorage.openScopes()
        AudioStorage.watchDrives
        recoverInterruptedRecordings(in: modelContext)
        profileStore.seedAndMigrateIfNeeded(context: modelContext, knowledgeBase: knowledgeBase)
        // Detection needs no model to watch the mic; it declines to offer a
        // recording until the model below is ready.
        callWatcher.recordingManager = self
        callWatcher.start()
        // Starts Sparkle at launch (not only when Settings opens) and keeps
        // Restart now away from a call, its report, and imports.
        AppUpdater.shared.isBusy = { [weak self] in
            guard let self else { return false }
            return isRecording || isBusy || chainsInFlight > 0
        }
        // Catch the memory up with meetings finished before it existed (or
        // changed since): background, low priority, local only.
        Task { await syncMemory() }
        // A private-path setup whose model download never finished.
        Task { await ollama.resumeIfNeeded() }
        await transcriptionEngine.loadModel(
            UserDefaults.standard.string(forKey: "whisperModel") ?? "base"
        )
    }

    /// A meeting left in `.recording` or `.processing` means the previous session was
    /// killed (crash or force-quit) before it could finish. The live transcript is
    /// already durable — `addSegment` saves every segment as it lands — so instead of
    /// discarding these, salvage the ones that captured any speech: re-run the normal
    /// post-call chain (diarization + report) on the surviving transcript and present
    /// them as recovered. Only truly empty orphans (killed before a word) stay failed.
    ///
    /// Runs at launch, off WhisperKit (transcript exists, diarization is energy-based,
    /// the report is a cloud call), so it needn't wait for the model.
    ///
    /// An import saves its lines only at the end, so one cut short has none; but its
    /// audio is whole, in app storage. Those wait for the model and start over, once:
    /// a file that brings Parrot down must not do it at every launch. After that it
    /// fails, and Transcribe Again on the meeting is the way back.
    func recoverInterruptedRecordings(in context: ModelContext) {
        let byImport = FetchDescriptor<Meeting>(sortBy: [SortDescriptor(\.importedAt)])
        guard let meetings = try? context.fetch(byImport) else { return }
        var changed = false
        for meeting in meetings where meeting.status == .recording || meeting.status == .processing {
            if meeting.segments.isEmpty, canTranscribeAgain(meeting), !meeting.wasRecovered {
                meeting.wasRecovered = true
                meeting.status = .processing
                interruptedImports.append(meeting.id)
            } else if meeting.segments.isEmpty {
                // Nothing was captured — the audio was never finalized and there's no
                // transcript to keep. Fail it, as before.
                meeting.status = .failed
                if meeting.errorMessage == nil {
                    meeting.errorMessage = "Recording was interrupted before it finished."
                }
            } else {
                // Salvageable: finish it in the background like a just-stopped call.
                meeting.wasRecovered = true
                meeting.status = .processing
                if meeting.duration == 0 {
                    meeting.duration = meeting.sortedSegments.last?.endTime ?? 0
                }
                let ref = meeting
                Task { await self.finishRecovery(meeting: ref) }
            }
            changed = true
        }
        if changed { try? context.save() }
    }

    private func finishRecovery(meeting: Meeting) async {
        // A private call stays private through its salvaged report.
        await CloudGate.$scopeLocal.withValue(meeting.onDeviceOnly) {
            await self.finishRecoveryWork(meeting: meeting)
        }
    }

    /// Only a file that's there but won't open (a crash left its header
    /// unfinished) loses its paths. A missing one may be on a drive that isn't
    /// connected: keep the paths so it plays again once it's back.
    nonisolated static func shouldDropAudioPaths(fileExists: Bool, opens: Bool) -> Bool {
        fileExists && !opens
    }

    private func finishRecoveryWork(meeting: Meeting) async {
        // Audio is best-effort: a crash leaves the .caf header unfinalized, so it may
        // not open. If it doesn't, drop the paths so no dead player shows and
        // diarization is skipped cleanly (segments keep their live "Me"/"Them" labels).
        if let path = meeting.systemAudioPath.nilIfEmpty,
           Self.shouldDropAudioPaths(fileExists: FileManager.default.fileExists(atPath: path),
                                     opens: (try? AVAudioFile(forReading: URL(fileURLWithPath: path))) != nil) {
            meeting.systemAudioPath = ""
            meeting.micAudioPath = nil
            try? modelContext?.save()
        }

        // A crash in the video's first seconds leaves a file nothing can play.
        if let path = meeting.screenVideoPath?.nilIfEmpty,
           (try? await AVURLAsset(url: URL(fileURLWithPath: path)).loadTracks(withMediaType: .video))?.isEmpty ?? true {
            try? FileManager.default.removeItem(atPath: path)
            meeting.screenVideoPath = nil
            meeting.screenVideoOffset = nil
            meeting.screenPauseRanges = nil
        }

        // Same chain a clean stop runs: diarization refines speakers and sets .done;
        // the report runs when the copilot is configured. Coaching stays on — a
        // crashed live call still has a real per-segment "Me"/"Them" split.
        await postProcess(meeting: meeting)
        if callAnalysisEngine.isEnabled, callAnalysisEngine.provider.isConfigured,
           meeting.summary == nil {
            callAnalysisEngine.provider.resetUsage()
            await generateSummary(meeting: meeting)
        }
        writeAIUsage(meeting: meeting, polishSeconds: 0)
        meeting.status = .done
        try? modelContext?.save()
        await meetingFinished(meeting)
    }

    // MARK: - Bookmarks

    /// Bumped on every successful mark so the live view can flash a
    /// confirmation, whichever path (button, menu, global hotkey) marked it.
    private(set) var lastMarked: Bookmark?

    /// Marks "now" in the call in progress. Returns nil when not recording,
    /// or when a mark already sits within `Bookmark.mergeWindow` (a double
    /// press is one moment).
    @discardableResult
    func markMoment(label: String = "") -> Bookmark? {
        guard isRecording, !isStopping, let meeting = currentMeeting,
              let start = recordingStartTime else { return nil }
        guard let mark = meeting.addBookmark(at: Date.now.timeIntervalSince(start), label: label) else {
            return nil
        }
        try? modelContext?.save()
        lastMarked = mark
        return mark
    }

    /// Labels a mark made during the call (the live view's quick field).
    func labelMoment(_ id: UUID, label: String) {
        currentMeeting?.renameBookmark(id, to: label)
        try? modelContext?.save()
    }

    /// ⌃⌥M marks a moment from any app — the user is in Zoom, not Parrot.
    /// Registered only while recording so the combo is never held otherwise.
    private let markHotKey = GlobalHotKey()
    static let globalMarkHotKeyDefaultsKey = "globalMarkHotKey"

    private func registerMarkHotKey() {
        let enabled = UserDefaults.standard.object(forKey: Self.globalMarkHotKeyDefaultsKey) as? Bool ?? true
        guard enabled else { return }
        markHotKey.register(.markMoment) { [weak self] in
            Task { @MainActor in self?.markMoment() }
        }
    }

    /// ⌃⌥⇧M mutes your side from any app (#96): Zoom's own mute never reaches
    /// Parrot. Held only while recording, like Mark's.
    private let muteHotKey = GlobalHotKey()
    private var lastMuteToggle = Date.distantPast

    var isMuted: Bool { audioCaptureManager.micMuted }

    func toggleMute() {
        // With Parrot in front, the global shortcut and the menu's own both fire.
        guard Date().timeIntervalSince(lastMuteToggle) > 0.3 else { return }
        lastMuteToggle = Date()
        audioCaptureManager.setMicMuted(!audioCaptureManager.micMuted)
    }

    /// Settings toggled mid-call: take effect now, not next recording.
    func refreshMarkHotKey() {
        markHotKey.unregister()
        if isRecording { registerMarkHotKey() }
    }

    // MARK: - Detected calls

    /// Imports the last session was still transcribing when it quit.
    private(set) var interruptedImports: [UUID] = []

    /// Starting, stopping or importing: not the moment to offer a recording.
    var isBusy: Bool { isStarting || isStopping || importProgress != nil }

    /// WhisperKit is loaded and free. One owner at a time: no import while
    /// recording or while another import runs.
    var canImport: Bool { !isRecording && !isBusy && transcriptionEngine.isReady }

    /// Starts recording a call noticed in another app (or from a calendar
    /// reminder). Same permission preflight as every Record button; the
    /// matched calendar event may pick the profile. Returns whether a
    /// recording is running afterwards.
    @discardableResult
    func startDetectedCall(appID: String?) async -> Bool {
        guard let modelContext, !isRecording, !isBusy else { return isRecording }
        var override: CallProfile?
        if calendar.isConnected, let event = calendar.currentEvent() {
            let profiles = profileStore.profiles(in: modelContext)
            if let id = CalendarService.matchProfile(title: event.title,
                                                     profiles: profiles.map { ($0.id, $0.name) }) {
                override = profiles.first { $0.id == id }
            }
        }
        do {
            try await preflightPermissionsAndStart(modelContext: modelContext, profileOverride: override)
        } catch {
            NSLog("Parrot: detected-call recording failed to start, \(error.localizedDescription)")
        }
        return isRecording
    }

    // MARK: - Recording Control

    /// The one shared entry point for every "start recording" button — checks
    /// permissions, then starts. Returns without starting (and without throwing)
    /// when a permission flow was triggered instead.
    func preflightPermissionsAndStart(modelContext: ModelContext,
                                      profileOverride: CallProfile? = nil) async throws {
        // Check the system-audio permission BEFORE touching any capture API.
        // macOS 15+: the audio-only tap permission (optimistic after the one
        // official prompt — its grant can't be read back, see PermissionFlow).
        // macOS 14: Screen Recording, where querying SCShareableContent while
        // unauthorized pops the OS prompt AND throws. Either way PermissionFlow
        // posts a single prompt or deep-links to Settings — never both.
        if #available(macOS 15.0, *) {
            // .promptShown proceeds too: the recording starts while the one-time
            // OS prompt hovers, and the silent-tap rescue picks the grant up
            // within ~15 s of Allow. Blocking would ransom the meeting to a
            // dialog for a grant we can't even read back. Only .openSettings
            // (asked before, still never proven) pauses to point at the pane.
            guard PermissionFlow.requestSystemAudioCapture() != .openSettings else { return }
        } else {
            guard PermissionFlow.requestScreenCapture() == .granted else { return }
        }

        // Ensure the microphone is authorized so the user's own voice ("Me")
        // is captured. Without this the engine runs but feeds silence.
        // Non-fatal: system audio still records if denied.
        _ = await PermissionFlow.requestMicrophone()

        try await startRecording(modelContext: modelContext, profileOverride: profileOverride)
    }

    /// `profileOverride` records this one call under another profile (a
    /// detected call whose calendar title names one) without changing the
    /// user's active choice.
    func startRecording(modelContext: ModelContext, profileOverride: CallProfile? = nil) async throws {
        self.modelContext = modelContext
        // Reject re-entry up front (before any await) so a double-trigger can't
        // start two recordings / two transcription loops. Also blocked while a
        // file import is running — both drive the same shared WhisperKit.
        guard !isRecording, !isStarting, !isStopping, importProgress == nil else { return }
        guard transcriptionEngine.isReady else {
            throw RecordingError.modelNotReady
        }
        isStarting = true
        defer { isStarting = false }

        // Create meeting
        let meeting = Meeting()
        modelContext.insert(meeting)

        // Persist active profile/brief/snapshot onto the meeting
        let profile = profileOverride ?? profileStore.activeProfile
        meeting.profile = profile
        meeting.profileSnapshotData = profile.flatMap { try? JSONEncoder().encode($0.kinds) }

        // On-device only (globally, or for this profile): the live call
        // passes it to transcription and the copilot explicitly; the
        // post-call chain runs inside CloudGate's scope.
        meeting.onDeviceOnly = UserDefaults.standard.bool(forKey: CloudGate.globalKey)
            || profile?.onDeviceOnly == true

        // The calendar event this call belongs to names the meeting and
        // lists who's on it. The invite's text reaches the copilot only if
        // the user turned that on (it's someone else's writing, and the
        // copilot may be a cloud model), and never as the user's own brief.
        var calendarContext = ""
        var lastCall = ""
        var previousIsPrivate = false
        if calendar.isConnected, let event = calendar.currentEvent() {
            meeting.apply(event)
            if UserDefaults.standard.bool(forKey: CalendarService.useDetailsKey) {
                calendarContext = CalendarService.inviteContext(for: event)
            }
            // "From your last call": open items from the previous meeting
            // with these people. Parrot's own notes, read locally.
            if let previous = previousMeeting(for: meeting, in: modelContext) {
                previousIsPrivate = !CloudGate.mayLeaveMac(previous)
                meeting.previousMeetingID = previous.id
                lastCall = LastCallBrief.context(
                    title: previous.title, date: previous.date,
                    items: LastCallBrief.openItems(summary: previous.summary, coaching: previous.coaching,
                                                   template: previous.reportTemplate))
            }
        }
        meeting.brief = nextCallBrief.nilIfEmpty

        // Set up audio capture. On failure, remove the just-inserted meeting —
        // otherwise it lingers as a ghost .recording row until the next launch's
        // orphan reconciliation flags it "interrupted".
        do {
            try await audioCaptureManager.startCapture()
        } catch {
            modelContext.delete(meeting)
            try? modelContext.save()
            throw error
        }
        meeting.systemAudioPath = audioCaptureManager.systemAudioURL?.path ?? ""
        meeting.micAudioPath = audioCaptureManager.micAudioURL?.path

        // Wire audio to transcription, tagged by stream (mic = Me, system = Them)
        audioCaptureManager.onAudioBuffer = { [weak self] buffer, source in
            self?.transcriptionEngine.appendAudio(buffer, source: source)
        }

        // Wire transcription output to storage and the live copilot
        transcriptionEngine.onSegment = { [weak self] result in
            Task { @MainActor in
                self?.lastVoiceAt = .now
                self?.addSegment(result)
                self?.nudges.add(line: NudgeDetector.Line(source: result.source, start: result.startTime,
                                                          end: result.endTime, text: result.text))
                self?.callAnalysisEngine.ingest(
                    text: result.text,
                    at: result.endTime,
                    source: result.source,
                    duration: result.endTime - result.startTime
                )
            }
        }

        // A Parakeet side that turned out to be another language mid-call:
        // its last stretch, re-done with Whisper, replaces what Parakeet wrote.
        transcriptionEngine.onReplace = { [weak self] source, range, results in
            Task { @MainActor in self?.replaceSegments(source: source, in: range, with: results) }
        }

        // Live speaker labels reach the copilot as names, not "Them".
        callAnalysisEngine.speakerNames = { [weak self] in
            guard let meeting = self?.currentMeeting else { return [:] }
            var names: [TimeInterval: String] = [:]
            for segment in meeting.segments {
                guard let label = segment.speakerLabel, label != "Me", label != "Them" else { continue }
                names[segment.endTime] = meeting.displayName(forSpeaker: label)
            }
            return names
        }

        // Start transcription and the copilot loop
        transcriptionEngine.forceLocal = meeting.onDeviceOnly
        transcriptionEngine.startTranscribing(meetingStartTime: .now)
        callAnalysisEngine.provider.resetUsage()  // this call's token meter starts at zero
        docMatcher.resetUsage()
        nudges.start(gauges: profile?.gauges ?? [])
        nudges.onShow = { [weak self] nudge in
            guard let self else { return }
            // The Copilot banner covers it when Parrot is in front and Copilot is showing.
            if !(NSApp.isActive && self.callAnalysisEngine.isActive) { NudgePillController.shared.show(nudge) }
        }
        NudgePillController.shared.onOpen = {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain && $0.isVisible }?.makeKeyAndOrderFront(nil)
        }
        callAnalysisEngine.onPassCompleted = { [weak self] pass in self?.nudges.add(pass: pass) }
        callAnalysisEngine.start(profile: profile, brief: nextCallBrief, calendarContext: calendarContext,
                                 previousCall: lastCall, previousCallIsPrivate: previousIsPrivate,
                                 forceLocal: meeting.onDeviceOnly)

        currentMeeting = meeting
        recordingStartTime = .now
        isRecording = true
        // The last call's "Call saved" sheet would cover this one; its
        // title and note can still be set on the meeting page.
        justFinished = nil
        lastVoiceAt = .now
        lastIdleReminderAt = nil
        lastMarked = nil
        registerMarkHotKey()
        muteHotKey.register(.muteMe) { [weak self] in
            Task { @MainActor in self?.toggleMute() }
        }

        // Experimental live speaker labels: re-diarize the call-so-far so
        // "Them" bubbles upgrade to stable Speaker N mid-call. Paced by
        // `liveSweepDelay`; the final post-call pass stays authoritative.
        liveAnchors = [:]
        liveSpeakerSuggestions = [:]
        if UserDefaults.standard.bool(forKey: "liveSpeakerLabels") {
            liveSweepTask = Task { [weak self] in
                while !Task.isCancelled {
                    let delay = Self.liveSweepDelay(power: .now)
                    try? await Task.sleep(for: .seconds(delay ?? 30))
                    // Re-check after the wait: the Mac may have heated up or
                    // gone to Low Power Mode meanwhile.
                    guard let self, Self.liveSweepDelay(power: .now) != nil else { continue }
                    await self.runLiveSweep()
                }
            }
        }

        // Start elapsed time timer
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.recordingStartTime else { return }
                self.elapsedTime = Date.now.timeIntervalSince(start)
                let clock = self.transcriptionEngine.speechClock()
                self.nudges.tick(now: clock.now, lastHeard: clock.lastHeard, paused: self.callAnalysisEngine.isPaused)
                if let voice = self.lastVoiceAt,
                   Self.idleReminderDue(now: .now, lastVoice: voice,
                                        lastReminder: self.lastIdleReminderAt, after: Self.idleReminderAfter) {
                    self.lastIdleReminderAt = .now
                    Self.postIdleReminder(silentFor: Date.now.timeIntervalSince(voice))
                }
            }
        }

        // The screen alongside the audio, when screen recording is on.
        beginScreenRecording(for: meeting)

        try modelContext.save()
    }

    // MARK: - Screen recording

    /// Follows the call from here on: starts the video when it's wanted (now,
    /// or once a camera is on), and picks it up again when the call window
    /// comes back. Runs beside the call, never in front of it: the audio and
    /// the live transcript don't wait for the screen.
    private func beginScreenRecording(for meeting: Meeting) {
        screenWatch?.cancel()
        screenWatch = nil
        screenState = .off
        screenError = nil
        screenMicGoneChecks = 0
        guard UserDefaults.standard.bool(forKey: ScreenRecorder.enabledKey) else { return }
        let when = ScreenRecorder.When(rawValue: UserDefaults.standard.string(forKey: ScreenRecorder.whenKey) ?? "") ?? .camera
        if when != .manual { screenState = when == .camera ? .waitingForCamera : .waitingForWindow }
        if when == .camera { NSLog("Parrot: \(CameraActivity.cameraCount()) camera(s) seen, screen recording follows them") }
        screenWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.canRecordScreen(of: meeting) else { return }
                await self.followScreen(of: meeting)
                try? await Task.sleep(for: .seconds(ScreenRecorder.pollSeconds))
            }
        }
    }

    private func canRecordScreen(of meeting: Meeting) -> Bool {
        isRecording && !isStopping && currentMeeting?.id == meeting.id
    }

    private func followScreen(of meeting: Meeting) async {
        switch screenState {
        case .off, .paused: break
        case .recording:
            // The call can end in a browser tab while its window stays open:
            // what that window shows next is none of this recording's business.
            // A few checks in a row, as calls drop the mic on a device switch.
            if let mic = MicActivity.snapshot(isRecording: true) {
                let gone = screenRecorder.callLetGo(micApps: CallDetector.relevantApps(mic, ignored: CallWatcher.ignoredApps))
                screenMicGoneChecks = gone ? screenMicGoneChecks + 1 : 0
            }
            if screenRecorder.windowClosed || screenMicGoneChecks >= 3 {
                screenMicGoneChecks = 0
                await screenInterrupted(byUser: false, meeting: meeting)
            }
        case .waitingForCamera:
            if CameraActivity.anyCameraInUse() { await captureScreen(of: meeting) }
        case .waitingForWindow:
            await captureScreen(of: meeting)
        }
    }

    /// One step at a time: starting, pausing, resuming and finishing each take
    /// a moment, and two at once could leave a capture running after the call.
    private func runScreenStep(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = screenStep
        let step = Task { @MainActor in
            await previous?.value
            await work()
        }
        screenStep = step
        return step
    }

    /// Starts the video, or goes on with the one this call already has. No call
    /// window yet: keeps looking. Anything else that fails (no permission)
    /// leaves an audio-only recording, and the button says so.
    private func captureScreen(of meeting: Meeting) async {
        let asked = screenState
        await runScreenStep { [weak self] in
            // A click while this waited its turn wins.
            guard let self, self.canRecordScreen(of: meeting), self.screenState == asked, asked != .recording else { return }
            let scope = ScreenRecorder.Scope(rawValue: UserDefaults.standard.string(forKey: ScreenRecorder.scopeKey) ?? "") ?? .callApp
            let callApps = CallDetector.relevantApps(MicActivity.snapshot(isRecording: true) ?? [], ignored: CallWatcher.ignoredApps)
            do {
                if self.screenRecorder.isRunning {
                    try await self.screenRecorder.resume(callApps: callApps)
                } else {
                    let timestamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
                    self.screenRecorder.onFirstFrame = { [weak self] offset in
                        Task { @MainActor in
                            // Saved now, not at the end: a crash keeps the video in step.
                            meeting.screenVideoOffset = offset
                            try? self?.modelContext?.save()
                        }
                    }
                    self.screenRecorder.onInterrupted = { [weak self] byUser in
                        Task { @MainActor in await self?.screenInterrupted(byUser: byUser, meeting: meeting) }
                    }
                    try await self.screenRecorder.start(
                        origin: self.audioCaptureManager.captureOrigin, callApps: callApps, scope: scope,
                        in: AudioCaptureManager.storageDirectory(), timestamp: timestamp)
                    meeting.screenVideoPath = self.screenRecorder.outputURL?.path
                }
                self.saveScreenPauses(to: meeting)
                self.screenState = .recording
                self.screenError = nil
                NSLog("Parrot: recording \(self.screenRecorder.capturedDescription)")
            } catch ScreenRecorderError.noCallWindow {
                self.screenState = .waitingForWindow
                self.screenError = nil
            } catch {
                self.screenState = self.screenRecorder.isRunning ? .paused : .off
                self.screenError = error.localizedDescription
                NSLog("Parrot: screen recording unavailable, audio only: \(error.localizedDescription)")
            }
        }.value
    }

    /// The call window closed or macOS stopped the capture: go back to waiting
    /// for the window. Stopped by hand from macOS's own menu: stay stopped.
    private func screenInterrupted(byUser: Bool, meeting: Meeting) async {
        await runScreenStep { [weak self] in
            guard let self, self.canRecordScreen(of: meeting), self.screenState == .recording else { return }
            await self.screenRecorder.pause()
            self.saveScreenPauses(to: meeting)
            self.screenState = byUser ? .paused : .waitingForWindow
        }.value
    }

    /// The Record screen button (live screen, menu bar): start now, pause, or
    /// resume. Once pressed, the camera rule stops acting for this call.
    func toggleScreenRecording() async {
        guard !screenBusy, let meeting = currentMeeting, canRecordScreen(of: meeting) else { return }
        screenBusy = true
        defer { screenBusy = false }
        switch screenState {
        case .off, .waitingForCamera, .paused:
            await captureScreen(of: meeting)
        case .waitingForWindow:
            // Looking for the call window: a click calls it off.
            await runScreenStep { [weak self] in
                guard let self, self.screenState == .waitingForWindow else { return }
                self.screenState = self.screenRecorder.isRunning ? .paused : .off
            }.value
        case .recording:
            await runScreenStep { [weak self] in
                guard let self, self.screenState == .recording else { return }
                await self.screenRecorder.pause()
                self.saveScreenPauses(to: meeting)
                self.screenState = .paused
            }.value
        }
    }

    private func saveScreenPauses(to meeting: Meeting) {
        meeting.screenPauseRanges = screenRecorder.pauseRanges.isEmpty ? nil : screenRecorder.pauseRanges
        try? modelContext?.save()
    }

    /// Finishes the video after the audio is safely closed. Waits a few seconds
    /// at most: a stuck screen capture must not hold up the transcript, and
    /// the step carries on and saves by itself.
    private func finishScreenRecording(into meeting: Meeting?) async {
        var done = false
        _ = runScreenStep { [weak self] in
            defer { done = true }
            guard let self else { return }
            self.screenState = .off
            self.screenError = nil
            guard let meeting, self.screenRecorder.isRunning else { return }
            let url = await self.screenRecorder.stop()
            meeting.screenVideoPath = url?.path
            meeting.screenVideoOffset = url == nil ? nil : self.screenRecorder.startOffset
            meeting.screenPauseRanges = url == nil || self.screenRecorder.pauseRanges.isEmpty ? nil : self.screenRecorder.pauseRanges
            try? self.modelContext?.save()
        }
        let deadline = Date.now.addingTimeInterval(8)
        while !done, Date.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func stopRecording() async {
        guard isRecording, !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        screenWatch?.cancel()
        screenWatch = nil

        timer?.invalidate()
        timer = nil
        NudgePillController.shared.hide()
        markHotKey.unregister()
        muteHotKey.unregister()
        // A "Still recording?" left in Notification Center is stale once stopped.
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.idleReminderID])
        liveSweepTask?.cancel()
        liveSweepTask = nil

        // Stop the copilot (its ingest no-ops once inactive), then capture — so
        // the transcription buffers stop growing and the drain below terminates.
        // Capture stops first also so both .caf files are finalized before the
        // diarization task can read them.
        callAnalysisEngine.stop()
        await audioCaptureManager.stopCapture()
        await finishScreenRecording(into: currentMeeting)

        // Drain the transcription backlog so the call's final words land before
        // the transcript is assembled for the summary/coaching reports.
        await transcriptionEngine.stopTranscribing()
        // onSegment persists segments via Task { @MainActor } hops; yield once so
        // the last enqueued addSegment jobs run before we read segments back.
        await Task.yield()

        // Update meeting
        if let meeting = currentMeeting {
            meeting.duration = elapsedTime
            meeting.status = .processing
            let tone = nudges.stop()
            meeting.nudges = tone.nudges
            meeting.moodTimeline = tone.timeline

            // Persist the copilot's insights so they survive into the meeting report.
            // Same SwiftData rule as addSegment: insert before setting the relationship.
            // Excerpt cards are the fast path's bridge, not model insights;
            // the report keeps Haiku's cards only.
            for insight in callAnalysisEngine.insights where insight.kindKey != Insight.docExcerptKind {
                let stored = CallInsight(from: insight)
                modelContext?.insert(stored)
                stored.meeting = meeting
            }
            try? modelContext?.save()

            // Post-processing chain, strictly sequential: polish rebuilds the
            // transcript (optional, best-effort), diarization refines labels on
            // whatever transcript survived, and the report is generated from
            // the FINAL text — never from a transcript that's about to change.
            let meetingRef = meeting
            // This call's live identities go with it: the next recording may
            // start (and fill liveAnchors) before this chain reaches diarization.
            let anchors = liveAnchors
            liveAnchors = [:]
            // Read now: the next call resets it.
            let micHeardSpeakers = transcriptionEngine.micHearsSpeakers
            chainsInFlight += 1
            Task {
                // A private meeting's report and after-call actions stay on
                // this Mac; a call recording meanwhile is unaffected.
                await CloudGate.$scopeLocal.withValue(meetingRef.onDeviceOnly) {
                    await self.runPostCallChain(meetingRef, anchors: anchors, micHeardSpeakers: micHeardSpeakers)
                }
            }
            justFinished = meeting
        }

        isRecording = false
        elapsedTime = 0
        recordingStartTime = nil
        AppUpdater.shared.becameIdle()
    }

    private func runPostCallChain(_ meetingRef: Meeting, anchors: [String: [Float]], micHeardSpeakers: Bool) async {
        defer {
            chainsInFlight -= 1
            AppUpdater.shared.becameIdle()
        }
        let polishSeconds = await polishTranscript(meeting: meetingRef, micHeardSpeakers: micHeardSpeakers)
        await postProcess(meeting: meetingRef, anchors: anchors)
        if callAnalysisEngine.isEnabled, callAnalysisEngine.provider.isConfigured {
            await generateSummary(meeting: meetingRef)
            await writeAbout(meetingRef)
        }
        // Last in the chain so the meter has seen the summary/coaching/about calls too.
        writeAIUsage(meeting: meetingRef, polishSeconds: polishSeconds)
        meetingRef.status = .done
        try? modelContext?.save()
        await meetingFinished(meetingRef)
    }

    // MARK: - File Import

    /// Unique per call: named by the second, two quick imports clashed and the
    /// second copy failed.
    nonisolated static func importDestination(ext: String) -> URL {
        AudioCaptureManager.storageDirectory()
            .appendingPathComponent("import_\(UUID().uuidString).\(ext)")
    }

    /// Import an existing audio file as a new meeting: copy it into app storage,
    /// transcribe the whole file on-device, then run the same diarization + report
    /// chain a live recording gets. Returns the created meeting (already inserted,
    /// status `.processing`) so the caller can select it; nil if it couldn't start.
    @discardableResult
    func importAudioFile(from pickedURL: URL, modelContext: ModelContext) -> Meeting? {
        self.modelContext = modelContext
        guard canImport else { return nil }

        // A user-picked file lives outside the sandbox — open the scope to copy it.
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }

        let name = pickedURL.deletingPathExtension().lastPathComponent
        let ext = pickedURL.pathExtension.isEmpty ? "m4a" : pickedURL.pathExtension
        // Copy in, so playback and diarization survive the original moving/deleting.
        let dest = Self.importDestination(ext: ext)
        do {
            try FileManager.default.copyItem(at: pickedURL, to: dest)
        } catch {
            NSLog("Parrot: import copy failed — \(error.localizedDescription)")
            return nil
        }

        // Land under the file's own date, so a recording from last week reads as
        // last week rather than "now".
        let fileDate = (try? pickedURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .now

        let meeting = Meeting(title: name, date: fileDate, systemAudioPath: dest.path)
        meeting.importedAt = .now
        meeting.status = .processing
        let profile = profileStore.activeProfile
        meeting.profile = profile
        meeting.profileSnapshotData = profile.flatMap { try? JSONEncoder().encode($0.kinds) }
        meeting.onDeviceOnly = UserDefaults.standard.bool(forKey: CloudGate.globalKey)
            || profile?.onDeviceOnly == true
        modelContext.insert(meeting)
        try? modelContext.save()

        startImport(of: meeting, audioURL: dest)
        return meeting
    }

    private func startImport(of meeting: Meeting, audioURL: URL) {
        importProgress = ImportProgress(fileName: meeting.title, phase: .transcribing)
        Task { await runImport(meeting: meeting, audioURL: audioURL) }
    }

    /// An imported file with no transcript, whose audio is still in app storage.
    func canTranscribeAgain(_ meeting: Meeting) -> Bool {
        meeting.importedAt != nil && meeting.segments.isEmpty
            && !meeting.systemAudioPath.isEmpty
            && FileManager.default.fileExists(atPath: meeting.systemAudioPath)
    }

    /// Transcribe Again on an import that failed or was cut short: the whole
    /// file from the start, on-device like the first time.
    func transcribeAgain(_ meeting: Meeting) {
        guard canImport, canTranscribeAgain(meeting) else { return }
        meeting.status = .processing
        meeting.errorMessage = nil
        try? modelContext?.save()
        startImport(of: meeting, audioURL: URL(fileURLWithPath: meeting.systemAudioPath))
    }

    /// Starts the next import the last session left unfinished, if WhisperKit
    /// is free. Looked up by id: it may have been deleted while it waited.
    func resumeInterruptedImport() {
        while canImport, !interruptedImports.isEmpty {
            let id = interruptedImports.removeFirst()
            guard let meeting = try? modelContext?.fetch(
                FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })).first else { continue }
            transcribeAgain(meeting)
        }
    }

    private func runImport(meeting: Meeting, audioURL: URL) async {
        await CloudGate.$scopeLocal.withValue(meeting.onDeviceOnly) {
            await self.runImportWork(meeting: meeting, audioURL: audioURL)
        }
    }

    private func runImportWork(meeting: Meeting, audioURL: URL) async {
        defer {
            importProgress = nil
            AppUpdater.shared.becameIdle()
        }

        // 1. Whole-file, on-device transcription. Every segment is "Them" (one
        //    mixed track, no mic channel to tag "Me"); diarization splits it below.
        do {
            let results = try await transcriptionEngine.transcribeFile(url: audioURL)
            guard !results.isEmpty else {
                meeting.status = .failed
                meeting.errorMessage = "No speech found in this file."
                try? modelContext?.save()
                return
            }
            for result in results {
                let segment = TranscriptSegment(
                    startTime: result.startTime, endTime: result.endTime,
                    text: result.text, speakerLabel: result.source.label,
                    confidence: result.confidence)
                modelContext?.insert(segment)
                segment.meeting = meeting
            }
            // Real audio length (trailing silence included) for stats/cost.
            if let file = try? AVAudioFile(forReading: audioURL) {
                meeting.duration = Double(file.length) / file.fileFormat.sampleRate
            } else {
                meeting.duration = results.last?.endTime ?? 0
            }
            try? modelContext?.save()
        } catch {
            NSLog("Parrot: import transcription failed, \(error)")
            meeting.status = .failed
            // The raw error is a CoreAudio code ("ExtAudioFileRead -50"): no use
            // to the person looking at it. The log keeps it.
            meeting.errorMessage = "Parrot couldn't read this audio file. Check it plays in QuickTime, then save it again as M4A or WAV and import that."
            try? modelContext?.save()
            return
        }

        // 2. Same post-call chain as a recording: diarization refines the speaker
        //    labels and flips status to .done; the summary runs when the copilot
        //    is configured. Coaching is skipped — no "Me" channel to measure.
        importProgress?.phase = .analyzing
        await postProcess(meeting: meeting)
        if callAnalysisEngine.isEnabled, callAnalysisEngine.provider.isConfigured {
            callAnalysisEngine.provider.resetUsage()
            await generateSummary(meeting: meeting, includeCoaching: false)
            await writeAbout(meeting)  // the file's name stays its title
        }
        writeAIUsage(meeting: meeting, polishSeconds: 0, backendOverride: .local)
        meeting.status = .done
        try? modelContext?.save()
        await meetingFinished(meeting)
    }

    // MARK: - Deletion

    /// Deletes a meeting and its audio files. The only removal path in the app —
    /// without it storage grows forever. Refuses the active recording.
    func delete(_ meeting: Meeting) {
        guard !(isRecording && meeting.id == currentMeeting?.id) else { return }
        // Retention deletes without the UI asking: let it drop the selection
        // first, or the detail view would read a deleted model and crash.
        NotificationCenter.default.post(name: .parrotMeetingWillDelete, object: meeting.id)
        for path in [meeting.systemAudioPath.nilIfEmpty, meeting.micAudioPath?.nilIfEmpty,
                     meeting.screenVideoPath?.nilIfEmpty].compactMap({ $0 }) {
            try? FileManager.default.removeItem(atPath: path)
        }
        if currentMeeting?.id == meeting.id { currentMeeting = nil }
        memory.remove(meetingID: meeting.id)
        modelContext?.delete(meeting)
        try? modelContext?.save()
    }

    // MARK: - Segment Storage

    /// Due once `after` has passed since the last line AND since the last
    /// reminder: every 15 minutes of continued silence, never in a live call.
    nonisolated static func idleReminderDue(now: Date, lastVoice: Date, lastReminder: Date?,
                                            after: TimeInterval) -> Bool {
        now.timeIntervalSince(max(lastVoice, lastReminder ?? .distantPast)) >= after
    }

    nonisolated static func idleReminderBody(silentFor seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        return "Nobody has spoken for \(minutes <= 1 ? "a minute" : "\(minutes) minutes"). Parrot is still recording."
    }

    /// A notification (it replaces the previous one, so they never pile up)
    /// plus one dock bounce. macOS asks for notification permission the first
    /// time this fires, not before; declining leaves just the bounce.
    private static func postIdleReminder(silentFor seconds: TimeInterval) {
        NSLog("Parrot: idle reminder, no speech for \(Int(seconds)) s")
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = "Still recording?"
        content.body = idleReminderBody(silentFor: seconds)
        content.sound = .default
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    NSLog("Parrot: idle reminder shown as dock bounce only, notifications are off")
                    return
                }
                try await center.add(UNNotificationRequest(identifier: idleReminderID, content: content, trigger: nil))
            } catch {
                NSLog("Parrot: idle reminder notification failed, \(error.localizedDescription)")
            }
        }
    }

    /// A rewind: one side's lines in `range` came from the wrong model.
    private func replaceSegments(source: AudioSource, in range: ClosedRange<TimeInterval>,
                                 with results: [TranscriptionEngine.TranscriptionResult]) {
        guard let modelContext, let meeting = currentMeeting else { return }
        let ids = Set(meeting.segmentIDs(label: source.label, in: range))
        for segment in meeting.segments where ids.contains(segment.id) { modelContext.delete(segment) }
        results.forEach(addSegment)
        try? modelContext.save()
    }

    private func addSegment(_ result: TranscriptionEngine.TranscriptionResult) {
        // Use the live meeting object directly. The previous code looked the
        // meeting up via model(for: meetingID) where meetingID was captured before
        // the context was saved — i.e. a TEMPORARY identifier that goes stale after
        // save. Resolving that stale id returned a malformed object and assigning it
        // to segment.meeting tripped a SwiftData assertion (crash). currentMeeting
        // is the same registered instance in the same context, set before any
        // segment can arrive.
        guard let modelContext, let meeting = currentMeeting else { return }

        // Speaker bleed: without headphones the mic hears the speakers, the
        // AEC attenuates but can't always erase it, and the residual decodes —
        // the same sentence then lands twice, "Them" from system audio and
        // "Me" from the mic (and inflates diarization/talk-ratio). The system
        // copy is authoritative for anything both streams heard, so a Me
        // segment that near-duplicates an other-side segment close by is echo,
        // whichever order they decoded in. (Surfaced by the speakers-playback
        // live test 2026-08-01; previously masked by the glossary decode bug.)
        let incoming: BleedLine = (result.startTime, result.endTime, result.text)
        let hearsSpeakers = transcriptionEngine.micHearsSpeakers
        if result.source == .me,
           meeting.segments.contains(where: {
               Self.isBleed(me: incoming, other: ($0.startTime, $0.endTime, $0.text), otherLabel: $0.speakerLabel,
                            micHearsSpeakers: hearsSpeakers) }) {
            return
        }
        // Echo and my own words in one line: cut the echo (see strippingEcho).
        var text = result.text
        if result.source == .me, hearsSpeakers,
           let kept = Self.strippingEcho(me: incoming, others: meeting.segments.map {
               (($0.startTime, $0.endTime, $0.text), $0.speakerLabel) }) {
            guard !kept.isEmpty else { return }
            text = kept
        }
        if result.source == .them {
            for stored in meeting.segments where stored.speakerLabel == AudioSource.me.label {
                let me: BleedLine = (stored.startTime, stored.endTime, stored.text)
                if Self.isBleed(me: me, other: incoming, otherLabel: result.source.label,
                                micHearsSpeakers: hearsSpeakers) {
                    modelContext.delete(stored)
                } else if hearsSpeakers, let kept = Self.strippingEcho(me: me, others: [(incoming, result.source.label)]) {
                    if kept.isEmpty { modelContext.delete(stored) } else { stored.text = kept }
                }
            }
        }

        let segment = TranscriptSegment(
            startTime: result.startTime,
            endTime: result.endTime,
            text: text,
            speakerLabel: result.source.label,
            confidence: result.confidence
        )

        modelContext.insert(segment)
        segment.meeting = meeting
        try? modelContext.save()
    }

    typealias BleedLine = (start: TimeInterval, end: TimeInterval, text: String)

    /// A Me line that near-duplicates an other-side line close by is bleed.
    /// The other side is anything but Me: from 45 s in, live sweeps relabel
    /// "Them" to "Speaker N", so matching on "Them" let late echoes through.
    /// Close by: both start within 2.5 s, or the mic decoded only a piece of a
    /// longer line, so the Me line sits inside it. That needs 3+ words: short
    /// replies ("Okay", "Tabii") are what people say while the other side
    /// talks. A plain overlap test, without these limits, dropped real Me
    /// lines on the owner's store (a long Me line around a short "Okay. So").
    /// A 1-2 word line also needs `micHearsSpeakers` (this call's echo gate
    /// has skipped a Me clip): on headphones my "Okay." opens their "Okay,
    /// so..." all the time, and text alone can't tell it from echo. Replayed
    /// over the owner's store, that kept 74 real replies on headphone calls
    /// and still caught 44 of 47 echoes on speaker calls.
    /// ponytail: a short echo before the gate's first skip (10 s+ in) stays.
    nonisolated static func isBleed(me: BleedLine, other: BleedLine, otherLabel: String?, micHearsSpeakers: Bool) -> Bool {
        guard otherLabel != AudioSource.me.label else { return false }
        let startsTogether = abs(me.start - other.start) <= 2.5
        let inside = me.start >= other.start - 0.5 && me.end <= other.end + 0.5
        guard startsTogether || inside, isEchoDuplicate(other.text, me.text) else { return false }
        return echoTokens(me.text).count >= 3 || (startsTogether && micHearsSpeakers)
    }

    /// Near-verbatim match for the echo-dedup above: Whisper decodes the bleed
    /// with small variances ("I am" vs "I'm"), so exact equality is too strict.
    /// High token overlap + the tight time window keeps a human genuinely
    /// echoing the other side (rare inside 2.5s) from being eaten.
    /// Scored against the Me line's own words: echo must explain most of mine.
    /// Scoring against the shorter line let their "Evet." delete a whole Me
    /// line that contained "evet" (44 real lines on headphone calls in the
    /// owner's store). A Me line that's a piece of their longer line still drops.
    /// ponytail: a Me echo that spans two of their lines (the system side split
    /// the sentence) passes here; the echo gate drops those first (11 of 12
    /// on the owner's speaker calls).
    nonisolated static func isEchoDuplicate(_ other: String, _ me: String) -> Bool {
        let theirs = echoTokens(other), mine = echoTokens(me)
        guard !theirs.isEmpty, !mine.isEmpty else { return false }
        let exact = mine.intersection(theirs).count
        // Misheard words only help a long line that's already mostly the same
        // words. Short replies reuse the other side's words with a new ending
        // ("görüyor musun?" "Görüyorum."), and counting those deleted real
        // answers when replayed over the owner's store.
        let misheard = mine.count >= 4 && Double(exact) / Double(mine.count) >= 0.6
            ? mine.subtracting(theirs).filter { word in theirs.contains { isEchoWord(word, $0) } }.count
            : 0
        return Double(exact + misheard) / Double(mine.count) >= 0.8
    }

    /// Whether two words are the same word heard twice. The echo canceller
    /// leaves a muffled copy, so the decoder mishears letters, not meaning:
    /// "wörtlich" comes back as "wirklich", "ausdrucken" as "ausgucken".
    nonisolated static func isEchoWord(_ a: String, _ b: String) -> Bool {
        // Short words differ in meaning, not hearing: das/was, ist/isst, kann/dann.
        guard a.count >= 5, b.count >= 5 else { return false }
        // Letters added + removed (a swap counts 2), against both lengths:
        // wörtlich/wirklich 4 of 16, ausdrucken/ausgucken 3 of 19.
        return Double(Array(a).difference(from: Array(b)).count) <= Double(a.count + b.count) / 4
    }

    private nonisolated static func echoTokens(_ s: String) -> Set<String> {
        Set(s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 })
    }

    /// Words in a row a Me line must share with theirs to count as echo.
    nonisolated static let echoRunWords = 4

    /// One Me line can hold my words and an echo of theirs: I talk over the
    /// end of their sentence and the mic clip decodes as one line, which
    /// isBleed keeps whole. So cut the echoed part: 4+ words in a row that an
    /// overlapping other-side line also says, at about the same moment
    /// (placed by word position, 2 s apart at most). Returns the rest, ""
    /// when the whole line was echo, nil when nothing matched.
    /// Only on calls where the echo gate has fired: text alone can't tell an
    /// echo from two people saying the same thing. Ungated, replayed over the
    /// owner's store, it cut 7 real replies on headphone calls ("Thank you so
    /// much" from both at the end, a number repeated back); gated, 0 there and
    /// 15 echoes on speaker calls.
    /// ponytail: exact words only, so a misheard echo word ends the run and
    /// stays ("FBA rule" for "ACMI renewal"), as does a lone word between two
    /// cut runs.
    nonisolated static func strippingEcho(me: BleedLine, others: [(line: BleedLine, label: String?)]) -> String? {
        let words = me.text.split(whereSeparator: \.isWhitespace)
        let keys = words.map(echoKey)
        let real = keys.indices.filter { !keys[$0].isEmpty }  // skips "—" and the like
        let mine = real.map { keys[$0] }
        func at(_ line: BleedLine, word k: Int, of count: Int) -> TimeInterval {
            line.start + (Double(k) + 0.5) / Double(count) * (line.end - line.start)
        }
        var cut = Set<Int>()
        for (other, label) in others where label != AudioSource.me.label
            && other.start < me.end + 0.5 && other.end > me.start - 0.5 {
            let theirs = other.text.split(whereSeparator: \.isWhitespace).map(echoKey).filter { !$0.isEmpty }
            // run[i + 1][j + 1]: words in a row that end at my i-th and their j-th.
            var run = Array(repeating: Array(repeating: 0, count: theirs.count + 2), count: mine.count + 2)
            for i in mine.indices {
                for j in theirs.indices where mine[i] == theirs[j] { run[i + 1][j + 1] = run[i][j] + 1 }
            }
            for i in mine.indices {
                for j in theirs.indices {
                    let n = run[i + 1][j + 1]
                    // Judge each run once, where it ends.
                    guard n >= echoRunWords, run[i + 2][j + 2] == 0 else { continue }
                    let (a, b) = (i + 1 - n, j + 1 - n)
                    guard abs(at(me, word: a, of: mine.count) - at(other, word: b, of: theirs.count)) <= 2 else { continue }
                    cut.formUnion(real[a...i])
                }
            }
        }
        guard !cut.isEmpty else { return nil }
        let left = words.indices.filter { !cut.contains($0) }
        guard left.contains(where: { !keys[$0].isEmpty }) else { return "" }
        return left.map { String(words[$0]) }.joined(separator: " ")
    }

    /// The live dedupe over a whole transcript at once, for the post-call
    /// polish: drop Me lines that are bleed, cut echoed runs from the rest.
    /// Only called once the call's echo gate has fired, so short lines count.
    nonisolated static func dedupedEcho(_ lines: [TranscriptPolisher.PolishedSegment]) -> [TranscriptPolisher.PolishedSegment] {
        let others = lines.filter { $0.speaker != AudioSource.me.label }
            .map { (line: BleedLine(($0.start, $0.end, $0.text)), label: Optional($0.speaker)) }
        return lines.compactMap { s in
            guard s.speaker == AudioSource.me.label else { return s }
            let me: BleedLine = (s.start, s.end, s.text)
            if others.contains(where: { isBleed(me: me, other: $0.line, otherLabel: $0.label, micHearsSpeakers: true) }) {
                return nil
            }
            guard let kept = strippingEcho(me: me, others: others) else { return s }
            return kept.isEmpty ? nil : .init(text: kept, start: s.start, end: s.end, speaker: s.speaker)
        }
    }

    private nonisolated static func echoKey(_ word: Substring) -> String {
        String(String.UnicodeScalarView(word.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    // MARK: - Post-Call Summary

    /// The Report tab's Write report (#107): the report for a saved meeting
    /// that has none, because the Assistant was off or its AI failed then.
    /// Explicit, so it runs even with the Assistant off; private meetings stay
    /// on this Mac, as the follow-up email does.
    func writeReport(_ meeting: Meeting) async throws {
        guard !meeting.segments.isEmpty else {
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "This meeting has no transcript."])
        }
        guard callAnalysisEngine.provider.isConfigured else {
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "Set up the Assistant's AI in Settings first."])
        }
        // Restart now waits for it, like the report after a call.
        chainsInFlight += 1
        defer {
            chainsInFlight -= 1
            AppUpdater.shared.becameIdle()
        }
        let error = await CloudGate.$scopeLocal.withValue(!CloudGate.mayLeaveMac(meeting) || CloudGate.forcesLocal) {
            await generateSummary(meeting: meeting, includeCoaching: meeting.importedAt == nil)
        }
        if meeting.summary == nil, meeting.coaching == nil, let error { throw error }
        ExportFolder.refreshIfSaved(meeting)
    }

    /// `includeCoaching` is false for imported files: a single mixed track has no
    /// "Me" channel, so talk-ratio/coaching would be measured against 0% and read
    /// as broken. The summary itself works fine from any transcript.
    /// Best-effort; returns the first failure for Write report to show.
    @discardableResult
    private func generateSummary(meeting: Meeting, includeCoaching: Bool = true) async -> Error? {
        let segments = meeting.sortedSegments
        guard !segments.isEmpty else { return nil }
        var firstError: Error?

        let transcript = meeting.promptTranscript
        let insightTitles = meeting.sortedInsights.map { "\($0.style.label): \($0.title)" }
        let instructions = meeting.profile?.tone ?? (UserDefaults.standard.string(forKey: "copilotInstructions") ?? "")
        let counterpart = meeting.profile?.counterpart ?? "the other person"
        // Snapshot the template, so the report still renders (and its
        // commitments still count) after the profile changes.
        let template = meeting.profile?.reportTemplate ?? .standard
        meeting.reportTemplateData = template.isStandard ? nil : try? JSONEncoder().encode(template)

        do {
            let summary = try await callAnalysisEngine.provider.summarize(
                transcript: transcript,
                insightTitles: insightTitles,
                bookmarks: meeting.bookmarks.map(\.promptLine),
                instructions: instructions,
                counterpart: counterpart,
                template: template
            )
            meeting.summary = summary
            try? modelContext?.save()
        } catch {
            // Best-effort: the transcript and insights are already saved.
            firstError = error
        }

        // A template can turn coaching off: one call fewer, faster and cheaper.
        guard includeCoaching, template.coachingEnabled else { return firstError }

        // Coaching + follow-ups report, with the user's real talk balance
        // (seconds of speech, the same number the live gauge and timeline show).
        let talkPercentMe = meeting.talkPercentMe ?? 0
        do {
            let coaching = try await callAnalysisEngine.provider.coachingReport(
                transcript: transcript,
                talkPercentMe: talkPercentMe,
                instructions: instructions,
                counterpart: counterpart,
                template: template
            )
            meeting.coaching = coaching
            try? modelContext?.save()
        } catch {
            // Best-effort.
            firstError = firstError ?? error
        }
        return firstError
    }

    // MARK: - Title and About

    /// One small request to the reports brain, on whatever privacy path the
    /// caller set up: the call's title and "About this call". The title only
    /// replaces Parrot's "Meeting <date>" one (or a blank one): a title the
    /// user typed or the calendar gave stays. Best-effort; returns what the
    /// AI said (the --about-test harness prints a title it didn't apply).
    @discardableResult
    func writeAbout(_ meeting: Meeting) async -> (title: String, about: String)? {
        aboutTried.insert(meeting.id)
        let names = meeting.otherSpeakerLabels.compactMap { meeting.speakerNames[$0] }
            + meeting.attendees.map(\.displayName)
        let user = CallAbout.userContent(report: meeting.summary, transcript: meeting.promptTranscript,
                                         names: Array(Set(names)).sorted())
        do {
            let answer = try await callAnalysisEngine.provider.complete(
                system: CallAbout.systemPrompt, user: user, maxTokens: 300)
            guard let result = CallAbout.parse(answer), !meeting.isDeleted else { return nil }
            if !result.about.isEmpty { meeting.about = result.about }
            if !result.title.isEmpty, meeting.hasDefaultTitle { meeting.title = result.title }
            try? modelContext?.save()
            ExportFolder.refreshIfSaved(meeting)
            return result
        } catch {
            NSLog("Parrot: about skipped, \(error.localizedDescription)")
            return nil
        }
    }

    /// A finished meeting with a report but no About (recorded before it
    /// existed, or its first try failed) gets one when opened: once per
    /// launch, same rules as after a call (Assistant on and set up, private
    /// meetings on this Mac), never during a recording.
    // ponytail: these tokens aren't added to the meeting's cost row, same as
    // Write report and Rewrite.
    func writeAboutIfMissing(_ meeting: Meeting) async {
        guard meeting.status == .done, meeting.about.isEmpty, meeting.summary != nil,
              !isRecording, !aboutTried.contains(meeting.id),
              callAnalysisEngine.isEnabled, callAnalysisEngine.provider.isConfigured else { return }
        await CloudGate.$scopeLocal.withValue(!CloudGate.mayLeaveMac(meeting) || CloudGate.forcesLocal) {
            await writeAbout(meeting)
        }
    }

    // MARK: - Post-call polish

    /// Re-transcribe the saved audio through Groq's large model and replace the
    /// live transcript with the cleaner one. Opt-in, best-effort: any failure
    /// leaves the live transcript untouched.
    /// Returns the seconds of audio billed (all tracks summed) for cost tracking,
    /// 0 when polish didn't run.
    /// On speakers the re-decode hears the echo again, so it gets the live
    /// echo handling: the echo gate per Me line (inside `polish`), then the
    /// text dedupe. Only when the mic hears the speakers (`micHeardSpeakers`
    /// is the live call's echo gate): today's isBleed also matches real
    /// lines on headphone calls, and polish has been lossless there.
    /// Under half the live transcript's words: keep the live one.
    nonisolated static func polishLostWords(live: Int, polished: Int) -> Bool {
        polished * 2 < live
    }

    @discardableResult
    private func polishTranscript(meeting: Meeting, micHeardSpeakers: Bool) async -> Double {
        guard UserDefaults.standard.bool(forKey: "polishAfterCall"), let modelContext else { return 0 }
        let onDevice = UserDefaults.standard.bool(forKey: TranscriptPolisher.onDeviceKey)
        let timeline: ([Float]) async -> [Float]? = { [transcriptionEngine] in
            await transcriptionEngine.speechTimeline(samples: $0)
        }

        do {
            let polished: (segments: [TranscriptPolisher.PolishedSegment], micHearsSpeakers: Bool)
            if onDevice {
                // The import path: whole track, Whisper's own timestamps, nothing leaves the Mac.
                polished = try await TranscriptPolisher.polish(
                    systemPath: meeting.systemAudioPath.nilIfEmpty,
                    micPath: meeting.micAudioPath?.nilIfEmpty,
                    timeline: timeline
                ) { [transcriptionEngine] _, url in
                    try await transcriptionEngine.transcribeFile(url: url).map { ($0.text, $0.startTime, $0.endTime) }
                }
            } else {
                guard !meeting.onDeviceOnly, !CloudGate.forcesLocal,
                      let key = APIKeyStore.load(account: TranscriptionBackend.groq.keychainAccount!),
                      !key.isEmpty else { return 0 }
                let setting = UserDefaults.standard.string(forKey: "transcriptionLanguage")
                polished = try await TranscriptPolisher.polish(
                    systemPath: meeting.systemAudioPath.nilIfEmpty,
                    micPath: meeting.micAudioPath?.nilIfEmpty,
                    language: (setting == nil || setting == "auto") ? nil : setting,
                    apiKey: key,
                    timeline: timeline
                )
            }
            guard !polished.segments.isEmpty else { return 0 }
            // A pass that lost most of the words (a tiny model, the wrong
            // language) must not replace a good live transcript.
            let words = { (texts: [String]) in texts.reduce(0) { $0 + $1.split(separator: " ").count } }
            let liveWords = words(meeting.segments.map(\.text))
            guard !Self.polishLostWords(live: liveWords, polished: words(polished.segments.map(\.text))) else {
                NSLog("Parrot: polish kept the live transcript, the new pass lost most of the words")
                return 0
            }
            let lines = micHeardSpeakers || polished.micHearsSpeakers
                ? Self.dedupedEcho(polished.segments) : polished.segments

            for old in meeting.segments {
                modelContext.delete(old)
            }
            for s in lines {
                let segment = TranscriptSegment(
                    startTime: s.start, endTime: s.end,
                    text: s.text, speakerLabel: s.speaker, confidence: nil)
                modelContext.insert(segment)
                segment.meeting = meeting
            }
            try? modelContext.save()
            NSLog("Parrot: transcript polished — \(lines.count) segments, \(polished.segments.count - lines.count) echo lines dropped by text")
            // Billed audio ≈ call duration per re-transcribed track; on this Mac it's free.
            guard !onDevice else { return 0 }
            let tracks = [meeting.systemAudioPath.nilIfEmpty, meeting.micAudioPath?.nilIfEmpty]
                .compactMap { $0 }.count
            return meeting.duration * Double(tracks)
        } catch {
            NSLog("Parrot: polish failed, keeping live transcript — \(error.localizedDescription)")
            return 0
        }
    }

    // MARK: - AI usage snapshot

    /// Freezes this call's AI usage (copilot tokens + transcription/polish audio
    /// seconds) onto the meeting so the detail view can show what it cost.
    private func writeAIUsage(meeting: Meeting, polishSeconds: Double,
                              backendOverride: TranscriptionBackend? = nil) {
        var usage = AIUsage()
        // ponytail: reads the copilot provider/model at stop time, same accepted
        // mid-call-switch edge as the transcription backend below.
        if let switching = callAnalysisEngine.provider as? SwitchingAnalysisProvider {
            let live = switching.liveUsage
            usage.copilotModel = live.model
            usage.copilotProvider = live.provider
            usage.copilot = live.totals
            // Second bucket only when reports ran on a different backend.
            if let reports = switching.reportsUsage {
                usage.reportsModel = reports.model
                usage.reportsProvider = reports.provider
                usage.reports = reports.totals
            }
        } else {
            usage.copilotModel = CopilotProviderKind.activeModelName
            usage.copilotProvider = CopilotProviderKind.selected.rawValue
            usage.copilot = callAnalysisEngine.provider.usageTotals
        }
        let docTotals = docMatcher.usageTotals
        if docTotals.calls > 0 {
            usage.docAnswerModel = JevDocMatcher.model
            usage.docAnswers = docTotals
        }
        // ponytail: reads the backend setting at stop time; a mid-call engine
        // switch or cloud→local fallback mislabels one estimated row. Import
        // passes an override since it's always on-device regardless of the setting.
        usage.transcriptionBackend = (backendOverride ?? TranscriptionBackend.selected).rawValue
        usage.transcriptionSeconds = meeting.duration
        usage.transcriptionTracks = meeting.micAudioPath?.nilIfEmpty != nil ? 2 : 1
        // Same stop-time read as the backend above: auto-detect = Deepgram "multi".
        let language = UserDefaults.standard.string(forKey: "transcriptionLanguage")
        usage.transcriptionMultilingual = language == nil || language == "auto"
        usage.polishSeconds = polishSeconds
        meeting.aiUsageData = try? JSONEncoder().encode(usage)
        try? modelContext?.save()
    }

    // MARK: - Post-Processing

    /// One live pass: re-diarize the call so far and relabel in place.
    /// Failures just wait for the next cycle (the .caf is mid-write).
    private func runLiveSweep() async {
        guard isRecording, elapsedTime >= 45, !diarizationEngine.isProcessing,
              let meeting = currentMeeting,
              let path = meeting.systemAudioPath.nilIfEmpty else { return }
        do {
            let url = URL(fileURLWithPath: path)
            // The first sweep reads the whole (still short) call to learn the
            // voices; after that only the last minute, matched against them.
            // A call that stays silent past two minutes goes to windows anyway.
            let windowed = !liveAnchors.isEmpty || elapsedTime > 120
            let output = windowed
                ? try await diarizationEngine.diarize(audioURL: url, lastSeconds: Self.liveWindow)
                : try await diarizationEngine.diarize(audioURL: url)
            // Stopped (or a new call started) while this ran: its labels and
            // identities belong to a meeting whose final pass now owns them.
            guard isRecording, currentMeeting === meeting else { return }
            let mapping: [String: String]
            if windowed {
                var speech: [String: TimeInterval] = [:]
                for turn in output.segments { speech[turn.speakerLabel, default: 0] += turn.endTime - turn.startTime }
                mapping = Self.windowMapping(newEmbeddings: output.embeddings, speech: speech, anchors: liveAnchors)
            } else {
                mapping = Self.stableMapping(newEmbeddings: output.embeddings, anchors: liveAnchors)
            }
            // Turns of clusters left out of the mapping don't label anything.
            let turns = output.segments.compactMap { turn in
                mapping[turn.speakerLabel].map {
                    DiarizationEngine.SpeakerSegmentResult(speakerLabel: $0, startTime: turn.startTime, endTime: turn.endTime)
                }
            }
            for segment in meeting.segments where segment.speakerLabel != "Me" {
                // A window only speaks for the lines inside it, and only where
                // a mapped turn actually overlaps the line.
                if windowed {
                    guard segment.startTime >= output.start,
                          turns.contains(where: { $0.startTime < segment.endTime && $0.endTime > segment.startTime })
                    else { continue }
                }
                if let label = Self.diarizedLabel(for: (segment.startTime, segment.endTime), turns: turns) {
                    segment.speakerLabel = label
                }
            }
            // Known voices keep their reference; a window only adds new ones.
            for (cluster, embedding) in output.embeddings {
                guard let label = mapping[cluster], !windowed || liveAnchors[label] == nil else { continue }
                liveAnchors[label] = embedding
            }

            // Name matching in live: consult remembered voices (opt-in) so the
            // bubbles can show "Gürkan?" instead of Speaker 2. Suggestion only.
            if UserDefaults.standard.bool(forKey: "rememberVoices"), let context = modelContext {
                var suggestions: [String: String] = [:]
                for (label, embedding) in liveAnchors {
                    if let match = SpeakerProfileStore.match(embedding, in: context,
                                                               invited: meeting.attendees.map(\.displayName)) {
                        suggestions[label] = match.name
                    }
                }
                liveSpeakerSuggestions = suggestions
            }
            try? modelContext?.save()
        } catch {
            NSLog("Parrot: live speaker sweep skipped — \(error.localizedDescription)")
        }
    }

    /// Re-runs diarization on a finished meeting (audio is retained). Safe to
    /// call repeatedly; refuses the meeting currently being recorded. Throws
    /// when detection didn't run, so the labels are unchanged.
    func redetectSpeakers(meeting: Meeting) async throws {
        guard !(isRecording && meeting.id == currentMeeting?.id), await postProcess(meeting: meeting)
        else { throw RecordingError.speakersNotDetected }
        ExportFolder.refreshIfSaved(meeting)
    }

    /// `anchors`: the live sweeps' identities for this meeting (empty for
    /// imports, recovery and re-detection), so the final labels keep the
    /// ones the user watched during the call.
    @discardableResult
    private func postProcess(meeting: Meeting, anchors: [String: [Float]] = [:]) async -> Bool {
        // Status stays .processing here — the calling chain flips .done after
        // the post-call REPORT finishes, so the UI can say "writing report…"
        // instead of the misleading "no report was generated".
        guard let audioPath = meeting.systemAudioPath.nilIfEmpty,
              FileManager.default.fileExists(atPath: audioPath) else { return false }

        do {
            let audioURL = URL(fileURLWithPath: audioPath)
            let output = try await diarizationEngine.diarize(audioURL: audioURL)

            // Continuity with any live sweeps: keep the identities the user
            // watched during the call. Empty anchors → identity mapping, so
            // non-live meetings and redetect are untouched.
            let mapping = Self.stableMapping(newEmbeddings: output.embeddings, anchors: anchors)
            let turns = output.segments.map {
                DiarizationEngine.SpeakerSegmentResult(
                    speakerLabel: mapping[$0.speakerLabel] ?? $0.speakerLabel,
                    startTime: $0.startTime, endTime: $0.endTime)
            }
            let embeddings = Dictionary(uniqueKeysWithValues:
                output.embeddings.map { (mapping[$0.key] ?? $0.key, $0.value) })

            // Assign speaker labels to transcript segments by time overlap.
            // "Me" segments come from the mic stream and are already attributed;
            // diarization only refines who's who within the system audio ("Them").
            for transcriptSegment in meeting.segments where transcriptSegment.speakerLabel != "Me" {
                if let label = Self.diarizedLabel(
                    for: (transcriptSegment.startTime, transcriptSegment.endTime),
                    turns: turns) {
                    transcriptSegment.speakerLabel = label
                }
            }
            meeting.speakerEmbeddingsData = try? JSONEncoder().encode(embeddings)
            meeting.pruneSpeakerNames()
            // Names given during the call: one name, one person.
            meeting.mergeSameNamedSpeakers()
            try? modelContext?.save()
            return true
        } catch {
            // Diarization is a refinement pass; the audio and transcript are
            // already saved. Keep the generic "Them" labels rather than showing
            // a perfectly good meeting as failed.
            NSLog("Parrot: diarization failed — \(error.localizedDescription)")
            try? modelContext?.save()
            return false
        }
    }

    /// What the live sweeps may spend right now.
    struct PowerState: Equatable {
        var onBattery = false
        var lowPower = false
        var hot = false

        static var now: PowerState {
            let info = ProcessInfo.processInfo
            let source = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?
                .takeUnretainedValue() as String?
            return PowerState(onBattery: source == kIOPSBatteryPowerValue,
                              lowPower: info.isLowPowerModeEnabled,
                              hot: info.thermalState == .serious || info.thermalState == .critical)
        }
    }

    /// Seconds until the next live sweep, or nil to skip it. After the first
    /// one, sweeps read only the last `liveWindow` seconds, so their cost is
    /// flat (the whole-call version cost ~5 s CPU at 65 min, 2026-09-25) and
    /// they can run often: a new line gets its speaker in ~15 s. Battery
    /// doubles the wait; Low Power Mode or a hot Mac skips.
    nonisolated static func liveSweepDelay(power: PowerState) -> TimeInterval? {
        guard !power.lowPower, !power.hot else { return nil }
        return power.onBattery ? 30 : 15
    }

    /// How much audio a live window sweep reads.
    static let liveWindow: TimeInterval = 60

    /// Window sweeps: a minute of audio can split one voice into two clusters,
    /// so several clusters may map to the SAME known voice (unlike
    /// `stableMapping`, which is one-to-one). A cluster that matches no known
    /// voice becomes a new speaker only with `minFreshSpeech` seconds of
    /// speech; otherwise it's left out and its lines keep their label.
    // ponytail: one new person split into two big clusters gets two fresh
    // labels until the post-call pass merges them.
    nonisolated static func windowMapping(
        newEmbeddings: [String: [Float]],
        speech: [String: TimeInterval],
        anchors: [String: [Float]],
        minFreshSpeech: TimeInterval = 4
    ) -> [String: String] {
        var mapping: [String: String] = [:]
        let labels = newEmbeddings.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for label in labels {
            guard let embedding = newEmbeddings[label] else { continue }
            let best = anchors
                .map { (label: $0.key, similarity: SpeakerProfileStore.cosine(embedding, $0.value)) }
                .max { $0.similarity < $1.similarity }
            if let best, best.similarity >= 0.7 { mapping[label] = best.label }
        }
        var next = 1
        for label in labels where mapping[label] == nil && (speech[label] ?? 0) >= minFreshSpeech {
            while anchors[("Speaker \(next)")] != nil || mapping.values.contains("Speaker \(next)") { next += 1 }
            mapping[label] = "Speaker \(next)"
            next += 1
        }
        return mapping
    }

    /// Maps a diarization run's labels onto the previous run's identities, so
    /// live sweeps can't flip Speaker 1 and Speaker 2 mid-call when talk-time
    /// order changes. Greedy in label order: best unused anchor with cosine
    /// ≥ 0.7 (calibrated same-voice ≈ 0.96) wins that anchor's label;
    /// unmatched clusters take the next unused index. Empty anchors → identity.
    nonisolated static func stableMapping(
        newEmbeddings: [String: [Float]],
        anchors: [String: [Float]]
    ) -> [String: String] {
        var mapping: [String: String] = [:]
        var usedAnchors: Set<String> = []
        let newLabels = newEmbeddings.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for label in newLabels {
            guard let embedding = newEmbeddings[label] else { continue }
            let best = anchors
                .filter { !usedAnchors.contains($0.key) }
                .map { (label: $0.key, similarity: SpeakerProfileStore.cosine(embedding, $0.value)) }
                .max { $0.similarity < $1.similarity }
            if let best, best.similarity >= 0.7 {
                mapping[label] = best.label
                usedAnchors.insert(best.label)
            }
        }
        // Unmatched clusters get the smallest "Speaker N" nobody else holds.
        let reserved = Set(anchors.keys).union(mapping.values)
        var next = 1
        for label in newLabels where mapping[label] == nil {
            while reserved.contains("Speaker \(next)") || mapping.values.contains("Speaker \(next)") { next += 1 }
            mapping[label] = "Speaker \(next)"
            next += 1
        }
        return mapping
    }

    /// Best speaker turn for a transcript segment: max time overlap, else the
    /// nearest turn in time — so every non-Me segment gets a label instead of
    /// leaving stray "Them" holes where diarization saw no speech.
    nonisolated static func diarizedLabel(
        for segment: (start: TimeInterval, end: TimeInterval),
        turns: [DiarizationEngine.SpeakerSegmentResult]
    ) -> String? {
        var best: (label: String, overlap: TimeInterval)?
        var nearest: (label: String, gap: TimeInterval)?
        for turn in turns {
            let overlap = min(turn.endTime, segment.end) - max(turn.startTime, segment.start)
            if overlap > 0, overlap > (best?.overlap ?? 0) { best = (turn.speakerLabel, overlap) }
            let gap = max(turn.startTime - segment.end, segment.start - turn.endTime)
            if nearest == nil || gap < nearest!.gap { nearest = (turn.speakerLabel, gap) }
        }
        return best?.label ?? nearest?.label
    }

    var formattedElapsedTime: String {
        let hours = Int(elapsedTime) / 3600
        let minutes = (Int(elapsedTime) % 3600) / 60
        let seconds = Int(elapsedTime) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

enum RecordingError: LocalizedError {
    case modelNotReady
    case speakersNotDetected

    var errorDescription: String? {
        switch self {
        case .modelNotReady: "The speech model is still loading. Please wait."
        case .speakersNotDetected: "Speaker detection didn't work this time. Try again."
        }
    }
}

/// The screen recording during a call.
enum ScreenState: Equatable {
    case off
    /// "Only when my camera is on" and the camera isn't yet.
    case waitingForCamera
    /// Wanted, but there's no call window to record (yet, or any more).
    case waitingForWindow
    case recording
    case paused
}
