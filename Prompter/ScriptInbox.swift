import Foundation

/// A script that an agent sent to the Prompter inbox (Supabase function "prompter-scripts").
struct SentScript: Codable, Identifiable, Equatable {
    let id: Int
    let title: String
    let text: String
    var created_at: String? = nil

    /// "Dec 10, 15:45" in the phone's time zone.
    var dateText: String {
        guard let c = created_at else { return "" }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f.date(from: c) ?? ISO8601DateFormatter().date(from: c) else { return "" }
        return d.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

/// Reads the inbox. The key is added to Info.plist ("PrompterKey") after the build, not kept in git.
final class ScriptInbox: ObservableObject {
    static let endpoint = URL(string: "https://wfbqdibrmbjbmjpofqxj.supabase.co/functions/v1/prompter-scripts")!
    @Published var scripts: [SentScript] = []
    @Published var status = ""

    private var key: String { Bundle.main.object(forInfoDictionaryKey: "PrompterKey") as? String ?? "" }

    /// Highest script id the user already loaded or dismissed.
    var seenID: Int {
        get { UserDefaults.standard.integer(forKey: "inboxSeenID") }
        set { UserDefaults.standard.set(newValue, forKey: "inboxSeenID"); objectWillChange.send() }
    }

    /// Scripts that arrived since the user last opened the inbox.
    var newCount: Int { scripts.filter { $0.id > seenID }.count }

    func markAllSeen() { if let top = scripts.first?.id, top > seenID { seenID = top } }

    @MainActor func delete(_ item: SentScript) async {
        scripts.removeAll { $0.id == item.id }
        var c = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "id", value: String(item.id))]
        var req = URLRequest(url: c.url!, timeoutInterval: 15)
        req.httpMethod = "DELETE"
        req.setValue(key, forHTTPHeaderField: "x-prompter-key")
        _ = try? await URLSession.shared.data(for: req)
    }

    @MainActor func refresh() async {
        guard !key.isEmpty else { status = "Inbox key missing in this build"; return }
        var req = URLRequest(url: Self.endpoint, timeoutInterval: 15)
        req.setValue(key, forHTTPHeaderField: "x-prompter-key")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                status = "Inbox error \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                return
            }
            scripts = try Self.decode(data)
            status = ""
        } catch {
            status = "Inbox offline"
        }
    }

    static func decode(_ data: Data) throws -> [SentScript] {
        try JSONDecoder().decode([SentScript].self, from: data)
    }
}
