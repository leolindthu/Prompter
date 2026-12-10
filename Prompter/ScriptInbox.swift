import Foundation

/// A script that an agent sent to the Prompter inbox (Supabase function "prompter-scripts").
struct SentScript: Codable, Identifiable, Equatable {
    let id: Int
    let title: String
    let text: String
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

    /// The newest script the user has not seen yet.
    var unseen: SentScript? { scripts.first.flatMap { $0.id > seenID ? $0 : nil } }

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
