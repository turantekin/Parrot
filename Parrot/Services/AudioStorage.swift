import Foundation

/// Where recordings live (#160): the built-in folder in the container, or a
/// folder the user chose, plus an optional archive folder for clean-up.
/// Both are security-scoped bookmarks; their scopes are opened once at launch
/// and kept for the app's life, so every reader works with plain paths.
enum AudioStorage {
    static let folderKey = "audioFolderBookmark"
    static let archiveKey = "audioArchiveBookmark"

    /// Resolved at launch (`openScopes`) or when chosen; nil = built-in.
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

    /// Call before anything reads a stored path (launch recovery included).
    static func openScopes() {
        chosenFolder = resolve(folderKey)
        archive = resolve(archiveKey)
    }

    static func setFolder(_ url: URL) throws {
        try save(url, key: folderKey)
        chosenFolder = url
        _ = url.startAccessingSecurityScopedResource()
    }

    static func clearFolder() {
        UserDefaults.standard.removeObject(forKey: folderKey)
        chosenFolder = nil
    }

    static func setArchive(_ url: URL) throws {
        try save(url, key: archiveKey)
        archive = url
        _ = url.startAccessingSecurityScopedResource()
    }

    static func clearArchive() {
        UserDefaults.standard.removeObject(forKey: archiveKey)
        archive = nil
    }

    private static func save(_ url: URL, key: String) throws {
        let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: key)
    }

    // ponytail: scope opened once and never stopped; the folder is in use for
    // the app's whole life (recording, playback, clean-up).
    private static func resolve(_ key: String) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        if stale { try? save(url, key: key) }
        return url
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

    /// Copies a file and checks the copy is whole; leaves no partial copy behind.
    static func copyVerified(from: String, to: String) throws {
        let fm = FileManager.default
        do {
            try fm.copyItem(atPath: from, toPath: to)
            let a = try fm.attributesOfItem(atPath: from)[.size] as? Int64
            let b = try fm.attributesOfItem(atPath: to)[.size] as? Int64
            guard a != nil, a == b else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? fm.removeItem(atPath: to)
            throw error
        }
    }
}
