import Foundation
import SwiftData

enum MeetingStatus: String, Codable {
    case recording
    case processing
    case done
    case failed
}

/// What a "Rewrite Report" replaced: enough to put it back exactly.
struct PreviousReport: Codable, Equatable {
    var summary: String?
    var coaching: String?
    var templateData: Data?
    var profileID: UUID?
}

@Model
final class Meeting {
    var id: UUID
    var title: String
    var date: Date
    var duration: TimeInterval
    var systemAudioPath: String
    var micAudioPath: String?
    /// The call's screen recording (video only, .mov), when screen recording is on.
    var screenVideoPath: String?
    /// Seconds into the audio where the video's first frame lands.
    var screenVideoOffset: Double?
    /// Paused stretches of the screen recording, as audio-time pairs
    /// [start, end, start, end…]; the meeting page labels them "Screen paused".
    var screenPauseRanges: [Double]?
    var status: MeetingStatus
    var errorMessage: String?
    /// AI-generated post-call report; set shortly after recording stops.
    var summary: String?
    /// AI coaching + follow-ups report (talk ratio, what to improve, commitments).
    var coaching: String?
    /// User-assigned name for the other party ("Them"), e.g. "Sam". When set, it
    /// replaces "Them"/"Speaker N" labels in the transcript and reports.
    var themName: String?
    /// The user's own typed notes for this call — live during recording (side
    /// panel) and editable afterwards (Notes tab). Defaulted → old rows migrate.
    var notes: String = ""
    /// The AI's one or two sentences on what the call was about (who, which
    /// company, what, how it ended), shown under the title. Empty until
    /// written (see CallAbout). Defaulted → old rows migrate.
    var about: String = ""

    /// True when this meeting was salvaged from an interrupted recording (crash or
    /// force-quit) on the next launch, rather than finished cleanly. Drives the
    /// "Recovered" badge/banner. Defaulted → old rows migrate.
    var wasRecovered: Bool = false

    /// Profile recorded under (nil for pre-Phase-C meetings).
    var profile: CallProfile?
    /// One-line brief for this specific call (was ephemeral nextCallBrief).
    var brief: String?
    /// Denormalized [ProfileKind] used at record time, so the report renders with
    /// the right kind labels/colors even if the profile is later edited/deleted.
    var profileSnapshotData: Data?
    /// The report template this meeting's report was written with (JSON
    /// ReportTemplate), so it renders the same after the profile changes.
    /// nil = the standard report (every meeting before Profiles 2.0).
    var reportTemplateData: Data? = nil
    /// The report a "Rewrite Report" replaced (JSON PreviousReport), for its
    /// one level of undo. Defaulted → old rows migrate.
    var previousReportData: Data? = nil
    /// Per-call AI usage/cost snapshot (AIUsage JSON); nil for meetings recorded
    /// before cost tracking existed — those show no cost row.
    var aiUsageData: Data?
    /// Mean voice embedding per speaker label (JSON [String: [Float]]), written
    /// by diarization; feeds voice profiles later. Defaulted → old rows migrate.
    var speakerEmbeddingsData: Data? = nil
    /// Per-speaker display names (JSON [label: name]); set from the naming UI.
    /// Defaulted → old rows migrate.
    var speakerNamesData: Data? = nil
    /// One-time "name the voices" card dismissed. Defaulted → old rows migrate.
    var speakerPromptDismissed: Bool = false

    /// When the user last trimmed the tail off this transcript, nil if never.
    /// Drives the footer note — a transcript that stops mid-call should say why
    /// it stops there. Defaulted → old rows migrate.
    var truncatedAt: Date? = nil
    /// Call time of the last line kept by that trim.
    var truncatedAfterTime: TimeInterval = 0
    /// Lines removed, summed over every trim on this meeting.
    var truncatedLineCount: Int = 0

    /// Compressing this meeting's audio failed its check once (#160): the
    /// original was kept, and it isn't tried again. Defaulted → old rows migrate.
    var audioCompressFailed: Bool = false

    /// Moments the user marked (JSON [Bookmark]); see `bookmarks`.
    /// Defaulted → old rows migrate.
    var bookmarksData: Data? = nil
    /// Live nudges from this call (JSON [Nudge]); see `nudges`. Defaulted → old rows migrate.
    var nudgesData: Data? = nil
    /// The Copilot's gauges after each pass (JSON MoodTimeline); see `moodTimeline`.
    var moodTimelineData: Data? = nil

    /// People on the calendar invite this call matched (JSON [Attendee]).
    /// Defaulted → old rows migrate.
    var attendeesData: Data? = nil
    /// EventKit identifier of the matched calendar event, nil if none.
    var calendarEventID: String? = nil
    /// The earlier meeting whose open items briefed this call, nil if none.
    var previousMeetingID: UUID? = nil
    /// Recorded under "On-device only": nothing about this meeting may go to
    /// a cloud service, now or later (see CloudGate). Defaulted → old rows migrate.
    var onDeviceOnly: Bool = false
    /// How the other side was told about the recording (JSON Consent), nil if
    /// not recorded. Defaulted → old rows migrate.
    var consentData: Data? = nil
    /// Drafted follow-up email (subject line + body), nil until drafted.
    /// Defaulted → old rows migrate.
    var followUpEmail: String? = nil
    /// When an imported file became this meeting (`date` is the file's own
    /// date, for the timeline). Clean-up counts from here, or a year-old
    /// recording imported today would be deleted within the hour.
    /// Defaulted → old rows migrate.
    var importedAt: Date? = nil

    @Relationship(deleteRule: .cascade, inverse: \TranscriptSegment.meeting)
    var segments: [TranscriptSegment]

    @Relationship(deleteRule: .cascade, inverse: \CallInsight.meeting)
    var insights: [CallInsight]

    init(
        title: String? = nil,
        date: Date = .now,
        systemAudioPath: String = "",
        micAudioPath: String? = nil
    ) {
        self.id = UUID()
        self.title = title ?? Self.defaultTitle(for: date)
        self.date = date
        self.duration = 0
        self.systemAudioPath = systemAudioPath
        self.micAudioPath = micAudioPath
        self.status = .recording
        self.errorMessage = nil
        self.summary = nil
        self.segments = []
        self.insights = []
    }

    var sortedInsights: [CallInsight] {
        insights.sorted { $0.callTime < $1.callTime }
    }

    static func defaultTitle(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy 'at' h:mm a"
        return "Meeting \(formatter.string(from: date))"
    }

    /// Still Parrot's own "Meeting <date>" (or blank): a calendar or AI title
    /// may replace it. One the user typed never is.
    var hasDefaultTitle: Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == Self.defaultTitle(for: date)
    }

    var sortedSegments: [TranscriptSegment] {
        segments.sorted { $0.startTime < $1.startTime }
    }

    /// The tail of the transcript below `segment` — what a truncate removes.
    /// Judged by start time, the order the user is reading, not by insertion
    /// order. A line sharing the anchor's exact start time stays: nothing above
    /// the clicked line should ever disappear.
    func segments(after segment: TranscriptSegment) -> [TranscriptSegment] {
        segments.filter { $0.startTime > segment.startTime }
    }

    /// Drops everything after `segment`, for the run of invented text Whisper
    /// produces when a recording is left running on an empty room. The audio
    /// file is deliberately left alone — storage is cheap, and it means a
    /// mis-clicked line costs the transcript, not the recording. Returns how
    /// many lines went.
    @discardableResult
    func truncate(after segment: TranscriptSegment, in context: ModelContext) -> Int {
        // A meeting still being transcribed is having segments appended to it as
        // we work — a cut would be undone by the next batch to land, leaving a
        // receipt that lies about what the transcript holds. Enforced here, not
        // just in the menu, so no caller can get it wrong.
        guard status == .done else { return 0 }
        // Snapshot first: deleting mutates the relationship we're filtering.
        let tail = segments(after: segment)
        guard !tail.isEmpty else { return 0 }
        for stale in tail { context.delete(stale) }
        // Stamped so the transcript can say why it stops where it stops. Trims
        // accumulate: the count is every line this meeting has lost, the time is
        // the most recent cut — which is always the earliest one.
        truncatedAt = .now
        truncatedAfterTime = segment.startTime
        truncatedLineCount += tail.count
        try? context.save()
        return tail.count
    }

    static func noteLines(_ count: Int) -> String {
        count == 1 ? "1 line" : "\(count) lines"
    }

    /// Footer line for a trimmed transcript; nil when nothing was ever cut.
    /// The call time is formatted like the transcript rows (mm:ss, minutes
    /// running past 60) so it names a timestamp the user can actually see.
    var truncationNote: String? {
        guard let truncatedAt, truncatedLineCount > 0 else { return nil }
        let stamp = String(format: "%02d:%02d",
                           Int(truncatedAfterTime) / 60, Int(truncatedAfterTime) % 60)
        let lines = Self.noteLines(truncatedLineCount)
        let when = truncatedAt.formatted(date: .abbreviated, time: .shortened)
        return "You deleted \(lines) after \(stamp) on \(when). The recording still has the full audio."
    }

    var snapshotKinds: [ProfileKind] {
        guard let data = profileSnapshotData else { return [] }
        return (try? JSONDecoder().decode([ProfileKind].self, from: data)) ?? []
    }

    /// nil = the standard report.
    var reportTemplate: ReportTemplate? {
        reportTemplateData.flatMap { try? JSONDecoder().decode(ReportTemplate.self, from: $0) }
    }

    var previousReport: PreviousReport? {
        get { previousReportData.flatMap { try? JSONDecoder().decode(PreviousReport.self, from: $0) } }
        set { previousReportData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    /// Me's share of the speaking time, nil when nobody spoke. Seconds, not
    /// words: the same number as the live talk balance and the tone timeline.
    var talkPercentMe: Int? { ToneTimeline.talkPercentMe(ToneTimeline.spans(segments)) }

    var aiUsage: AIUsage? {
        guard let data = aiUsageData else { return nil }
        return try? JSONDecoder().decode(AIUsage.self, from: data)
    }

    /// Number of distinct participants by display name. Counting display names
    /// (not raw labels) means that once the other party is named, the imperfect
    /// diarization splitting one voice into "Speaker 1"/"Speaker 2" collapses back
    /// to a single person — so a 1-on-1 reads as 2, not 3.
    var speakerCount: Int {
        let names = speakerNames  // decoded once, not once per line (#54)
        return Set(segments.map { displayName(forSpeaker: $0.speakerLabel, names: names) }).count
    }

    /// Human-facing speaker name. Precedence: a per-speaker name from the
    /// naming UI wins; "Me" stays "Me"; before any per-speaker naming the
    /// legacy collective `themName` still covers the whole other side; once
    /// naming has started, unnamed voices show their raw "Speaker N" label
    /// (mixing "Gürkan" with a collective name would misattribute lines).
    func displayName(forSpeaker label: String?) -> String {
        displayName(forSpeaker: label, names: speakerNames)
    }

    /// For loops over every line: `speakerNames` decodes JSON on each read.
    func displayName(forSpeaker label: String?, names: [String: String]) -> String {
        guard let label, !label.isEmpty else {
            return names.isEmpty ? (themName ?? "Them") : "Them"
        }
        if let assigned = names[label] { return assigned }
        if label == "Me" { return "Me" }
        return names.isEmpty ? (themName ?? label) : label
    }

    /// Mean voice embedding per label, as written by diarization.
    var speakerEmbeddings: [String: [Float]] {
        guard let data = speakerEmbeddingsData else { return [:] }
        return (try? JSONDecoder().decode([String: [Float]].self, from: data)) ?? [:]
    }

    /// Per-speaker display names (see `speakerNamesData`).
    var speakerNames: [String: String] {
        get {
            guard let data = speakerNamesData else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        set { speakerNamesData = try? JSONEncoder().encode(newValue) }
    }

    /// Lines from one side whose start falls in `range` (a rewind replaces them).
    func segmentIDs(label: String, in range: ClosedRange<TimeInterval>) -> [UUID] {
        segments.filter { $0.speakerLabel == label && range.contains($0.startTime) }.map(\.id)
    }

    /// Marked moments, time-sorted (see `bookmarksData`).
    var bookmarks: [Bookmark] {
        get {
            guard let data = bookmarksData else { return [] }
            return ((try? JSONDecoder().decode([Bookmark].self, from: data)) ?? [])
                .sorted { $0.time < $1.time }
        }
        set {
            bookmarksData = newValue.isEmpty
                ? nil
                : try? JSONEncoder().encode(newValue.sorted { $0.time < $1.time })
        }
    }

    /// Live nudges, time-sorted (see `nudgesData`).
    var nudges: [Nudge] {
        get {
            guard let data = nudgesData else { return [] }
            return ((try? JSONDecoder().decode([Nudge].self, from: data)) ?? []).sorted { $0.time < $1.time }
        }
        set {
            nudgesData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue.sorted { $0.time < $1.time })
        }
    }

    /// Gauge history for the report's tone timeline (see `moodTimelineData`).
    var moodTimeline: MoodTimeline? {
        get { moodTimelineData.flatMap { try? JSONDecoder().decode(MoodTimeline.self, from: $0) } }
        set {
            guard let newValue, !newValue.snapshots.isEmpty else { moodTimelineData = nil; return }
            moodTimelineData = try? JSONEncoder().encode(newValue)
        }
    }

    /// How the other side was told about the recording (see `consentData`).
    var consent: Consent? {
        get { consentData.flatMap { try? JSONDecoder().decode(Consent.self, from: $0) } }
        set { consentData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    /// Invitees from the matched calendar event (the user excluded).
    var attendees: [Attendee] {
        get {
            guard let data = attendeesData else { return [] }
            return (try? JSONDecoder().decode([Attendee].self, from: data)) ?? []
        }
        set { attendeesData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
    }

    /// Takes a calendar event's title and invitees. A title the user already
    /// typed is kept; only the generated "Meeting <date>" one is replaced.
    func apply(_ event: CalendarEventInfo) {
        calendarEventID = event.id
        attendees = event.attendees
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, hasDefaultTitle {
            self.title = String(title.prefix(200))
        }
    }

    /// Marks a moment unless one already sits within `Bookmark.mergeWindow`.
    @discardableResult
    func addBookmark(at time: TimeInterval, label: String = "",
                     window: TimeInterval = Bookmark.mergeWindow) -> Bookmark? {
        guard let result = Bookmark.adding(time, label: label, window: window, to: bookmarks) else { return nil }
        bookmarks = result.all
        return result.added
    }

    func renameBookmark(_ id: UUID, to label: String) {
        var all = bookmarks
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        all[i].label = Bookmark.cleanLabel(label)
        bookmarks = all
    }

    func removeBookmark(_ id: UUID) {
        bookmarks = bookmarks.filter { $0.id != id }
    }

    /// The transcript as every prompt and export writes it:
    /// "[mm:ss] Name: words", one line per segment.
    var transcriptLines: [String] {
        sortedSegments.map { "[\($0.formattedTimestamp)] \(displayName(forSpeaker: $0.speakerLabel)): \($0.text)" }
    }

    var promptTranscript: String { transcriptLines.joined(separator: "\n") }

    /// The transcript as a receipts index (for checking report stamps).
    var receiptIndex: ReceiptIndex {
        let names = speakerNames
        return ReceiptIndex(lines: segments.map {
            .init(start: $0.startTime, end: $0.endTime,
                  speaker: displayName(forSpeaker: $0.speakerLabel, names: names), text: $0.text)
        })
    }

    /// Distinct non-Me speaker labels, "Speaker 1" first.
    var otherSpeakerLabels: [String] {
        Set(segments.compactMap(\.speakerLabel)).subtracting(["Me"])
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// What Detect speakers found, in one line. A one-to-one call has no
    /// naming card, so without this the button seemed to do nothing.
    var detectedSpeakersNote: String {
        let labels = otherSpeakerLabels
        guard !labels.isEmpty else { return "Heard no one besides you." }
        let found = labels.count == 1 ? "Found 1 voice besides you" : "Found \(labels.count) voices besides you"
        // ponytail: names up to 4, a count past that; the card lists the rest.
        guard labels.count <= 4 else { return found + "." }
        let names = speakerNames
        return found + ": " + labels.map { displayName(forSpeaker: $0, names: names) }.joined(separator: ", ") + "."
    }

    /// Same name = same person. Diarization often splits one voice into
    /// several labels (a 2-person call came back as Speaker 1, 2 and 3, all
    /// named "Drago"), and the pieces' voiceprints are too far apart to
    /// merge by sound. So labels the user gave one name (trimmed, any case)
    /// fold into the one with the most speech: every line moves there, the
    /// others' names and voiceprints go. "Me" never merges. Returns whether
    /// anything changed.
    @discardableResult
    func mergeSameNamedSpeakers() -> Bool {
        let names = speakerNames
        let labels = names.keys.filter { $0 != "Me" }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let groups = Dictionary(grouping: labels) { SpeakerNameOptions.key(names[$0, default: ""]) }
            .filter { !$0.key.isEmpty && $0.value.count > 1 }
        guard !groups.isEmpty else { return false }
        var speech: [String: TimeInterval] = [:]
        for s in segments { if let l = s.speakerLabel { speech[l, default: 0] += s.endTime - s.startTime } }
        var kept = names
        var embeddings = speakerEmbeddings
        for group in groups.values {
            // Ties go to the lowest label: max keeps the first of equals.
            guard let keeper = group.max(by: { speech[$0, default: 0] < speech[$1, default: 0] }) else { continue }
            let merged = Set(group).subtracting([keeper])
            for s in segments where merged.contains(s.speakerLabel ?? "") { s.speakerLabel = keeper }
            for label in merged { kept[label] = nil; embeddings[label] = nil }
        }
        speakerNames = kept
        if speakerEmbeddingsData != nil { speakerEmbeddingsData = try? JSONEncoder().encode(embeddings) }
        return true
    }

    /// Label for a voice the user adds by hand (#117): one past the highest
    /// "Speaker N" in the lines or the names, so it never picks up a name
    /// left behind by an earlier label.
    var nextSpeakerLabel: String {
        let used = Set(segments.compactMap(\.speakerLabel)).union(speakerNames.keys)
        let top = used.compactMap { Int($0.dropFirst("Speaker ".count)) }.max() ?? 0
        return "Speaker \(top + 1)"
    }

    /// Drops names whose label no longer appears on any line. Re-detecting
    /// speakers relabels every line, so a stale name would otherwise land
    /// on whichever voice later gets that label.
    func pruneSpeakerNames() {
        let live = Set(segments.compactMap(\.speakerLabel))
        let names = speakerNames
        let kept = names.filter { live.contains($0.key) }
        if kept.count != names.count { speakerNames = kept }
    }

    /// This voice's longest utterances — the clips the naming UI plays.
    func longestSegments(for label: String, count: Int = 3) -> [TranscriptSegment] {
        segments.filter { $0.speakerLabel == label }
            .sorted { ($0.endTime - $0.startTime) > ($1.endTime - $1.startTime) }
            .prefix(count).map { $0 }
    }

    /// Named participants joined for list subtitles; nil until someone is
    /// named (callers fall back to `themName`).
    var participantsSummary: String? {
        let named = otherSpeakerLabels.compactMap { speakerNames[$0] }
        return named.isEmpty ? nil : named.joined(separator: ", ")
    }

    var formattedDuration: String {
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60
        let seconds = Int(duration) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}
