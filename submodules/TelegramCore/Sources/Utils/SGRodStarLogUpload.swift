import Foundation
import Network
import SwiftSignalKit

// MARK: RodStar-LOGDIAG
// Temporary diagnostic channel: the build posts the tail of its own log files to the RodStar
// worker, so a failure on a phone can be read without asking the user to export anything.
// The worker route accepts unauthenticated writes and only the admin panel reads them back.
// To remove the whole feature: delete this file, the call sites tagged `RodStar-LOGDIAG` and
// the /v1/ioslog handlers in platform/worker/src/index.js.
public enum SGRodStarLogUpload {
    private static let endpoint = "https://projectx.stardustsniffing.workers.dev/v1/ioslog"
    private static let clientIdKey = "rodstar_log_client_id"
    private static let lastSentKey = "rodstar_log_last_sent"
    private static let minInterval: TimeInterval = 120
    private static let errorMinInterval: TimeInterval = 5
    private static let probeTimeout: TimeInterval = 8
    private static let maxFileBytes = 200 * 1024

    private static var clientId: String {
        if let value = UserDefaults.standard.string(forKey: clientIdKey) {
            return value
        }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: clientIdKey)
        return value
    }

    public static func schedule(reason: String, after delay: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            send(reason: reason)
        }
    }

    public static func send(reason: String, note: String = "") {
        let now = Date().timeIntervalSince1970
        guard now - UserDefaults.standard.double(forKey: lastSentKey) > (reason == "launch" ? minInterval : errorMinInterval) else {
            return
        }
        UserDefaults.standard.set(now, forKey: lastSentKey)

        // Set again right here: `updateLoggingSettings` writes this flag from stored settings whenever
        // the debug switch moves, and an upload with an empty file section is worthless either way.
        Logger.shared.logToFile = true

        probeDatacenters { probeText in
            // A line written through the very path we are about to read back. If the newest file still shows
            // `0 bytes on disk`, file logging itself is broken; a non-zero size with `0 read` is a reader bug.
            Logger.shared.log("RodStar", "flush marker for \(reason)")
            Logger.shared.sync()
            let _ = Logger.shared.collectLogs().start(next: { logs in
                DispatchQueue.global(qos: .utility).async {
                    let text = header(reason: reason, note: note) + "dc probe:\n" + probeText + "\n\n" + tail(of: logs)
                    post(reason: reason, text: text)
                }
            })
        }
    }

    private static let probeQueue = DispatchQueue(label: "rodstar.dcprobe")
    /// Production seed addresses from `initializedNetwork`, so the probe hits the endpoints a login
    /// attempt uses and the log says whether the phone reaches them at all.
    private static let datacenterSeeds: [(id: Int, ip: String)] = [
        (1, "149.154.175.50"),
        (2, "149.154.167.50"),
        (3, "149.154.175.100"),
        (4, "149.154.167.91"),
        (5, "149.154.171.5")
    ]

    private final class ProbeSlot {
        private let lock = NSLock()
        private var claimed = false
        var lastWaiting = ""

        func claim() -> Bool {
            lock.lock()
            defer {
                lock.unlock()
            }
            if claimed {
                return false
            }
            claimed = true
            return true
        }
    }

    private final class ProbeResults {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            defer {
                lock.unlock()
            }
            lines.append(line)
        }

        var text: String {
            lock.lock()
            defer {
                lock.unlock()
            }
            return lines.isEmpty ? "no result" : lines.joined(separator: "\n")
        }
    }

    private static func probeDatacenters(_ completion: @escaping (String) -> Void) {
        guard #available(iOS 14.0, *) else {
            completion("skipped: needs iOS 14")
            return
        }
        let group = DispatchGroup()
        let results = ProbeResults()
        for seed in datacenterSeeds {
            group.enter()
            let connection = NWConnection(host: NWEndpoint.Host(seed.ip), port: 443, using: .tcp)
            let started = Date()
            let slot = ProbeSlot()
            let finish: (String) -> Void = { result in
                guard slot.claim() else {
                    return
                }
                let line = "dc\(seed.id) \(seed.ip):443 -> \(result) after \(String(format: "%.2f", Date().timeIntervalSince(started)))s"
                results.append(line)
                Logger.shared.log("RodStar", "probe \(line)")
                connection.cancel()
                group.leave()
            }
            connection.stateUpdateHandler = { state in
                switch state {
                    case .ready:
                        finish("connected")
                    case let .failed(error):
                        finish("failed \(error)")
                    case let .waiting(error):
                        slot.lastWaiting = "\(error)"
                    default:
                        break
                }
            }
            connection.start(queue: probeQueue)
            probeQueue.asyncAfter(deadline: .now() + probeTimeout) {
                finish(slot.lastWaiting.isEmpty ? "no answer in \(Int(probeTimeout))s" : "no answer in \(Int(probeTimeout))s, waiting: \(slot.lastWaiting)")
            }
        }
        group.notify(queue: probeQueue) {
            completion(results.text)
        }
    }

    private static func header(reason: String, note: String) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let noteLine = note.isEmpty ? "" : "note: \(note)\n"
        let loggerLine = "logger: toFile=\(Logger.shared.logToFile) toConsole=\(Logger.shared.logToConsole) redact=\(Logger.shared.redactSensitiveData)\n"
        return """
        === RodStar iOS diagnostics ===
        reason: \(reason)
        \(noteLine)bundle: \(Bundle.main.bundleIdentifier ?? "?") v\(version)
        device: iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        client: \(clientId)
        \(loggerLine)sent: \(formatter.string(from: Date()))

        """
    }

    private static func tail(of logs: [(String, String)]) -> String {
        guard !logs.isEmpty else {
            return "No log files found. Enable Log to File, restart the app, then reproduce."
        }
        var text = "log files: \(logs.count)\n"
        for (name, path) in logs.suffix(2) {
            let attributes = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
            let diskSize = attributes[.size] as? Int ?? -1
            guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
                text += "------ \(name) (\(diskSize) bytes on disk, unreadable) ------\n"
                continue
            }
            defer {
                try? handle.close()
            }
            if let size = try? handle.seekToEnd(), size > UInt64(maxFileBytes) {
                try? handle.seek(toOffset: size - UInt64(maxFileBytes))
            }
            let data = (try? handle.readToEnd()) ?? Data()
            text += "------ \(name) (\(diskSize) bytes on disk, \(data.count) read) ------\n"
            text += String(decoding: data, as: UTF8.self)
            if !text.hasSuffix("\n") {
                text += "\n"
            }
        }
        return text
    }

    private static func post(reason: String, text: String) {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "client": clientId,
            "reason": reason,
            "app": "\(Bundle.main.bundleIdentifier ?? "rodstar-ios") \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")",
            "device": "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "text": text,
        ])

        let task = URLSession.shared.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let note: String
            if let error = error {
                note = "failed: \(error.localizedDescription)"
            } else {
                note = "ok HTTP \(status)"
            }
            Logger.shared.log("RodStar", "log upload (\(reason)) \(note), \(text.utf8.count) bytes")
        }
        task.resume()
    }
}
