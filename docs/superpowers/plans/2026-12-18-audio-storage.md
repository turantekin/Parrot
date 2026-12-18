# Audio Storage (#160) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Parrot manages its own audio storage: finished calls are compressed in place, the audio folder can be changed, and old audio can be moved to an archive folder instead of deleted.

**Architecture:** One new service, `AudioCompressor`, re-encodes a finished track to Opus in a `.caf` at the same path, so every reader (AVAudioFile, AVAudioPlayer, WhisperKit, FluidAudio, AVURLAsset) keeps working unchanged. One new store, `AudioStorage`, owns the chosen folder and the archive folder as security-scoped bookmarks, opens both scopes once at launch for the app's lifetime, and moves files with copy, check, update path, then delete. `AudioCaptureManager.storageDirectory()` is the single place the folder is decided (4 callers), so it delegates to `AudioStorage`.

**Tech Stack:** Swift 5 / SwiftUI / SwiftData, AVFAudio (`AVAudioFile` Opus writer), security-scoped bookmarks, `--profile-test` harness.

**Spec:** [issue #160](https://github.com/turantekin/Parrot/issues/160) (the reporter's proposal, measurements and suggested settings). Feasibility checked 2026-12-18: `AVAudioFile` writes Opus 24 kbps 16 kHz mono in `.caf` inside the app's own code; 10 min of Parrot-format PCM went from 37.5 MB to 2 MB in 3.8 s, read back with identical frame count, seeked to the last minute, and opened in `AVAudioPlayer`.

## Owner decisions (defaults taken 2026-12-18; change here before starting)

The question to the owner failed to send, so these are the recommended answers. Change any line and the matching task.

1. **Old recordings are compressed only when the user clicks** "Compress existing recordings". New calls are compressed automatically (setting on by default).
2. **Changing the audio folder moves existing recordings** into it and updates each meeting.
3. **Archiving is off by default.** Clean-up keeps its current default (Never); "Move to archive folder" is a choice beside "Delete".
4. One compression level (Opus 24 kbps). The reporter's "Higher quality 48 kbps" choice is left out until someone asks.

## Global Constraints

- macOS 14.0+. No new dependencies.
- Never touch a meeting whose `status` is `.recording` or `.processing`, or the current recording. Compression never runs while `isRecording` (it would compete with live transcription); a running batch stops at the next file when a call starts.
- Compress only linear-PCM files (`kAudioFormatLinearPCM`). Imports (`import_*.m4a/.mp3`) and already-compressed files are skipped.
- Write to a temp file in the **same folder**, close the writer before reading it back (an open `AVAudioFile` writer reads as 0 frames), verify, then `FileManager.replaceItemAt`. The original is never removed before the copy is verified.
- Moves are copy, verify size, update the meeting's path, save, then delete the original. A crash at any point leaves a working meeting.
- Styles from `Theme.swift`; copy is short plain English; no hardcoded colors or paddings.
- Build and test with `make` / `make test`, never Xcode. Edit `project.yml`, never the pbxproj (new files under `Parrot/` are picked up by `swift build`; run `make xcode` once at the end).
- Branch `claude/audio-storage` off `master`. One PR. Real-app testing on a store copy only (memory: real-app test recipe), never on the owner's live store.

## Review Focus

1. **Chosen folder unavailable at launch** (external drive unplugged, bookmark stale). Today `finishRecoveryWork` (`RecordingManager.swift:228`) clears a meeting's paths when its audio won't open, so a missing folder would wipe paths for good. Expect: paths kept, player shows "Audio not available", new recordings fall back to the built-in folder. Test in Task 4.
2. **Compressing a file that is open elsewhere** (player open on that meeting, Detect speakers running). Expect: the reader keeps the old inode and finishes; next open reads the Opus file. `replaceItemAt` is a rename, so this holds; Task 2 tests a reader open across the swap.
3. **Encoder output shorter than the source** (last partial Opus packet). Expect: accepted if within one packet (320 frames), otherwise the original is kept and the meeting is marked so it is not retried every hour. Test in Task 1.
4. **Archive folder in iCloud Drive with the file evicted** (dataless). Expect: `fileExists` is true and the player triggers the download; Parrot must not treat it as missing and must not re-archive it. Test in Task 5 via the "already in archive" rule.
5. **Export Video with Audio on compressed audio.** Expect: the HEVC/AAC encode works; the passthrough `.mov` fallback may refuse Opus, in which case the fallback re-encodes audio to AAC. Checked in Task 3.

---

### Task 1: AudioCompressor

**Files:**
- Create: `Parrot/Services/AudioCompressor.swift`
- Create: `Parrot/ProfileTest+Storage.swift`
- Modify: `Parrot/ProfileTest.swift` (call `testAudioCompressor()` from `run()`, next to `testScreenRecorder()`)
- Modify: `FILEMAP.md`

**Interfaces:**
- Produces:
  - `enum AudioCompressor`
  - `static func needsCompression(_ url: URL) -> Bool`: file exists and its `fileFormat.settings[AVFormatIDKey]` is `kAudioFormatLinearPCM`.
  - `static func compress(_ url: URL) throws -> Saved` where `struct Saved { let before: Int64; let after: Int64 }` (bytes). Throws `CompressError.verifyFailed` and leaves the original untouched when the check fails.
  - `static let settings: [String: Any]` = `[AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24000]`. A source that isn't 16 kHz mono keeps its own rate and channel count.
  - `static func framesMatch(source: AVAudioFramePosition, output: AVAudioFramePosition) -> Bool`: `abs(source - output) <= 320`.

- [ ] **Step 1: Write the failing checks** in `ProfileTest+Storage.swift`, `testAudioCompressor()`. Write a 30 s Float32 16 kHz mono `.caf` (tone plus noise) to a temp folder, then:
  - `check("compress: PCM needs it", AudioCompressor.needsCompression(url))`
  - `let saved = try AudioCompressor.compress(url)`; `check("compress: smaller", saved.after * 10 < saved.before)`
  - `check("compress: same path, Opus inside", AVAudioFile(forReading: url).fileFormat.settings[AVFormatIDKey] as? UInt32 == kAudioFormatOpus)`
  - `check("compress: frames kept", AudioCompressor.framesMatch(source: 480_000, output: AVAudioFile(forReading: url).length))`
  - `check("compress: done twice is a no-op", !AudioCompressor.needsCompression(url))`
  - `check("compress: an m4a is left alone", !AudioCompressor.needsCompression(m4aURL))` (write the m4a with `kAudioFormatMPEG4AAC`)
  - `check("compress: frames within a packet", AudioCompressor.framesMatch(source: 1000, output: 700) && !AudioCompressor.framesMatch(source: 1000, output: 600))`
  - `check("compress: no temp file left", folder contents == [url])`
- [ ] **Step 2: Run** `make test 2>&1 | grep -E "compress:|FAIL"`. Expected: build fails (no `AudioCompressor`).
- [ ] **Step 3: Implement** `AudioCompressor`. Read in 2^16-frame chunks into the writer, writer inside a `do {}` scope (or `close()` on macOS 15+) so it is finalized; temp name `.<name>.compressing.caf` in the same folder; verify with `framesMatch` plus one full decode pass (read to the end without error); then `replaceItemAt(url, withItemAt: temp)`. Delete the temp file on every error path.
- [ ] **Step 4: Run** `make test`. Expected: all `compress:` checks PASS, total failures 0.
- [ ] **Step 5: Commit** `git add Parrot/Services/AudioCompressor.swift Parrot/ProfileTest+Storage.swift Parrot/ProfileTest.swift FILEMAP.md && git commit -m "Storage: compress a finished track in place (Opus in .caf)"`

### Task 2: Compress after each call, and the "Compress existing" button

**Files:**
- Create: `Parrot/Services/RecordingManager+Storage.swift`
- Modify: `Parrot/Services/RecordingManager+Memory.swift` (`meetingFinished`: after `afterCallActions`, call `compressAfterCall(meeting)`)
- Modify: `Parrot/Models/Meeting.swift` (add `var audioCompressFailed: Bool = false`, defaulted so SwiftData migrates lightly)
- Modify: `Parrot/Views/SettingsView.swift` (Storage card)
- Modify: `Parrot/ProfileTest+Storage.swift`, `FILEMAP.md`

**Interfaces:**
- Consumes: `AudioCompressor.needsCompression`, `AudioCompressor.compress`.
- Produces:
  - `static let compressKey = "compressAudioAfterCall"` (Bool, default `true` via `object(forKey:) as? Bool ?? true`).
  - `func compressAfterCall(_ meeting: Meeting)`: if the setting is on, queues the meeting's system and mic tracks.
  - `func compressExisting()`: queues every `.done`/`.failed` meeting with an uncompressed track.
  - `@Observable` state on RecordingManager: `storageProgress: (label: String, done: Int, total: Int)?` (shared with moving in Task 4) and `uncompressedBytes: Int64` (sum of sizes of tracks that `needsCompression`, refreshed when the Storage page opens).
  - `nonisolated static func tracksToCompress(_ items: [StorageItem]) -> [String]` where `struct StorageItem { let status: MeetingStatus; let paths: [String]; let isCurrent: Bool; let failed: Bool }`: the pure selection rule.

- [ ] **Step 1: Failing checks** for `tracksToCompress`: `.processing` skipped; current recording skipped; `failed == true` skipped; empty paths skipped; a `.done` meeting with two paths gives both, in order.
- [ ] **Step 2: Run** `make test`. Expected: build fails.
- [ ] **Step 3: Implement.** One serial `Task(priority: .utility)` works through a queue of paths, one file at a time, off the main actor; it checks `isRecording` before each file and stops if a call has started (the queue is rebuilt on the next `compressExisting` or the next finished call). On `verifyFailed`, set `audioCompressFailed = true` and log `Parrot: compression skipped <file>: <reason>`. After a batch, log total bytes saved.
- [ ] **Step 4: Settings → Storage**, under the folder row: `SettingsToggleRow(title: "Compress recordings after each call", detail: "Speech-quality audio, about 25 times smaller. Transcripts are not affected.", isOn:)`. Below it, only when `uncompressedBytes > 0`: label "Older recordings use \(ByteCountFormatter) uncompressed." and button "Compress Now". While running, show "Compressing \(done) of \(total)…" instead of the button.
- [ ] **Step 5: Add a reader-across-swap check**: open an `AVAudioFile` on a PCM track, compress the path, read the whole old handle; `check("compress: an open reader finishes on the old file", framesRead == 480_000)`.
- [ ] **Step 6: Run** `make test`; then `make run` on a store copy (memory: real-app test recipe), record a 2-minute call, confirm in Console the "compressed" log line and that play, seek, Detect speakers and Write report still work on that meeting.
- [ ] **Step 7: Commit** `git commit -m "Storage: compress after each call, Compress Now for older recordings"`

### Task 3: Screen video export with compressed audio

**Files:**
- Modify: `Parrot/Services/ScreenVideoExport.swift` (only if Step 1 fails)

- [ ] **Step 1: Run** the real export on a store copy with a screen-recorded meeting whose tracks were compressed in Task 2. Expected: an `.mp4` in Downloads with both voices. Then force the fallback (temporarily make the HEVC session fail) and check the passthrough `.mov`.
- [ ] **Step 2: If the passthrough refuses Opus**, make the fallback use `AVAssetExportPresetAppleM4A`-style AAC audio with passthrough video (`AVAssetExportSession` with `outputFileType: .mov`, audio mix kept). No change if Step 1 passed.
- [ ] **Step 3: Commit** (only if changed) `git commit -m "Screen export: re-encode Opus audio in the fallback"`

### Task 4: Choose the audio folder

**Files:**
- Create: `Parrot/Services/AudioStorage.swift`
- Modify: `Parrot/Services/AudioCaptureManager.swift` (`storageDirectory()` returns `AudioStorage.directory()`)
- Modify: `Parrot/Services/RecordingManager.swift` (`prepare`: call `AudioStorage.openScopes()` before `recoverInterruptedRecordings`; `finishRecoveryWork`: clear paths only when the file exists and won't open)
- Modify: `Parrot/Services/RecordingManager+Storage.swift` (`moveAudio(to:)`)
- Modify: `Parrot/Views/SettingsView.swift`, `Parrot/Views/MeetingDetailView.swift`
- Modify: `Parrot/ProfileTest+Storage.swift`, `FILEMAP.md`

**Interfaces:**
- Produces:
  - `enum AudioStorage` with `static let folderKey = "audioFolderBookmark"`, `static let archiveKey = "audioArchiveBookmark"` (archive used in Task 5).
  - `static func builtIn() -> URL`: today's `Application Support/Parrot/Audio`.
  - `static func directory() -> URL`: the chosen folder if its bookmark resolves and is reachable, else `builtIn()`.
  - `static var usingFallback: Bool`: a folder is chosen but unreachable (Settings and the player say so).
  - `static func openScopes()`: resolves both bookmarks and calls `startAccessingSecurityScopedResource()` once each, kept for the app's life (refreshes stale bookmarks the way `ExportFolder.resolve` does).
  - `static func setFolder(_ url: URL) throws`, `static func clearFolder()` (back to built-in).
  - `nonisolated static func plannedMoves(paths: [String], into folder: URL) -> [(from: String, to: String)]`: every path not already inside `folder`; a name clash gets ` 2`, ` 3` before the extension.
  - `func moveAudio(to folder: URL) async -> (moved: Int, failed: Int)` on RecordingManager: for each `.done`/`.failed` meeting (never the current recording), each of system, mic, screen video: copy, check size matches, set path, save, delete the original. Built on `func relocate(_ meeting: Meeting, into folder: URL) throws` (also used by Task 5). Progress through `storageProgress` from Task 2.

- [ ] **Step 1: Failing checks:** `plannedMoves` skips paths already inside the folder; renames a clash to `name 2.caf`; `directory()` returns `builtIn()` with no bookmark; `finishRecoveryWork`'s rule extracted as `nonisolated static func shouldDropAudioPaths(fileExists: Bool, opens: Bool) -> Bool`: `check("recovery: missing file keeps paths", !shouldDropAudioPaths(fileExists: false, opens: false))`, `check("recovery: broken file drops paths", shouldDropAudioPaths(fileExists: true, opens: false))`.
- [ ] **Step 2: Run** `make test`. Expected: build fails.
- [ ] **Step 3: Implement** `AudioStorage`, the recovery rule, and `moveAudio`. Imports (`importDestination`) and screen recordings already call `storageDirectory()`, so they follow the chosen folder with no further change.
- [ ] **Step 4: Settings → Storage** folder row: buttons "Change…" (NSOpenPanel, folders only, "Choose" prompt) and "Show in Finder"; after a pick, sheet text "Move \(n) recordings (\(size)) to this folder?" with "Move" / "Cancel"; a "Use Default Folder" link when a folder is chosen. When `usingFallback`: red secondary text "Can't reach \(folder name). New recordings go to the built-in folder."
- [ ] **Step 5: Player**: when a path is set but the file is missing, show "Audio not available. It may be on a drive that isn't connected." with "Show Folder". No player controls.
- [ ] **Step 6: Run** `make test`; then on a store copy: pick a folder on another volume (or a disk image), move, play two old meetings, record a new call, unmount the image and relaunch (expect fallback text and the missing-audio message, paths kept), remount and relaunch (everything plays).
- [ ] **Step 7: Commit** `git commit -m "Storage: choose the audio folder and move recordings into it"`

### Task 5: Archive instead of delete

**Files:**
- Modify: `Parrot/Services/Retention.swift`
- Modify: `Parrot/Services/RecordingManager+Privacy.swift` (`applyRetention`)
- Modify: `Parrot/Views/ConnectionsPrivacySettings.swift` (clean-up card)
- Modify: `Parrot/ProfileTest+Storage.swift` (and the existing retention checks in `ProfileTest.swift` if `Item` gains a field), `FILEMAP.md`

**Interfaces:**
- Consumes: `AudioStorage.archiveKey`, `AudioStorage.openScopes()`, `relocate(_:into:)` from Task 4.
- Produces:
  - `Retention.audioActionKey = "retentionAudioAction"`, `enum AudioAction: String { case delete, archive }`, default `.delete` (today's behaviour).
  - `Retention.Item` gains `let archived: Bool` (every audio path is inside the archive folder). `due` never lists an archived item for audio.
  - `static func archiveFolder() -> URL?` on `AudioStorage`.

- [ ] **Step 1: Failing checks:** an old item with `archived: true` is not due for audio; an old item with `archived: false` is; the meeting rule (whole meeting deleted) still wins over archiving; `audioDays == 0` lists nothing, as today.
- [ ] **Step 2: Run** `make test`. Expected: build fails on the new `Item` field.
- [ ] **Step 3: Implement.** In `applyRetention`, for due audio: action `.archive` with an archive folder that resolves → `relocate(m, into: archive)`; with no reachable archive folder → do nothing and log it (never fall back to deleting). Action `.delete` → today's code.
- [ ] **Step 4: Clean-up card:** under "Call audio" add a picker "Then" with "Delete it" / "Move it to a folder"; when "Move" is chosen, a folder row with "Choose…" and the folder name. Footnote: "Transcripts and reports stay in Parrot either way."
- [ ] **Step 5: Run** `make test`; on a store copy set 7 days + Move, choose an iCloud Drive folder, press the existing "Clean up now" button, play an archived meeting (it downloads if evicted), run clean-up again (nothing moves twice).
- [ ] **Step 6: Commit** `git commit -m "Clean-up: move old audio to an archive folder instead of deleting"`

### Task 6: Docs, project file, PR

- [ ] **Step 1:** `make xcode` (new files into the Xcode project), `make test`, `make`.
- [ ] **Step 2:** Help page for Storage under `docs/help` (the release-docs skill does this at release time; here only the facts: what is compressed, that transcripts are unaffected, how to move and archive).
- [ ] **Step 3:** Push `claude/audio-storage`, open the PR ("Storage: compress, choose folder, archive (#160)"), list what was and wasn't tested in the real app. Offer @prethip a test build on #160 only after the owner says so.

## Not in this plan

- A quality picker (48 kbps). Add if anyone asks.
- Compressing screen videos (already HEVC).
- Cloud backup of transcripts (that is #163).
