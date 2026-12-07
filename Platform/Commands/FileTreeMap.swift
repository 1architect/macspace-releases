import Darwin
import Foundation

/// Allocated file sizes grouped by the first path component below a directory. This is descriptive, not a claim that deleting an
/// item would free its full size: APFS clones can share blocks with files elsewhere.
public struct FileTreeMap: Sendable {
    public struct Item: Sendable {
        public let name: String
        public let path: String
        public internal(set) var bytes: UInt64
        public let isDirectory: Bool
    }

    public let items: [Item]
    public let unreadableFolders: Int
    public let cloudFolders: Int

    /// Uses the same batched directory reader as the storage meter, but retains one sum for each immediate child. The walker never
    /// follows symlinks or crosses filesystems; cloud-only directories are not opened. Cancellation stops descending into new folders.
    public static func scan(_ path: String, onUpdate: ((FileTreeMap) -> Void)? = nil) throws -> FileTreeMap {
        try Task.checkCancellation()
        var root = stat()
        guard lstat(path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR,
              root.st_flags & UInt32(SF_DATALESS) == 0 else {
            return FileTreeMap(items: [], unreadableFolders: 1, cloudFolders: 0)
        }
        struct Partial {
            var items: [String: Item] = [:]
            var hardLinks: Set<UInt64> = []
            var cloneFamilies: Set<UInt64> = []
            var cloudFolders = 0
            var otherVolumes = 0
            var group: String?
        }
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let prefixLength = prefix.count
        let device = root.st_dev
        let clock = ContinuousClock()
        var nextUpdate = clock.now
        var visited = 0
        let result = DirectoryWalk.walk(path, extended: true, initial: Partial(), willListFolder: { partial, folder in
            // Resolve the first path component once per directory. The ordinary files beneath it need no path string.
            let first = folder.dropFirst(prefixLength).split(separator: "/", maxSplits: 1).first
            partial.group = first.map(String.init)
        }) { partial, makePath, entry in
            if Task.isCancelled { return .skip }
            if let onUpdate {
                visited += 1
                if visited.isMultiple(of: 128), clock.now >= nextUpdate {
                    onUpdate(FileTreeMap(items: Array(partial.items.values), unreadableFolders: partial.otherVolumes,
                                         cloudFolders: partial.cloudFolders))
                    nextUpdate = clock.now.advanced(by: .milliseconds(500))
                }
            }
            if entry.device != device {
                if entry.isDirectory { partial.otherVolumes += 1 }
                return .skip
            }
            if entry.isDirectory && entry.isDataless {
                partial.cloudFolders += 1
                return .skip
            }
            guard entry.isDirectory || entry.isRegularFile else { return .skip }
            let name: String
            if let group = partial.group {
                name = group
            } else {
                name = String(makePath().dropFirst(prefixLength))
                partial.items[name] = Item(name: name, path: prefix + name, bytes: 0, isDirectory: entry.isDirectory)
            }
            if entry.isDirectory { return .descend }
            if entry.linkCount > 1, let inode = HardLinks.inode(makePath()), !partial.hardLinks.insert(inode).inserted { return .skip }
            var bytes = entry.allocatedBytes
            if entry.cloneFamily != 0, !partial.cloneFamilies.insert(entry.cloneFamily).inserted {
                bytes = min(bytes, entry.privateBytes)
            }
            partial.items[name]?.bytes += bytes
            return .skip
        }
        try Task.checkCancellation()
        return FileTreeMap(items: Array(result.state.items.values), unreadableFolders: result.unreadable + result.state.otherVolumes,
                           cloudFolders: result.state.cloudFolders)
    }
}
