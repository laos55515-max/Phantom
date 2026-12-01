import AppKit
import CoreGraphics
import Darwin
import Foundation

struct LifecycleError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

struct LaunchResult: Encodable {
    let attempt: Int
    var pid: Int32? = nil
    var windowMilliseconds: Int? = nil
    var quitMilliseconds: Int? = nil
    var exitStatus: Int32? = nil
    var failure: String? = nil
}

func uptime() -> TimeInterval {
    ProcessInfo.processInfo.systemUptime
}

func wait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = uptime() + seconds
    while uptime() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return condition()
}

func hasVisibleWindow(pid: Int32) -> Bool {
    // Use WindowServer metadata, which does not require recording screen pixels.
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
        as? [[String: Any]] else { return false }

    return windows.contains { window in
        guard
            (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
            (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
            let bounds = window[kCGWindowBounds as String] as? [String: NSNumber]
        else { return false }
        return (bounds["Width"]?.doubleValue ?? 0) >= 400
            && (bounds["Height"]?.doubleValue ?? 0) >= 300
    }
}

func runAttempt(_ attempt: Int, executable: URL, logs: URL) throws -> LaunchResult {
    let logURL = logs.appendingPathComponent("launch-\(attempt).log")
    try Data().write(to: logURL)
    let log = try FileHandle(forWritingTo: logURL)
    defer { try? log.close() }

    var result = LaunchResult(attempt: attempt)
    let process = Process()
    process.executableURL = executable
    process.standardOutput = log
    process.standardError = log
    defer {
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    do {
        let started = uptime()
        try process.run()
        let pid = process.processIdentifier
        result.pid = pid
        _ = wait(upTo: 30) { !process.isRunning || hasVisibleWindow(pid: pid) }
        guard process.isRunning else {
            throw LifecycleError(message: "App exited before showing a window")
        }
        guard hasVisibleWindow(pid: pid) else {
            throw LifecycleError(message: "No onscreen app window within 30 seconds")
        }
        result.windowMilliseconds = Int((uptime() - started) * 1000)

        guard !wait(upTo: 5, until: { !process.isRunning }), hasVisibleWindow(pid: pid) else {
            throw LifecycleError(message: "App or window disappeared during the startup check")
        }

        let quitting = uptime()
        guard NSRunningApplication(processIdentifier: pid)?.terminate() == true else {
            throw LifecycleError(message: "macOS could not request a normal app quit")
        }
        guard wait(upTo: 15, until: { !process.isRunning }) else {
            throw LifecycleError(message: "App did not quit within 15 seconds")
        }
        result.quitMilliseconds = Int((uptime() - quitting) * 1000)
        result.exitStatus = process.terminationStatus
        guard process.terminationReason == .exit && process.terminationStatus == 0 else {
            throw LifecycleError(message: "App quit abnormally (status \(process.terminationStatus))")
        }
    } catch {
        if result.pid != nil && !process.isRunning {
            result.exitStatus = process.terminationStatus
        }
        result.failure = error.localizedDescription
    }
    return result
}

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: macos-app-lifecycle PHANTOM.app LOG_DIRECTORY\n", stderr)
    exit(2)
}
let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let logs = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let executable = Bundle(url: app)?.executableURL else {
    fputs("Cannot resolve the packaged app executable\n", stderr)
    exit(1)
}
try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
for attempt in 1...5 {
    let result = try runAttempt(attempt, executable: executable, logs: logs)
    let data = try JSONEncoder().encode(result)
    print(String(decoding: data, as: UTF8.self))
    fflush(stdout)
    if result.failure != nil { exit(1) }
}
