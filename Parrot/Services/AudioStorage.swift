import AppKit
import Foundation

/// Where recordings live (#160): the built-in folder in the container, or a
/// folder the user chose, plus an optional archive folder for clean-up.
/// Both are security-scoped bookmarks; their scopes are opened once at launch
/// and kept for the app's life, so every reader works with plain paths.
enum AudioStorage {
    static let folderKey = "audioFolderBookmark"
    static let archiveKey = "audioArchiveBookmark"
    /// Every folder ever chosen (audio or archive), by path. Leaving a folder
    /// keeps its bookmark: meetings that stayed there (a drive that wasn't
    /// connected, a file that didn't move) can still be opened later.
    static let knownKey = "audioFolderBookmarks"

    /// Set at launch (`openScopes`) or when chosen; nil = none chosen. A folder
    /// that can't be reached is still here, by its last path: forgetting the
    /// archive would make its recordings look unarchived to clean-up.
    nonisolated(unsafe) private static var chosenFolder: URL?
    nonisolated(unsafe) private static var archive: URL?

    static func builtIn() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Parrot/Audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Where new recordings and imports go.
    static func directory() -> URL { directory(chosen: chosenFolder) }

    /// The chosen folder while it's reachable (a drive can be unplugged), else built-in.
    static func directory(chosen: URL?) -> URL {
        guard let chosen, isReachable(chosen) else { return builtIn() }
        return chosen
    }

    /// A folder is chosen, but it can't be reached right now.
    static var usingFallback: Bool {
        if let chosenFolder { return !isReachable(chosenFolder) }
        return UserDefaults.standard.data(forKey: folderKey) != nil
    }

    static var chosen: URL? { chosenFolder }
    static func archiveFolder() -> URL? { archive.flatMap { isReachable($0) ? $0 : nil } }
    static var archiveChosen: URL? { archive }

    private static func isReachable(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Never mounts: finding a folder on an unplugged disk image or a network
    /// drive would otherwise mount it, or ask for a password, at launch.
    static let resolveOptions: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutMounting]

    /// Call before anything reads a stored path (launch recovery included),
    /// and again when a drive is connected.
    static func openScopes(defaults: UserDefaults = .standard) {
        _ = rememberedFolders(defaults: defaults)
        chosenFolder = folder(folderKey, defaults: defaults)
        archive = folder(archiveKey, defaults: defaults)
    }

    /// The folder stored under `key`, opened if it can be reached, else just its last path.
    private static func folder(_ key: String, defaults: UserDefaults) -> URL? {
        guard let data = defaults.data(forKey: key) else { return nil }
        if let url = resolve(data, key: key, defaults: defaults) { return url }
        return URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?.path
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Reopens the folders when a drive is connected while Parrot runs.
    static let watchDrives: Void = {
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in openScopes() }
    }()

    static func setFolder(_ url: URL, defaults: UserDefaults = .standard) throws {
        try save(url, key: folderKey, defaults: defaults)
        chosenFolder = url
        _ = url.startAccessingSecurityScopedResource()
    }

    /// Back to the built-in folder. The old folder's bookmark stays known.
    static func clearFolder(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: folderKey)
        chosenFolder = nil
    }

    static func setArchive(_ url: URL, defaults: UserDefaults = .standard) throws {
        try save(url, key: archiveKey, defaults: defaults)
        archive = url
        _ = url.startAccessingSecurityScopedResource()
    }

    /// Opens every folder Parrot was ever given, and returns them.
    // ponytail: bookmarks are never pruned (a few hundred bytes each); prune
    // when a folder no meeting uses anymore becomes a real list.
    static func rememberedFolders(defaults: UserDefaults = .standard) -> [URL] {
        let known = defaults.dictionary(forKey: knownKey) as? [String: Data] ?? [:]
        return known.values.compactMap { resolve($0, key: nil, defaults: defaults) }
    }

    private static func save(_ url: URL, key: String, defaults: UserDefaults) throws {
        let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(data, forKey: key)
        var known = defaults.dictionary(forKey: knownKey) as? [String: Data] ?? [:]
        known[url.standardizedFileURL.path] = data
        defaults.set(known, forKey: knownKey)
    }

    // ponytail: scope opened once and never stopped; the folder is in use for
    // the app's whole life (recording, playback, clean-up).
    private static func resolve(_ data: Data?, key: String?, defaults: UserDefaults) -> URL? {
        guard let data else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: resolveOptions,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        if stale, let key { try? save(url, key: key, defaults: defaults) }
        return url
    }

    /// In iCloud Drive and not downloaded: opening it would download it all.
    static func isOffloaded(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true else { return false }
        return values.ubiquitousItemDownloadingStatus != .current
    }

    /// Any of a meeting's tracks: iCloud offloads files one by one.
    static func anyOffloaded(_ paths: [String?], isOffloaded: (URL) -> Bool = isOffloaded) -> Bool {
        paths.compactMap { $0?.nilIfEmpty }.contains { isOffloaded(URL(fileURLWithPath: $0)) }
    }

    /// The paths that aren't in the archive folder: archived audio stays out
    /// of folder moves and compression (an iCloud archive may have offloaded
    /// it, and reading it would download it all).
    static func localPaths(_ paths: [String], archive: URL?) -> [String] {
        paths.filter { $0.isEmpty || !Retention.isArchived(paths: [$0], archive: archive) }
    }

    // MARK: Moving

    /// Where each file would go: paths already inside `folder` and empty
    /// paths stay put; a name that's taken (on disk or earlier in this batch)
    /// gets " 2", " 3" before the extension.
    static func plannedMoves(paths: [String], into folder: URL) -> [(from: String, to: String)] {
        let prefix = folder.standardizedFileURL.path + "/"
        var taken = Set<String>()
        var moves: [(from: String, to: String)] = []
        for path in paths where !path.isEmpty && !URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(prefix) {
            let name = (path as NSString).lastPathComponent
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var candidate = folder.appendingPathComponent(name).path
            var n = 2
            while taken.contains(candidate) || FileManager.default.fileExists(atPath: candidate) {
                let numbered = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
                candidate = folder.appendingPathComponent(numbered).path
                n += 1
            }
            taken.insert(candidate)
            moves.append((path, candidate))
        }
        return moves
    }

    /// Copies a file and checks the copy is whole; leaves no partial copy
    /// behind. It copies under a name of its own, then renames: `to` may have
    /// been taken since the move was planned (iCloud sync), and that file
    /// isn't ours to overwrite or remove. The rename fails if it's there.
    static func copyVerified(from: String, to: String) throws {
        let fm = FileManager.default
        let temp = ((to as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".\(UUID().uuidString).copying")
        do {
            try fm.copyItem(atPath: from, toPath: temp)
            let a = try fm.attributesOfItem(atPath: from)[.size] as? Int64
            let b = try fm.attributesOfItem(atPath: temp)[.size] as? Int64
            guard a != nil, a == b else { throw CocoaError(.fileWriteUnknown) }
            try fm.moveItem(atPath: temp, toPath: to)
        } catch {
            try? fm.removeItem(atPath: temp)
            throw error
        }
    }
}
