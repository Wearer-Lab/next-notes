import Foundation

/// Minimal metadata fingerprint for a file tracked in the local file index.
public struct FileIndexFingerprint: Equatable, Sendable {
    public let mtime: Double
    public let size: Int64

    public init(mtime: Double, size: Int64) {
        self.mtime = mtime
        self.size = size
    }
}

/// Incremental diff between the previously indexed files under a root and a fresh scan.
public struct FileIndexDiff<Entry: Sendable>: Sendable {
    public let pathsToDelete: [String]
    public let toUpdate: [Entry]
    public let toInsert: [Entry]
    public let unchangedCount: Int

    public init(
        pathsToDelete: [String],
        toUpdate: [Entry],
        toInsert: [Entry],
        unchangedCount: Int
    ) {
        self.pathsToDelete = pathsToDelete
        self.toUpdate = toUpdate
        self.toInsert = toInsert
        self.unchangedCount = unchangedCount
    }

    public var hasChanges: Bool {
        !pathsToDelete.isEmpty || !toUpdate.isEmpty || !toInsert.isEmpty
    }
}

/// Computes an incremental `(path, mtime, size)` diff so unchanged files do not trigger
/// SQLite row deletions or reinsertions during periodic crawls.
public enum FileIndexDiffer {
    public static func diff<Entry: Sendable>(
        existing: [String: FileIndexFingerprint],
        scanned: [Entry],
        path: (Entry) -> String,
        fingerprint: (Entry) -> FileIndexFingerprint
    ) -> FileIndexDiff<Entry> {
        var remaining = existing
        var toInsert: [Entry] = []
        var toUpdate: [Entry] = []
        var unchangedCount = 0

        for entry in scanned {
            let entryPath = path(entry)
            let fp = fingerprint(entry)
            if let prior = remaining.removeValue(forKey: entryPath) {
                if prior == fp {
                    unchangedCount += 1
                } else {
                    toUpdate.append(entry)
                }
            } else {
                toInsert.append(entry)
            }
        }

        let pathsToDelete = remaining.keys.sorted()
        return FileIndexDiff(
            pathsToDelete: pathsToDelete,
            toUpdate: toUpdate,
            toInsert: toInsert,
            unchangedCount: unchangedCount
        )
    }
}
