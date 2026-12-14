import Darwin
import Foundation
import Synchronization

/// Walks a folder tree with `getattrlistbulk`: one system call returns a batch of a folder's entries with every attribute the
/// sizers need (type, device, flags, link count, sizes, and on request the clone family, private size and extended flags).
/// Given a `ScanPool`, idle workers of the pool take folders of the tree as they are found.
public enum DirectoryWalk {
    public struct Entry {
        public let type: UInt32
        public let device: Int32
        /// `st_flags` (`SF_DATALESS` for a folder still in the cloud).
        public let flags: UInt32
        public let ownerUID: UInt32
        /// Whether the batch returned the owner and flags needed to reuse directory metadata.
        public let hasDirectoryMetadata: Bool
        public let linkCount: UInt32
        public let logicalBytes: UInt64
        public let allocatedBytes: UInt64
        public let modifiedAt: Date?
        /// Only when the walk asks for them (`extended`): 0 otherwise.
        public let cloneFamily: UInt64
        public let privateBytes: UInt64
        public let extendedFlags: UInt64
        /// Exact leaf-name suffix for application exclusion, without constructing a full path.
        public let hasApplicationSuffix: Bool
        /// Whether the leaf is named Info.plist.
        public let isBundleInfo: Bool

        public var isDirectory: Bool { type == UInt32(VDIR.rawValue) }
        public var isRegularFile: Bool { type == UInt32(VREG.rawValue) }
        public var isDataless: Bool { flags & UInt32(SF_DATALESS) != 0 }
    }

    /// Streams one directory in a fixed-size native buffer. No NSURL array or per-file stat call is created.
    @discardableResult
    public static func entries(at path: String, includingModificationDate: Bool = false, visit: (String, Entry) -> Void) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        let capacity = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }
        var request = attributes(extended: false)
        if includingModificationDate { request.commonattr |= attrgroup_t(ATTR_CMN_MODTIME) }
        return Walk<Void>.list(path, &request, flags: O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
                               options: 0, buffer: buffer, capacity: capacity, rootDevice: info.st_dev) { name, entry in
            visit(String(cString: name), entry)
        }.complete
    }

    private static func attributes(extended: Bool, privateSizes: Bool = true) -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_OWNERID | ATTR_CMN_FLAGS)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE)
        if extended {
            list.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS)
            if privateSizes { list.forkattr |= attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) }
        }
        return list
    }

    /// Bounded native workers share the existing directory queue. Each worker owns only its current buffer and accumulator.
    public static func scan<State>(_ root: String, devices: Set<Int32>, pool: ScanPool,
                                   makeState: @escaping () -> State,
                                   directoryStarted: ((inout State, UInt32?) -> Void)? = nil,
                                   visit: @escaping (inout State, () -> String, Entry) -> Bool,
                                   finished: @escaping (inout State, String, Bool) -> Void) {
        _ = walk(root, extended: false, pool: pool, devices: devices, modificationDates: true,
                 finished: finished, directoryStarted: directoryStarted, makeState: makeState,
                 visit: { state, path, entry in visit(&state, path, entry) ? .descend : .skip })
    }

    /// A streaming inventory can publish a directory row before its children are queued so each child can use its parent row ID.
    public static func scan<State>(_ root: String, devices: Set<Int32>, pool: ScanPool,
                                   makeState: @escaping () -> State,
                                   directoryStarted: @escaping (inout State, UInt32?) -> Void,
                                   visit: @escaping (inout State, () -> String, Entry) -> Bool,
                                   directoryPublished: @escaping (inout State, String, Bool, UInt64?) -> UInt64?) {
        _ = walk(root, extended: false, pool: pool, devices: devices, modificationDates: true,
                 directoryStarted: directoryStarted, directoryPublished: directoryPublished, makeState: makeState,
                 visit: { state, path, entry in visit(&state, path, entry) ? .descend : .skip })
    }

    /// What `visit` decides for a folder.
    enum Step { case descend, skip }

    static func walk<State>(_ root: String, extended: Bool, pool: ScanPool? = nil, refusesLinks: Bool = false,
                            devices: Set<Int32>? = nil, modificationDates: Bool = false, privateSizes: Bool = true,
                            rootMetadata: stat? = nil,
                            finished: ((inout State, String, Bool) -> Void)? = nil,
                            directoryStarted: ((inout State, UInt32?) -> Void)? = nil,
                            directoryPublished: ((inout State, String, Bool, UInt64?) -> UInt64?)? = nil,
                            makeState: @escaping () -> State,
                            visit: @escaping (inout State, _ path: () -> String, Entry) -> Step) -> (states: [State], unreadable: Int, rootOpened: Bool) {
        var rootInfo = rootMetadata ?? stat()
        guard rootMetadata != nil || lstat(root, &rootInfo) == 0 else { return ([], 0, false) }
        guard rootInfo.st_mode & S_IFMT == S_IFDIR, rootInfo.st_flags & UInt32(SF_DATALESS) == 0 else { return ([], 0, false) }
        let publish = directoryPublished ?? finished.map { callback in
            { (state: inout State, path: String, complete: Bool, _: UInt64?) -> UInt64? in
                callback(&state, path, complete)
                return nil
            }
        }
        let walk = Walk(root: root, ownerUID: rootInfo.st_uid, device: rootInfo.st_dev, extended: extended, pool: pool,
                        refusesLinks: refusesLinks, devices: devices, modificationDates: modificationDates, privateSizes: privateSizes,
                        finished: publish, directoryStarted: directoryStarted, makeState: makeState, visit: visit)
        walk.work(helper: false)
        walk.helpers.wait()
        return walk.result()
    }

    /// Sequential walk with one state.
    static func walk<State>(_ root: String, extended: Bool, initial: State,
                            visit: @escaping (inout State, _ path: () -> String, Entry) -> Step) -> (state: State, unreadable: Int) {
        let result = walk(root, extended: extended, pool: nil, makeState: { initial }, visit: visit)
        return (result.states.first ?? initial, result.unreadable)
    }

    private final class Walk<State>: @unchecked Sendable {
        let device: Int32
        let devices: Set<Int32>
        let finished: ((inout State, String, Bool, UInt64?) -> UInt64?)?
        let directoryStarted: ((inout State, UInt32?) -> Void)?
        let pool: ScanPool?
        let makeState: () -> State
        let visit: (inout State, () -> String, Entry) -> Step
        let helpers = DispatchGroup()
        private var states: [State] = []
        private var unreadable = 0
        private var rootOpened = false

        private let condition = NSCondition()
        private struct Folder {
            let path: String
            let ownerUID: UInt32?
            var isRoot = false
            var parentRowID: UInt64?
        }
        private var folders: [Folder]
        private var listing = 0
        private var list = attrlist()
        private let options: UInt64
        private let openFlags: Int32
        private let qos: DispatchQoS.QoSClass

        init(root: String, ownerUID: UInt32, device: Int32, extended: Bool, pool: ScanPool?, refusesLinks: Bool, devices: Set<Int32>?,
             modificationDates: Bool, privateSizes: Bool,
             finished: ((inout State, String, Bool, UInt64?) -> UInt64?)?,
             directoryStarted: ((inout State, UInt32?) -> Void)?, makeState: @escaping () -> State,
             visit: @escaping (inout State, () -> String, Entry) -> Step) {
            // `open` refuses `O_NOFOLLOW` together with `O_NOFOLLOW_ANY` (EINVAL). `O_NOFOLLOW_ANY` also refuses a link in the leaf.
            openFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (refusesLinks ? O_NOFOLLOW_ANY : O_NOFOLLOW)
            self.device = device
            self.devices = devices ?? [device]
            self.finished = finished
            self.directoryStarted = directoryStarted
            self.pool = pool
            self.makeState = makeState
            self.visit = visit
            qos = pool?.qos ?? LoadWorkPriority.current
            folders = [Folder(path: root, ownerUID: ownerUID, isRoot: true)]
            list = DirectoryWalk.attributes(extended: extended, privateSizes: privateSizes)
            if modificationDates { list.commonattr |= attrgroup_t(ATTR_CMN_MODTIME) }
            options = UInt64(extended ? FSOPT_ATTR_CMN_EXTENDED : 0)
        }

        func result() -> (states: [State], unreadable: Int, rootOpened: Bool) {
            condition.lock()
            defer { condition.unlock() }
            return (states, unreadable, rootOpened)
        }

        private func next(helper: Bool) -> Folder? {
            condition.lock()
            defer { condition.unlock() }
            while folders.isEmpty && listing > 0 && !helper { condition.wait() }
            guard let folder = folders.popLast() else { condition.broadcast(); return nil }
            listing += 1
            return folder
        }

        private func listed(_ found: [Folder], failed: Bool) {
            condition.lock()
            folders.append(contentsOf: found)
            listing -= 1
            if failed { unreadable += 1 }
            let waiting = folders.count
            condition.broadcast()
            condition.unlock()
            if waiting > 1, let pool, pool.tryAcquire() {
                helpers.enter()
                DispatchQueue.global(qos: qos).async { [self] in
                    work(helper: true)
                    pool.release()
                    helpers.leave()
                }
            }
        }

        func work(helper: Bool) {
            var state = makeState()
            let capacity = 256 * 1024
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
            defer { buffer.deallocate() }
            var request = list
            while let folder = next(helper: helper) {
                var found: [Folder] = []
                directoryStarted?(&state, folder.ownerUID)
                let endsInSlash = folder.path.hasSuffix("/")
                let result = Self.list(folder.path, &request, flags: openFlags, options: options, buffer: buffer, capacity: capacity, rootDevice: device) { name, entry in
                    var built: String?
                    let path = { () -> String in
                        if let built { return built }
                        let made = endsInSlash ? folder.path + String(cString: name) : folder.path + "/" + String(cString: name)
                        built = made
                        return made
                    }
                    if visit(&state, path, entry) == .descend, entry.isDirectory, devices.contains(entry.device) {
                        found.append(Folder(path: path(), ownerUID: entry.hasDirectoryMetadata ? entry.ownerUID : nil))
                    }
                }
                if folder.isRoot { rootOpened = result.opened }
                let rowID = finished?(&state, folder.path, result.complete, folder.parentRowID)
                if let rowID, !found.isEmpty {
                    let prefix = endsInSlash ? folder.path : folder.path + "/"
                    if prefix.last == "/" {
                        for child in found.indices where found[child].path.hasPrefix(prefix) {
                            found[child].parentRowID = rowID
                        }
                    }
                }
                listed(found, failed: !result.complete)
            }
            condition.lock()
            states.append(state)
            condition.unlock()
        }

        static func list(_ folder: String, _ request: inout attrlist, flags: Int32, options: UInt64, buffer: UnsafeMutableRawPointer, capacity: Int, rootDevice: Int32,
                         body: (UnsafePointer<CChar>, Entry) -> Void) -> (opened: Bool, complete: Bool) {
            let descriptor = open(folder, flags)
            guard descriptor >= 0 else { return (false, false) }
            defer { close(descriptor) }
            var complete = true
            while true {
                let count = getattrlistbulk(descriptor, &request, buffer, capacity, options)
                if count < 0 { return (true, false) }
                if count == 0 { break }
                complete = complete && parse(buffer, count: count, rootDevice: rootDevice, body: body)
            }
            return (true, complete)
        }

        private static func parse(_ buffer: UnsafeMutableRawPointer, count: Int32, rootDevice: Int32,
                                  body: (UnsafePointer<CChar>, Entry) -> Void) -> Bool {
            var complete = true
            var cursor = buffer
            for _ in 0..<count {
                let length = Int(cursor.loadUnaligned(as: UInt32.self))
                defer { cursor += length }
                var field = cursor + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    let error = field.loadUnaligned(as: UInt32.self)
                    field += 4
                    if error != 0 { complete = false; continue }
                }
                guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { complete = false; continue }
                let reference = field.loadUnaligned(as: attrreference_t.self)
                let name = UnsafePointer((field + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
                let nameLength = strlen(name)
                let appSuffix = nameLength >= 4 && name[nameLength - 4] == 46 && name[nameLength - 3] == 97
                    && name[nameLength - 2] == 112 && name[nameLength - 1] == 112
                let isBundleInfo = nameLength == 10 && strcmp(name, "Info.plist") == 0
                field += MemoryLayout<attrreference_t>.size
                var device = rootDevice
                if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 { device = field.loadUnaligned(as: Int32.self); field += 4 }
                var type: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 { type = field.loadUnaligned(as: UInt32.self); field += 4 }
                var modifiedAt: Date?
                if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                    let time = field.loadUnaligned(as: timespec.self)
                    if time.tv_sec > 0 { modifiedAt = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9) }
                    field += MemoryLayout<timespec>.size
                }
                var ownerUID: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_OWNERID) != 0 { ownerUID = field.loadUnaligned(as: UInt32.self); field += 4 }
                var flags: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 { flags = field.loadUnaligned(as: UInt32.self); field += 4 }
                var links: UInt32 = 1
                var logical: UInt64 = 0
                var allocated: UInt64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 { links = field.loadUnaligned(as: UInt32.self); field += 4 }
                if returned.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 { logical = UInt64(max(field.loadUnaligned(as: Int64.self), 0)); field += 8 }
                if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 { allocated = UInt64(max(field.loadUnaligned(as: Int64.self), 0)); field += 8 }
                var privateBytes: UInt64 = 0
                var family: UInt64 = 0
                var extendedFlags: UInt64 = 0
                if returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 { privateBytes = UInt64(max(field.loadUnaligned(as: Int64.self), 0)); field += 8 }
                if returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 { family = field.loadUnaligned(as: UInt64.self); field += 8 }
                if returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) != 0 { extendedFlags = field.loadUnaligned(as: UInt64.self); field += 8 }
                body(name, Entry(type: type, device: device, flags: flags, ownerUID: ownerUID,
                                 hasDirectoryMetadata: returned.commonattr & attrgroup_t(ATTR_CMN_OWNERID | ATTR_CMN_FLAGS) == attrgroup_t(ATTR_CMN_OWNERID | ATTR_CMN_FLAGS),
                                 linkCount: links, logicalBytes: logical, allocatedBytes: allocated, modifiedAt: modifiedAt,
                                 cloneFamily: family, privateBytes: privateBytes, extendedFlags: extendedFlags,
                                 hasApplicationSuffix: appSuffix, isBundleInfo: isBundleInfo))
            }
            return complete
        }
    }
}

/// Threads a scan may add to the walks it runs: a walk takes one when it has folders waiting and gives it back when it has none.
public final class ScanPool: @unchecked Sendable {
    private let free: Atomic<Int>
    let qos: DispatchQoS.QoSClass

    public init(free: Int) {
        self.free = Atomic(max(free, 0))
        qos = LoadWorkPriority.current
    }

    func tryAcquire() -> Bool {
        var available = free.load(ordering: .relaxed)
        while available > 0 {
            let exchange = free.compareExchange(expected: available, desired: available - 1, ordering: .relaxed)
            if exchange.exchanged { return true }
            available = exchange.original
        }
        return false
    }

    public func release() {
        _ = free.wrappingAdd(1, ordering: .relaxed)
    }
}
