# File map

One line per source file, so you can find the right file without grepping the
tree. Line counts are rough — they flag which files are worth reading whole.

## Entry points & harnesses

| File | L | Purpose |
|---|---|---|
| `Parrot/ParrotApp.swift` | 378 | `@main`; parses CLI harness flags before the SwiftUI `App` starts; app delegate (links, Dock, quit mid-call, login launch closes the window: menu bar only) |
| `Parrot/ProfileTest.swift` | 5750 | `--profile-test`: headless logic harness, ~1920 checks |
| `Parrot/ProfileTest+Parakeet.swift` | 190 | `--profile-test` checks for Parakeet: language router, per-side probe, recommendation, rewind, imports |
| `Parrot/SnapshotTool.swift` | 1827 | Offscreen PNG renderers + transcribe/analyze/capture harnesses; `--language-test <audio> [model] [seconds]` runs the live language check on a saved track; `--echo-replay` scores a recorded call's Me lines with the echo gate; `--aec-replay <aec-mic> <aec-ref>` reruns the echo canceller on a `PARROT_AEC_DUMP=1` recording with shifted pairings and other filter tails; `--liveloop-test` takes `LIVELOOP_POLISH=<mic track>` (Polish on this Mac on a saved call) and `LIVELOOP_MIC` to feed both tracks (Deepgram: signed dist binary + `-transcriptionBackend deepgram`); `ANALYZE_REPORT=all --analyze-test ollama <model>` writes every built-in report on a model and checks the sections came back; `--store-upgrade-test <file>` upgrades an older store copy (read-only like MCP, then with the Profiles 2.0 migration); `--ask-chat-test, --ask-real` runs a real multi-turn Ask Parrot chat against Claude or Ollama; `--about-test <store> <id> [provider] [model]` merges a meeting's same-named speakers and writes its title + About on a scratch copy |
| `Parrot/CopilotHarness.swift` | 360 | `--kb-add`, `--doc-answer-eval` (Jev precision/recall), `--copilot-replay` (question-to-card latency; `--real` sends passes to real Claude Haiku and prints each card's call time) |
| `Parrot/ToneHarness.swift` | 180 | `--nudge-replay [id] [--store path]` (a saved call through the live nudge rules, on a copy of the store, with the time it took), `--tone-snapshot <png>` (report card collapsed with one moment playing, pill, banner; light + dark), `--pill-test [png]` (a real pill on screen, captured with ScreenCaptureKit to prove it's left out; `PILL_TEST_SHARED=1` is the control) |
| `Parrot/ProfileTest+Nudges.swift` | 387 | `--profile-test` checks for live nudges, the tone timeline, seconds-based talk share and gauges the Assistant can't read yet (null, not 0) |
| `Parrot/ReportPDFHarness.swift` | 190 | `--report-pdf <out.pdf> [meeting id or row] [--store path]`: a meeting's Export PDF plus a PNG per page, on a copy of the store; no meeting = the demo call (investor pitch with a scorecard); `REPORT_PDF_PAPER=a4\|letter` |
| `Parrot/ProfileTest+Screen.swift` | 35 | `--profile-test` checks for the screen recorder's pure rules (app matching, capture size, bit rate) |
| `Parrot/ProfileTest+Storage.swift` | 226 | `--profile-test` checks for audio storage (#160): compress a real 2-min track (bitrate, frames, same path, an open reader survives the swap), selection rules, folder moves and fallbacks, the recovery rule, and move-then-compress through the real manager on an in-memory store |
| `Parrot/ProfileTest+ReportPDF.swift` | 50 | `--profile-test` checks for the Export PDF's HTML (sections, scorecards, escaping, nothing from the transcript or notes) |

## Models (SwiftData `@Model` + Codable values)

| File | L | Purpose |
|---|---|---|
| `Models/Meeting.swift` | 470 | `Meeting` record + `MeetingStatus` lifecycle + per-speaker names/embeddings, same name = same person (`mergeSameNamedSpeakers`, keyed by `SpeakerNameOptions.key`); AI `about`; default-title rule; report template snapshot; the report a rewrite replaced (undo); screen recording: `screenVideoPath`, `screenVideoOffset`, `screenPauseRanges` |
| `Models/TranscriptSegment.swift` | 34 | One diarized, timestamped utterance |
| `Models/Insight.swift` | 65 | `CallInsight` (stored) and `Insight` (live value) |
| `Models/CallProfile.swift` | 180 | Per-call-type prompt config: kinds, sentiment gauges; report choice (classic / preset / custom), sharing ids, last 5 saved versions |
| `Models/KindStyle.swift` | 86 | Maps insight kinds to icon/color; `Color` helpers |
| `Models/KnowledgeBase.swift` | 151 | KB document/chunk/reference value types; `KBScope` (Use for: all / only / off), `KBFolder`, upgrade from tags |
| `Models/AIUsage.swift` | 144 | Token accounting and per-model price table |
| `Models/SpeakerProfile.swift` | 30 | Remembered voice: name + running-mean embedding (opt-in, local) |
| `Models/SpeakerNameOptions.swift` | 94 | Pure: the names the naming popover offers (names in this call to join, every invitee, past names), each person once, filter, same-name key, two same-named invitees saved apart ("John (jpark)") |
| `Models/Bookmark.swift` | 50 | A marked moment (time + label); merge window, prompt line |
| `Models/Nudge.swift` | 65 | A live nudge (kind, time, text, shown or held) and the Copilot's mood timeline; JSON on `Meeting` |
| `Models/Consent.swift` | 45 | How the other side was told it's recorded; notice text |
| `Models/OnboardingFlow.swift` | 79 | Setup steps per mode and path, named-step migration, memory-based model picks |

## Services

| File | L | Purpose |
|---|---|---|
| `Services/RecordingManager.swift` | 1496 | Orchestrates a recording session end-to-end; the hub; echo dedupe (`isBleed` drops a Me line whose words mostly repeat an other-side line close by, scored on the Me line so their short word can't delete mine, a 1-2 word line only once the echo gate heard the speakers; `strippingEcho` cuts their words out of a Me line once the call's echo gate has fired; `dedupedEcho` does both for the post-call polish); `justFinished` (the window's "Call saved" sheet); `writeReport` (Write report on a saved meeting); `writeAbout` (AI title + About after the report, backfilled on open); "Still recording?" reminder; live speaker sweeps (stable/window mapping, power pacing); screen recording: `screenState`, `followScreen` (camera, call window gone or back), `runScreenStep` (one step at a time), `toggleScreenRecording`, offset saved at the first frame |
| `Services/CallAbout.swift` | 100 | Pure: the title + "About this call" prompt (misheard-name rule), report or transcript opening as input, JSON / "Title:" line parsing and clipping |
| `Services/AudioCaptureManager.swift` | 1120 | System audio (tap on 15+, SCK on 14.x/rescue) + mic tap, buffer conversion; once-a-minute echo log with the mic volume slider; `PARROT_AEC_DUMP=1` saves the canceller's raw mic + paired reference (`AECDump`) |
| `Services/AudioCompressor.swift` | 93 | Re-encodes a finished PCM track to Opus 24 kbps in a .caf at the same path; temp file, verify (Opus, length within a packet, decodes to the end), then swap; skips non-PCM (imports) |
| `Services/AudioStorage.swift` | 130 | Where recordings live (#160): built-in folder or a chosen one, plus the archive folder; security-scoped bookmarks opened at launch (`openScopes`, before recovery) and when a drive is connected, never mounting one; a folder that can't be reached stays known by path; falls back to built-in when the chosen folder is unreachable (`usingFallback`); `plannedMoves` (numbered names on a clash), `copyVerified` |
| `Services/RecordingManager+Storage.swift` | 216 | Audio storage (#160): compress after each call (`compressKey`, on by default) and Compress Now (`compressExisting`), one file at a time off-main, never during a call; `tracksToCompress` selection rule; `uncompressedBytes` for Settings → Storage; moving recordings: `audioToMove` (for the confirmation), `moveAudio(to:)`, `relocate` (copy, check, repoint, save, then delete; compression waits while moving) |
| `Services/CameraActivity.swift` | 50 | Screen recording: is any camera in use (CoreMediaIO "running somewhere", never opens one); the screen recording waits for it by default |
| `Services/ScreenVideoExport.swift` | 105 | Screen recording: Export Video with Audio: screen video at its offset + both audio tracks → HEVC/AAC .mp4 in Downloads, passthrough .mov if the encode fails |
| `Services/ScreenRecorder.swift` | 280 | Screen recording: ScreenCaptureKit video of the call window (`bestWindow`: a call word in the title, else the app's only window; otherwise `noCallWindow`, never a guess) or the whole screen if chosen → fragmented HEVC .mov beside the audio, 10 fps, ≤1920 wide; `startOffset` lines it up with the audio clock; pure helpers `matches`, `pixelSize`, `bitRate` |
| `Services/SystemAudioTap.swift` | 294 | Core Audio process tap: audio-only capture, no Screen Recording (macOS 15+) |
| `Services/EchoCanceller.swift` | 277 | Swift wrapper over vendored SpeexDSP AEC; pairs each mic frame with reference 20 ms fresher than it arrives (holds the mic for it, 100 ms fail-safe, restarts resync); via `EchoStats`, how much echo it removes while they talk, for the minute log; `onPairs` hands its exact input to the `PARROT_AEC_DUMP` writer |
| `Services/EchoGate.swift` | 163 | Pure: skips a Me clip (or a Deepgram Me line, judged on the mic envelope over its words' span) whose loudness just follows the other side's (speaker echo), once the call shows the mic hears the speakers (over the last minute, or while they talk in the minute before the clip) |
| `Services/TranscriptionEngine.swift` | 1799 | On-device WhisperKit or Parakeet; `AudioSource` routing; per-side language check (holds a Parakeet side until known, recheck + rewind); lazy fallback Whisper; live preview decode; Silero voice gate before every decode; echo gate on local Me clips and Deepgram Me finals |
| `Services/LanguageRouter.swift` | 142 | Pure: which engine each side of a Parakeet call uses (held, Parakeet, Whisper), recheck schedule; `LanguageProbe` gathers each side's first 10 s of speech |
| `Services/ParakeetTranscriber.swift` | 38 | Parakeet TDT 0.6B v3 via FluidAudio (25 European languages, ~0.5 GB): load, transcribe with a script hint |
| `Services/EngineRecommendation.swift` | 25 | The model a new install starts on: Parakeet only when every Mac language and past call fits its 25 |
| `Services/CloudTranscription.swift` | 452 | Opt-in Groq (batch) and Deepgram (streaming; finals carry the words' spoken span) backends + WAV encode; `TranscriptPolisher`: the post-call re-decode on Groq or this Mac (`polishOnDevice`, the import path per track), which skips Me lines the echo gate calls echo |
| `Services/DiarizationEngine.swift` | 156 | FluidAudio pyannote diarization (CoreML): labels + per-speaker embeddings; whole file or a live 60 s tail |
| `Services/AnalysisProvider.swift` | 605 | `AnalysisProvider` protocol, request/result types, prompt building, **Keychain helpers** (~L575) |
| `Services/OpenAICompatibleProvider.swift` | 528 | OpenAI-shaped LLM client (incl. Ollama); provider switching |
| `Services/CallAnalysisEngine.swift` | 815 | Drives live Copilot passes; per-pace question floor; Jev fast path ("From your docs" excerpt); mid-call On/Off (`setPaused` drops in-flight work) |
| `Services/JevDocMatcher.swift` | 175 | TypeSafe "Jev" client: one probability per KB chunk that it answers the question; same-issue verdicts for card dedup |
| `Services/KnowledgeBaseService.swift` | 660 | Ingests/chunks KB docs (heading-aware), on-device multilingual embeddings (re-embeds stale vectors), hybrid BM25 + embedding retrieval; folders and Use for, `isInPlay` (the one rule for what the Assistant may quote), index v2 upgrade + backup |
| `Services/ProfileStore.swift` | 300 | Persists and mutates `CallProfile`s; the one-time Profiles 2.0 migration (backup, sharing ids, restore point, report choice); import / apply / restore a `.parrotprofile` (privacy only tightens) |
| `Services/ProfilePresets.swift` | 300 | Built-in starter profiles (eight, incl. the buyer-side "Vendor call" and "Investor pitch") and their report templates |
| `Services/ExportService.swift` | 273 | Export: TXT, SRT, Markdown (front matter, next-step checklist instead of repeated sections); `Parts` limits what an AI app gets |
| `Services/ReportPDF.swift` | 470 | Export PDF for a team: header (date, length, who attended, call type), how the call went (tiles + SVG chart from ToneTimeline), report cards; pure HTML, paginated offscreen by WebKit's print engine (cards never split), footer and page numbers stamped after |
| `Services/PermissionFlow.swift` | 150 | System Audio (15+) / Screen Recording (14) + microphone grant flows |
| `Services/AppUpdater.swift` | 148 | Sparkle updater: daily signed appcast check, installs on quit; started at launch; as Sparkle's delegate posts "update waiting" (held during a call) with Restart now; `UpdateNotice` copy + rule |
| `Services/WhatsNew.swift` | 92 | What the release brings: the Home card after updating and Sparkle's update-window notes; copy rules; `--whats-new-html X.Y.Z` for release.sh |
| `Services/BugReport.swift` | 120 | Pre-filled GitHub issue: diagnostics, own-window screenshot, URL builder |
| `Services/SpeakerProfileStore.swift` | 100 | Voiceprint matching (cosine ≥ 0.65), narrowed to calendar invitees; remember/forget; `knownNames` (names from past calls + remembered voices, newest first) |
| `Services/Receipts.swift` | 180 | Report receipts: parse `[mm:ss]` stamps, verify against the transcript, commitment/placeholder rules (the meeting's template flags its own commitment sections) |
| `Services/GlobalHotKey.swift` | 100 | Carbon system-wide shortcut (⌃⌥M mark), registered only while recording |
| `Services/CallDetector.swift` | 281 | Mic-in-use reading (Core Audio process list) + pure call start/end state machine, app names; ignores Siri, Parrot's own capture, dictation apps |
| `Services/CallWatcher.swift` | 440 | Polls the detector; Ask/Auto modes; browser calls read the front tab first and skip ignored websites; notification actions (incl. Never for This Site) + delegate (also routes the update's Restart now); calendar reminders and the menu bar's next call; `NotificationAccess` |
| `Services/SiteMatcher.swift` | 160 | "Websites to ignore" (#169), pure: http(s) host of a URL, exact-or-subdomain match (IPs exact), typed-entry normalizer (scheme/path/port/www. stripped, needs a dot), own punycode |
| `Services/BrowserTabReader.swift` | 180 | Front-tab URL of the browser holding the mic (AppleScript on a serial queue, 2 s AE + 3 s hard timeout); Automation permission check (never prompts) / Grant Access; Safari only when frontmost; fails open |
| `Services/CalendarService.swift` | 347 | EventKit read-only: current event match, next call + its video link (menu bar), notes cleaning, invite context, title → profile |
| `Services/LoginItem.swift` | 60 | "Open Parrot at login" via SMAppService.mainApp |
| `Services/NudgeDetector.swift` | 349 | Pure rules for the nine live nudges (timing + Copilot passes) and the rate limiter; `Tuning` holds every threshold; `replay` runs a saved call through them |
| `Services/LiveNudgeSession.swift` | 60 | One call's nudges: detector, mood snapshots, the nudge on screen; fed by RecordingManager |
| `Services/ToneTimeline.swift` | 170 | Report maths: talk seconds per minute, talk share, turning points (none in the warm-up, no leading all-zero pass), timing nudges replayed with today's rules, numbered moments |
| `Services/MeetingMemory.swift` | 300 | Local index of finished meetings (chunks + on-device vectors, one file per meeting), hybrid search (optionally one kind of passage) |
| `Services/AskChatStore.swift` | 170 | Ask Parrot's saved chats: AskMessage/AskChat values, one JSON file, rename/delete/stale sweep, titles, day groups |
| `Services/AskEngine.swift` | 260 | Ask Parrot prompt/context, `[M2 12:34]` citation parsing + checks; LastCallBrief (previous meeting, open items) |
| `Services/RecordingManager+Memory.swift` | 110 | meetingFinished hook, memory sync, previous meeting, `ask()` |
| `Services/FollowUpEmail.swift` | 90 | Follow-up email prompt, subject/body split, open in Mail |
| `Services/Integrations.swift` | 271 | Apple Reminders, export folder (security-scoped bookmark; `refreshIfSaved` updates a saved note unless it was edited since, by fingerprint), webhook (payload, HMAC, send) |
| `Services/RecordingManager+Integrations.swift` | 90 | After-call actions, follow-up drafting, next steps → Reminders |
| `Services/RecordingManager+Rewrite.swift` | 90 | Rewrite a meeting's report with another profile (all or nothing, privacy only tightens) and its one-step undo |
| `Services/MCPServer.swift` | 330 | `--mcp`: read-only stdio MCP server (async loop; list/get/search meetings with meaning search and date/person filters, transcript pages, commitments, prompts, read-only annotations, export to Downloads/Parrot Exports, talk-time stats, read profiles, suggest_profile leaves a suggestion in the ProfileInbox; share settings via MCPAccess), opt-in, private meetings hidden |
| `Services/MCPCommitments.swift` | 55 | Pure: commitment bullets from a report, owner = speaker of the cited receipt line |
| `Services/MCPPrompts.swift` | 170 | Pure: the seven ready-made MCP prompts (weekly digest, follow-up email, call prep, PRD from calls, create / improve a profile, design a report) |
| `Services/ProfileFile.swift` | 230 | Pure: portable `.parrotprofile` JSON (encode a CallProfile incl. its report, decode with limits, unknown fields kept) |
| `Services/ProfileReview.swift` | 210 | What a `.parrotprofile` would change (review screen groups); `PendingProfile` (a file waiting for review, read capped); `ProfileInbox`, where AI apps' suggestions wait (max 10), and its watcher |
| `Services/ReportTemplate.swift` | 200 | Pure: a profile's report sections + coaching lens; `.standard` = the classic report; builds a custom template's prompt (scorecards + fairness rule); `Scorecard` reads scores back (receipt or no score) |
| `Services/MCPAccess.swift` | 110 | What AI apps may see (share checkboxes, excluded call types), the gate every MCP tool reads through, activity counters |
| `Services/MCPBundle.swift` | 150 | One-click connect: Claude Desktop `.mcpb` (manifest, launcher that finds a moved app, icon), Cursor link, Claude Code / Codex commands |
| `Services/ParrotLink.swift` | 45 | Open-in-Parrot links: AI apps get `openparrot.app/open#m=<id>&t=` (the site hands on to `openparrot://`), ParrotAppDelegate opens them, reopening the window if closed |
| `Services/CloudGate.swift` | 60 | On-device-only switch: global or per-call holds; checked by every cloud path |
| `Services/Redactor.swift` | 200 | Hide emails/phones/cards/IBANs/names from cloud AI and restore them; request/result helpers |
| `Services/Retention.swift` | 72 | Automatic clean-up rules (audio / whole meetings after N days); what happens to due audio (`AudioAction`: delete, or move to the archive folder, #160); `isArchived` keeps archived audio from being due again |
| `Services/RecordingManager+Privacy.swift` | 100 | Consent recording, retention run, PrivacyLedger ("what left this Mac") |
| `Services/CopilotSetupState.swift` | 91 | Settings each Copilot path writes, auto-enable when the Ollama model lands, Copilot status for Ready and Home |
| `Services/ProviderKeyCheck.swift` | 56 | One-request Claude and Deepgram key checks |
| `Services/OllamaService.swift` | 134 | App-wide Ollama server state and the one model pull; resumes at launch |
| `Services/OllamaInstaller.swift` | 133 | Downloads, unpacks, signature-checks and opens the official Ollama app |

## Views

| File | L | Purpose |
|---|---|---|
| `Views/ContentView.swift` | 350 | Root split view (`MainPage`: dashboard/settings/ask/aiApps/meeting) + empty state + corner bug button; shows the Profiles 2.0 screen once; profile review sheet + suggestion banner; opens a call that just stopped + `CallFinishedSheet` (title, note) |
| `Views/SidebarView.swift` | 390 | Meeting list, rows, talk-ratio strip; search runs as one database query per pause in typing (never in `body`) |
| `Views/DashboardView.swift` | 420 | Landing stats (word count cached per meeting) + recent meetings |
| `Views/CopilotHomeCard.swift` | 110 | Home card: turn on Copilot, finish setup, waiting for the model, just turned on |
| `Views/WhatsNewCard.swift` | 39 | Home card once per version after an update: headline, highlights, Read the full story (changelog anchor), Got it |
| `Views/LiveRecordingView.swift` | 781 | In-call screen: chat bubbles, mic level, side tabs; top-bar Assistant On/Off switch; screen recording: Record screen button (start / pause / resume, shows the screen state) |
| `Views/CopilotPanelView.swift` | 770 | Live insight cards, pinned blockers, suggested replies |
| `Views/BriefViews.swift` | 147 | Brief summary line, documents-in-play row, live "Briefed" card (dashboard + copilot panel) |
| `Views/SettingsCards.swift` | 191 | Settings building blocks: page, titled card, row (optional header tint), tag chip (the landing-page window look) |
| `Views/KnowledgeSettingsView.swift` | 442 | Settings → Knowledge: folders, Use for pills and menu, About line, search, drag to move; `KnowledgeList` pure helpers |
| `Views/MeetingDetailView.swift` | 1790 | Post-call tabs: transcript, insights, report (Write report when there is none); header with About and the note's first lines; receipts actions, bookmarks card/rows; speaker naming popover (a type-to-filter list of every name from `SpeakerNameOptions`; a name another voice has merges them, also on open); `SortedLines` (cached time order + binary-search playing line) |
| `Views/BugReportSheet.swift` | 150 | Bug/idea report form + the corner ladybug button |
| `Views/ReportContentView.swift` | 550 | Report section cards, scorecard rows, talk-ratio bar, prose parser (incl. one-line local reports; knows the meeting's template titles), receipt chips + popover |
| `Views/SentimentStripView.swift` | 60 | Sentiment gauge strip |
| `Views/SettingsView.swift` | 900 | All settings sections and provider keys (Knowledge lives in `KnowledgeSettingsView`) |
| `Views/ProfilesSettingsView.swift` | 770 | Call-profile editor: kinds, gauges, icon picker; read-only list of documents a profile can use; hosts the Report card; Share / Export / Import (button + drop), Saved Versions (restore) |
| `Views/ProfileReportCard.swift` | 360 | Profile editor → Report: report choice menu, sections (title, what goes here, paragraph/bullets/scorecard + criteria, promises), coaching on/off + role + focus, the built-in report offer |
| `Views/ProfileReviewView.swift` | 250 | Review screen for imported files and AI suggestions (source, reason, grouped changes, privacy line, Apply / Save as new / Discard) + the suggestion banner |
| `Views/ProfileShareViews.swift` | 130 | `.parrotprofile` UTType, share-sheet export, Export sheet (what the file holds, its text, Save…), queuing imported files |
| `Views/RewriteReportSheet.swift` | 130 | Meeting page → Rewrite Report… sheet (pick a profile, progress, cancel) and the "Rewritten with…" Undo banner |
| `Views/ProfileMigrationView.swift` | 120 | One-time "Reports can now match each call type" screen after the Profiles 2.0 update: a switch per built-in, backup link |
| `Views/OnboardingView.swift` | 182 | Setup sheet shell: step routing, footer, 600×680; PermissionRow, ModelOption |
| `Views/Onboarding/OnboardingModel.swift` | 81 | Sheet state (mode, path, step, switch, key results); move/decide later/finish |
| `Views/Onboarding/OnboardingParts.swift` | 140 | Shared rows and cards: StepHeader, CopilotHeroCard, DownloadRow, PendingRow, SpeechDownloadRow |
| `Views/Onboarding/WelcomeStep.swift` | 22 | Welcome step |
| `Views/Onboarding/PermissionsStep.swift` | 120 | Permissions step |
| `Views/Onboarding/MeetCopilotStep.swift` | 111 | Meet Copilot step: example call + benefits |
| `Views/Onboarding/CopilotPathStep.swift` | 86 | Private / Balanced / Cloud / Decide later choice |
| `Views/Onboarding/SpeechModelStep.swift` | 82 | Speech model step (pick from languages, past calls and memory; starts download) |
| `Views/Onboarding/CopilotSetupStep.swift` | 164 | Copilot path setup: Ollama install/pull, Claude/Deepgram key fields |
| `Views/Onboarding/KeyCheckField.swift` | 83 | One provider key field + Check key button and result |
| `Views/Onboarding/AutomaticStep.swift` | 104 | In-progress step while a path finishes on its own |
| `Views/Onboarding/AIAppsStep.swift` | 110 | Claude/Cursor/Codex step before Ready (not on the Private path): honest "not private" note, Connect Claude |
| `Views/Onboarding/ReadyStep.swift` | 70 | Final "Ready" screen |
| `Views/ModelDownloadProgressView.swift` | 34 | Whisper model download progress bar |
| `Views/OllamaModelStatusView.swift` | 65 | Settings → Copilot model status, a thin view over OllamaService |
| `Views/AudioImport.swift` | 108 | Drag-drop / file import of existing audio |
| `Views/AppCommands.swift` | 319 | `AppSession`, menu commands, context menus, notifications |
| `Views/MenuBarView.swift` | 223 | Menu bar extra: words-heard line, Turn Assistant On/Off mid-call, next call (Join & Record), profile picker, last call (open/copy report), Ask, X follow/say hi; `MenuBarLabel` draws the parrot + call time + muted mic as one template image; screen recording: Record / Pause / Resume Screen Recording |
| `Views/Theme.swift` | 160 | Single source of colors, fonts, metrics |
| `Views/NudgePill.swift` | 156 | The floating nudge pill (non-activating panel, hidden from screen capture) and the Copilot panel's nudge banner |
| `Views/ScreenVideoPanel.swift` | 190 | Screen recording: the meeting page's screen video at its own shape, no controls of its own; `VideoDriver` follows the audio bar (one seek at a time, play once it lands, correct drift over 1 s) |
| `Views/ToneTimelineCard.swift` | 213 | Report card "How the call went": talk bars, mood line, numbered moments (first 5, then Show all) with Play that turns into Stop |
| `Views/AutomationSettingsViews.swift` | 340 | Login item row, Call Detection (apps + websites to ignore, browser Automation access) + Calendar cards, detected-call banner |
| `Views/AskPageView.swift` | ~330 | Ask Parrot page: saved-chat list, conversation, AI menu, Stop |
| `Views/AskAnswerView.swift` | ~130 | ParrotAvatar + AskAnswerView (answer lines, citation chips, sources) |
| `Views/ConnectionsPrivacySettings.swift` | 255 | Settings → Connections (folder, email, webhook, switch + link to Claude & AI Apps) and → Privacy (lock, redaction, consent, clean-up) |
| `Views/AIAppsPageView.swift` | 440 | Claude & AI Apps page (connect buttons, what apps see, six jobs, activity line), first-connection banner, meeting "Ask Claude" menu, weekly report tip; `AIApps` pure rules |

## Build & non-source

| Path | Purpose |
|---|---|
| `Makefile` | Canonical build: `swift build` + manual `.app` assembly |
| `.github/workflows/ci.yml` | macOS CI: build, `--profile-test`, snapshot renders (artifact), ad-hoc `.app` assembly |
| `project.yml` | xcodegen input; `Parrot.xcodeproj` is generated from it |
| `Package.swift` | SwiftPM deps (WhisperKit, vendored CSpeexDSP) |
| `scripts/release.sh` | Release packaging; mirrors the Makefile's bundle step; builds `Parrot.mcpb` and `server.json`; refuses a version `WhatsNew` doesn't describe and embeds its notes in the appcast |
| `scripts/assemble-help.sh` | Builds the Apple Help Book into the .app from `docs/help/` (both builders call it) |
| `integrations/claude-plugin/` | Claude plugin for the connector directory: `.mcp.json` + `server/launch.sh` (same launcher as the release `.mcpb`, harness-checked), seven skills mirroring the MCP prompts, README, PRIVACY |
| `server.json` | MCP Registry entry, written by `scripts/release.sh` per release (version, `.mcpb` URL, sha256) |
| `docs/help/` | User guide: one HTML set serving GitHub Pages AND the in-app Help menu |
| `Vendor/CSpeexDSP/` | Vendored C echo canceller — do not modify |
| `docs/IMPROVEMENT-ROADMAP.md` | Roadmap + build notes (incl. the Xcode race) |
| `docs/PERFORMANCE.md` | Performance findings |
| `docs/superpowers/` | Design specs and plans |
