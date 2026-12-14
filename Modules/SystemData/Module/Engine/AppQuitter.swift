import AppKit
import Darwin
import Foundation

/// Closes what keeps the chosen caches in use, so the caches can be freed. Uses the same owner-matching rules as
/// `ProcessCheck.runningOwner` and `ProcessCheck.runningApp`, never matching macOS programs or MacSpace itself.
enum AppQuitter {
    /// Running apps that own a cache (`RunningApp.owns`): by bundle identifier, or unless `exact`, by app name.
    static func owning(_ owners: [String], exact: Bool, apps: [RunningApp]) -> [Int] {
        apps.indices.filter { index in
            let app = apps[index]
            if app.system { return false }
            if let identifier = app.bundleIdentifier, identifier.hasPrefix("com.macspace.") || identifier.hasPrefix("com.apple.") { return false }
            return owners.contains { app.owns($0, exact: exact) }
        }
    }

    /// Non-app programs and bundle helpers that own a cache under the same rules as `ProcessCheck`:
    /// exact process name (`!exact`), processes running inside an owner's app bundle (`!exact`), or processes
    /// whose innermost bundle matches an owner bundle identifier (`exact`). Never macOS or MacSpace.
    static func tools(_ owners: [String], processes: [RunningProcess], appPIDs: Set<pid_t>, ownPID: pid_t = getpid(),
                      exact: Bool = false, appPath: (String) -> String? = ProcessCheck.liveAppPath,
                      bundleOf: (String) -> String? = ProcessCheck.bundleIdentifier(ofProgram:)) -> [RunningProcess] {
        let bundlePrefixes: [String] = exact ? [] : owners.compactMap { owner in
            guard owner.contains("."), !owner.hasPrefix("com.apple."), !owner.hasPrefix("com.macspace."),
                  let bundle = appPath(owner) else { return nil }
            return bundle.hasSuffix("/") ? bundle : bundle + "/"
        }
        return processes.filter { process in
            guard process.pid != ownPID, !appPIDs.contains(process.pid),
                  !ProcessCheck.isAppleSystemProgram(process.executablePath) else { return false }
            if let path = process.executablePath, path.contains("/MacSpace.app/") { return false }
            if exact {
                guard let bundleID = process.executablePath.flatMap(bundleOf),
                      !bundleID.hasPrefix("com.apple."), !bundleID.hasPrefix("com.macspace.") else { return false }
                return owners.contains { bundleID.caseInsensitiveCompare($0) == .orderedSame }
            }
            if owners.contains(where: { process.name.caseInsensitiveCompare($0) == .orderedSame }) { return true }
            if let path = process.executablePath, bundlePrefixes.contains(where: { path.hasPrefix($0) }) { return true }
            return false
        }
    }

    /// Closes what owns the cache and waits for it and its helpers, up to `timeout`.
    /// Returns false if any matching owner still appears active after waiting.
    static func quit(_ owners: [String], exact: Bool, timeout: TimeInterval = 30) async -> Bool {
        let running = NSWorkspace.shared.runningApplications
        let runningApps = running.map {
            RunningApp(bundleIdentifier: $0.bundleIdentifier, name: $0.localizedName, system: RunningApp.isSystem($0.bundleURL))
        }
        let apps = owning(owners, exact: exact, apps: runningApps).map { running[$0] }
        let matchedTools = tools(owners, processes: ProcessCheck.live.processes() ?? [],
                                 appPIDs: Set(running.map(\.processIdentifier)), exact: exact)
        guard !apps.isEmpty || !matchedTools.isEmpty else { return true }
        let bundles = apps.compactMap { $0.bundleURL?.standardizedFileURL.path }.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        for app in apps { app.terminate() }
        for tool in matchedTools { kill(tool.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(timeout)
        while apps.contains(where: { !$0.isTerminated }) || matchedTools.contains(where: { kill($0.pid, 0) == 0 }) {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(250))
        }
        let helpersDeadline = Date().addingTimeInterval(10)
        while Date() < helpersDeadline {
            let processes = ProcessCheck.live.processes() ?? []
            let lingering = processes.filter { process in
                !ProcessCheck.isAppleSystemProgram(process.executablePath)
                    && bundles.contains { process.executablePath?.hasPrefix($0) == true }
            }
            if lingering.isEmpty { break }
            for helper in lingering { kill(helper.pid, SIGTERM) }
            try? await Task.sleep(for: .milliseconds(250))
        }
        let liveApps = SystemDataInspector.liveRunningApps()
        let liveProcesses = ProcessCheck.live.processes() ?? []
        let stillRunning = exact
            ? ProcessCheck.runningApp(owners, apps: liveApps, processes: liveProcesses, appPath: ProcessCheck.liveAppPath)
            : ProcessCheck.runningOwner(owners, apps: liveApps, processes: liveProcesses, appPath: ProcessCheck.liveAppPath)
        return stillRunning == nil
    }
}
