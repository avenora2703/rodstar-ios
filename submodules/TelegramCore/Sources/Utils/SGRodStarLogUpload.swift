import Foundation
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

    public static func send(reason: String) {
        let now = Date().timeIntervalSince1970
        guard now - UserDefaults.standard.double(forKey: lastSentKey) > minInterval else {
            return
        }
        UserDefaults.standard.set(now, forKey: lastSentKey)

        let _ = Logger.shared.collectLogs().start(next: { logs in
            DispatchQueue.global(qos: .utility).async {
                Logger.shared.sync()
                let text = header(reason: reason) + tail(of: logs)
                post(reason: reason, text: text)
            }
        })
    }

    private static func header(reason: String) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return """
        === RodStar iOS diagnostics ===
        reason: \(reason)
        bundle: \(Bundle.main.bundleIdentifier ?? "?") v\(version)
        device: iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        client: \(clientId)
        sent: \(formatter.string(from: Date()))

        """
    }

    private static func tail(of logs: [(String, String)]) -> String {
        guard !logs.isEmpty else {
            return "No log files found. Enable Log to File, restart the app, then reproduce."
        }
        var text = ""
        for (name, path) in logs.suffix(2) {
            guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
                continue
            }
            defer {
                try? handle.close()
            }
            if let size = try? handle.seekToEnd(), size > UInt64(maxFileBytes) {
                try? handle.seek(toOffset: size - UInt64(maxFileBytes))
            }
            let data = (try? handle.readToEnd()) ?? Data()
            text += "------ \(name) ------\n"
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
