import Foundation
import Darwin

struct SettingsStore {
    let folder: URL
    private var settings: URL { folder.appending(path: "settings.json") }
    private let files = FileManager.default

    func prepare() throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try files.attributesOfItem(atPath: folder.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw DeskError("Недоступна папка настроек.")
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    func read() throws -> Preferences? {
        let bytes: Data
        do { bytes = try Data(contentsOf: settings) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        var prefs = try JSONDecoder().decode(Preferences.self, from: bytes)
        let original = prefs.columns
        try prefs.validate()
        if prefs.columns != original { try write(prefs) }
        return prefs
    }

    func write(_ prefs: Preferences) throws {
        try JSONEncoder().encode(prefs).write(to: settings, options: .atomic)
    }

    func backupIfPresent() throws {
        let destination = folder.appending(path: "settings-\(UUID()).backup")
        let bytes: Data
        do { bytes = try Data(contentsOf: settings) }
        catch CocoaError.fileReadNoSuchFile { return }
        try bytes.write(to: destination, options: .withoutOverwriting)
    }

    func removeLegacyCache() throws {
        try removeFiles(includePreferences: false)
    }

    func removeAppData() throws {
        try removeFiles(includePreferences: true)
        // rmdir only removes an empty directory, even if a new file arrives during cleanup.
        if rmdir(folder.path) != 0 && errno != ENOENT && errno != ENOTEMPTY {
            throw DeskError("Не удалось удалить папку настроек.")
        }
    }

    private func removeFiles(includePreferences: Bool) throws {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try files.attributesOfItem(atPath: folder.path) }
        catch CocoaError.fileReadNoSuchFile where includePreferences { return }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw DeskError("Папка настроек недоступна.")
        }
        let urls = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        var failed = false
        for url in urls {
            let name = url.lastPathComponent
            let isPreference = name == "settings.json" || isBackup(name)
            guard isLegacyCache(url) || (includePreferences && isPreference) else { continue }
            // Never recurse into a directory or follow a link at a matching path.
            if unlink(url.path) != 0 && errno != ENOENT { failed = true }
        }
        if failed { throw DeskError("Не все файлы TrackerDesk удалены.") }
    }

    private func isBackup(_ name: String) -> Bool {
        guard name.hasPrefix("settings-"), name.hasSuffix(".backup") else { return false }
        let id = name.dropFirst("settings-".count).dropLast(".backup".count)
        return id.count == 36 && UUID(uuidString: String(id)) != nil
    }

    // Only 1.2 and earlier wrote snapshots, named <scope UUID>-<column UUID>.json.
    private func isLegacyCache(_ url: URL) -> Bool {
        guard url.pathExtension == "json" else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.count == 73 && stem.dropFirst(36).first == "-" &&
            UUID(uuidString: String(stem.prefix(36))) != nil &&
            UUID(uuidString: String(stem.suffix(36))) != nil
    }
}
