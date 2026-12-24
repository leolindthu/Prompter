import AVKit
import SwiftUI

/// Write or paste the script, or take one that was sent to the inbox.
struct ScriptSheet: View {
    @Binding var script: String
    @ObservedObject var inbox: ScriptInbox
    @State var page: ContentView.Sheet
    @State private var newSince = 0 // scripts above this id show a blue dot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("Page", selection: $page) {
                    Text("Script").tag(ContentView.Sheet.script)
                    Text(inbox.newCount > 0 ? "Inbox (\(inbox.newCount) new)" : "Inbox").tag(ContentView.Sheet.inbox)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                if page == .inbox { inboxList } else {
                    TextEditor(text: $script).font(.system(size: 19)).lineSpacing(6)
                        .scrollContentBackground(.hidden).padding(.horizontal)
                }
            }
            .task {
                newSince = inbox.seenID
                await inbox.refresh()
                if page == .inbox { inbox.markAllSeen() }
            }
            .onChange(of: page) { if page == .inbox { inbox.markAllSeen() } }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if page == .script {
                        Button("Paste") { if let s = UIPasteboard.general.string { script = s } }
                        Button("Clear", role: .destructive) { script = "" }.disabled(script.isEmpty)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.bold() }
            }
        }
    }

    /// Newest first. Tap to load, swipe to delete.
    private var inboxList: some View {
        List {
            if inbox.needsKey {
                VStack(alignment: .leading, spacing: 8) {
                    Text(inbox.status).foregroundStyle(.secondary)
                    Button("Paste inbox key") { Task { await inbox.pasteKey() } }.bold()
                }
            } else if inbox.scripts.isEmpty {
                Text(inbox.status.isEmpty ? "No scripts yet. Ask Claude to send one to Prompter." : inbox.status)
                    .foregroundStyle(.secondary)
            }
            ForEach(inbox.scripts) { item in
                Button { script = item.text; dismiss() } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Circle().fill(item.id > newSince ? Color.blue : .clear).frame(width: 8, height: 8).padding(.top, 7)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.headline).lineLimit(1)
                            Text(item.text.replacingOccurrences(of: "\n", with: " "))
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            Text(item.dateText).font(.caption).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 0)
                        if item.text == script { Image(systemName: "checkmark").foregroundStyle(.yellow) }
                    }
                }
                .foregroundStyle(.primary)
            }
            .onDelete { rows in
                let items = rows.map { inbox.scripts[$0] }
                Task { for i in items { await inbox.delete(i) } }
            }
        }
        .listStyle(.plain)
        .refreshable { await inbox.refresh() }
    }
}

struct SettingsSheet: View {
    @ObservedObject var camera: Camera
    @Binding var fontSize: Double
    @Binding var sideMargin: Double
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Text") {
                    LabeledContent("Size") { Slider(value: $fontSize, in: 18...64, step: 1).frame(width: 210) }
                    LabeledContent("Width") {
                        Slider(value: Binding(get: { 110 - sideMargin }, set: { sideMargin = 110 - $0 }), in: 0...96).frame(width: 210)
                    }
                }
                Section {
                    Picker("Blur", selection: $camera.blurKind) {
                        Text("Standard").tag(Camera.BlurKind.everywhere)
                        Text("Apple Cinematic").tag(Camera.BlurKind.apple)
                    }
                    Toggle("Stabilization", isOn: $camera.stabilize)
                } header: { Text("Picture") } footer: {
                    Text("Standard works with every camera and zoom. Apple Cinematic needs iOS 26, iPhone 13 or newer and good light; tap a person to keep the focus there.")
                }
                Section {
                    if FileManager.default.fileExists(atPath: Log.url.path) {
                        ShareLink("Send the notes of the last take", item: Log.url)
                    }
                } footer: {
                    Text("Build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"). If something goes wrong, send these notes to Claude.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.bold() } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Watch the last take, send it on.
struct TakeSheet: View {
    let url: URL
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea(edges: .bottom)
                .onAppear { player = AVPlayer(url: url); player?.play() }
                .onDisappear { player?.pause() }
                .navigationTitle("Last take")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { ShareLink(item: url) }
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.bold() }
                }
        }
    }
}

struct TakeThumbnail: View {
    let url: URL?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.white.opacity(0.12) }
        }
        .frame(width: 46, height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            guard let url else { image = nil; return }
            let maker = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            maker.appliesPreferredTrackTransform = true
            maker.maximumSize = CGSize(width: 160, height: 160)
            image = (try? await maker.image(at: .zero)).map { UIImage(cgImage: $0.image) }
        }
    }
}
