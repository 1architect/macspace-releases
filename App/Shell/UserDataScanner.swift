import Darwin
import Foundation
import MacSpacePlatform
import OpenDirectory

/// A local account and the folder macOS assigns to it. Shared is a separate location, not an account.
struct UserDataLocation: Identifiable, Equatable, Sendable {
    let name: String
    let path: String
    var id: String { path }
}

struct UserDataItem: Identifiable, Equatable, Sendable {
    let name: String
    let path: String
    var bytes: UInt64
    let isDirectory: Bool
    let isPackage: Bool
    var id: String { path }
}

struct UserDataScan: Equatable, Sendable {
    let path: String
    let items: [UserDataItem]
    let unreadable: Int
    let cloudFolders: Int
    var bytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
    var incomplete: Bool { unreadable > 0 || cloudFolders > 0 }
}

/// Measures only metadata and allocated blocks. The process runs as the signed-in user, never through the privileged helper.
enum UserDataScanner {
    static func locations() throws -> [UserDataLocation] {
        let node = try ODNode(session: ODSession.default(), type: UInt32(kODNodeTypeLocalNodes))
        let query = try ODQuery(node: node, forRecordTypes: kODRecordTypeUsers, attribute: kODAttributeTypeUniqueID,
                                matchType: ODMatchType(kODMatchAny), queryValues: nil,
                                returnAttributes: [kODAttributeTypeUniqueID, kODAttributeTypeNFSHomeDirectory], maximumResults: 0)
        let records = try query.resultsAllowingPartial(false) as? [ODRecord] ?? []
        var seen = Set<String>()
        var locations: [UserDataLocation] = []
        for record in records {
            guard let uidString = try? record.values(forAttribute: kODAttributeTypeUniqueID).first as? String,
                  let uid = Int(uidString), uid >= 500,
                  let rawPath = try? record.values(forAttribute: kODAttributeTypeNFSHomeDirectory).first as? String,
                  rawPath.hasPrefix("/"), rawPath != "/var/empty" else { continue }
            let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            guard path != "/", path != "/Users/Shared", seen.insert(path).inserted else { continue }
            locations.append(UserDataLocation(name: record.recordName, path: path))
        }
        locations.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        locations.append(UserDataLocation(name: String(localized: "Shared"), path: "/Users/Shared"))
        return locations
    }

    /// A batched walk groups allocated sizes by immediate child without retaining a whole-disk index.
    static func scan(_ path: String) throws -> UserDataScan {
        try scan(path, onUpdate: nil)
    }

    static func updates(for path: String) -> AsyncThrowingStream<UserDataScan, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let worker = Task.detached(priority: .utility) {
                do {
                    let result = try scan(path) { continuation.yield($0) }
                    continuation.yield(result)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    private static func scan(_ path: String, onUpdate: ((UserDataScan) -> Void)?) throws -> UserDataScan {
        var packages: [String: Bool] = [:]
        func snapshot(_ map: FileTreeMap) -> UserDataScan {
            makeScan(map, path: path, packages: &packages)
        }
        let publish: ((FileTreeMap) -> Void)? = onUpdate.map { report in { report(snapshot($0)) } }
        return try snapshot(FileTreeMap.scan(path, onUpdate: publish))
    }

    private static func makeScan(_ map: FileTreeMap, path: String, packages: inout [String: Bool]) -> UserDataScan {
        var items: [UserDataItem] = []
        for item in map.items {
            if item.isDirectory, packages[item.path] == nil {
                packages[item.path] = (try? URL(fileURLWithPath: item.path).resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            }
            items.append(UserDataItem(name: item.name, path: item.path, bytes: item.bytes,
                                      isDirectory: item.isDirectory, isPackage: packages[item.path] ?? false))
        }
        items.sort {
            $0.bytes == $1.bytes ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.bytes > $1.bytes
        }
        return UserDataScan(path: path, items: items, unreadable: map.unreadableFolders, cloudFolders: map.cloudFolders)
    }
}
