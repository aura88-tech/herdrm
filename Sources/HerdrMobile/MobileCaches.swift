import Foundation
import HerdrKit

/// Small on-disk caches in the system's Caches folder (the OS may clear it;
/// nothing here is the only copy of anything). They let the app show the last
/// known list and chat at once while the connection comes up.
enum MobileCache {
    private static let root: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("HerdrM", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A file name made of letters, digits and dashes only.
    static func fileName(_ prefix: String, _ key: String) -> String {
        let safe = key.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" ? Character($0) : "_"
        }
        return prefix + "-" + String(safe) + ".json"
    }

    static func read<T: Decodable>(_ type: T.Type, name: String) -> T? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Writes off the main thread; a failure only means no cache.
    static func write<T: Encodable & Sendable>(_ value: T, name: String, prefix: String, keepNewest: Int) {
        let root = root
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: root.appendingPathComponent(name), options: .atomic)
            trim(prefix: prefix, keepNewest: keepNewest, in: root)
        }
    }

    private static func trim(prefix: String, keepNewest: Int, in root: URL) {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let mine = urls.filter { $0.lastPathComponent.hasPrefix(prefix + "-") }
        guard mine.count > keepNewest else { return }
        let dated = mine.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return (url, date)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(keepNewest) {
            try? manager.removeItem(at: url)
        }
    }
}

/// The last server snapshot, so the list is on screen before the connection is.
struct CachedSnapshot: Codable, Sendable {
    let savedAt: Date
    let snapshot: SessionSnapshot
    /// Last transcript write per pane (unix seconds); absent in older caches.
    /// When each agent last really did something (from its transcript's own
    /// timestamps). A new name: older caches held file modification times.
    var lastActivity: [String: Double]? = nil

    static func name(for deviceID: UUID) -> String {
        MobileCache.fileName("snapshot", deviceID.uuidString)
    }
}

/// The tail of an agent's transcript as last read, so a chat opens with its
/// history and then only fetches what is new.
struct CachedTranscript: Codable, Sendable {
    let sessionID: String
    let path: String
    /// Offset in the file of `body`'s first byte.
    let start: Int
    let body: Data

    static func name(for key: String) -> String {
        MobileCache.fileName("chat", key)
    }
}
