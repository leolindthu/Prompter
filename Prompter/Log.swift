import Foundation
import UIKit

/// Notes about the last take: phone, camera settings, speed, what was heard and where the script stood.
/// Stays on the phone. Settings has a button to share it.
enum Log {
    private static let queue = DispatchQueue(label: "prompter.log")
    private static var lines: [String] = []
    private static var start = Date()
    static let url = URL.documentsDirectory.appendingPathComponent("last-take.txt")

    static func begin() {
        queue.async {
            start = Date()
            var u = utsname()
            uname(&u)
            let model = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let v = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            // Keep what the app noted before the take (camera setup), drop the take before it.
            let setup = lines.suffix(while: { !$0.contains("take finished") }).suffix(40)
            lines = ["Prompter build \(v), \(model), iOS \(ProcessInfo.processInfo.operatingSystemVersionString)"] + setup
        }
    }

    static func add(_ text: String) {
        let t = Date()
        queue.async {
            lines.append(String(format: "%7.2f  ", t.timeIntervalSince(start)) + text)
            #if DEBUG
            print("LOG", text)
            #endif
        }
    }

    static func save() {
        queue.async { try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8) }
    }
}

private extension Array {
    func suffix(while keep: (Element) -> Bool) -> ArraySlice<Element> {
        self[((lastIndex { !keep($0) } ?? -1) + 1)...]
    }
}
