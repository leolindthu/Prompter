import AVKit
import SwiftUI

/// Write or paste the script, or take one that was sent to the inbox.
struct ScriptSheet: View {
    @Binding var script: String
    @ObservedObject var inbox: ScriptInbox
    @State var page: ContentView.Sheet
    @State private var newSince = 0 // scripts above this id show a yellow dot
    @State private var undo: String? // the script before Paste or Clear
    @State private var placed = ""   // what Paste or Clear put there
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
            .onChange(of: script) { if script != placed { undo = nil } } // typed since then: nothing to undo
            .onChange(of: page) { if page == .inbox { inbox.markAllSeen() } }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if page == .script {
                        Button("Paste") { if let s = UIPasteboard.general.string { replace(with: s) } }
                        if let undo {
                            Button("Undo") { script = undo; self.undo = nil }
                        } else {
                            Button("Clear") { replace(with: "") }.disabled(script.isEmpty)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.bold() }
            }
        }
    }

    private func replace(with text: String) {
        guard text != script else { return }
        undo = script
        placed = text
        script = text
    }

    /// Newest first. Tap to load, swipe to delete.
    private var inboxList: some View {
        List {
            if inbox.needsKey {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Connect inbox") { Task { await inbox.pasteKey() } }.bold().foregroundStyle(.yellow)
                    if !inbox.status.isEmpty { Text(inbox.status).font(.subheadline).foregroundStyle(.secondary) }
                }
            } else if inbox.scripts.isEmpty {
                Text(inbox.status.isEmpty ? "No scripts yet. Ask Claude to send one to Prompter." : inbox.status)
                    .foregroundStyle(.secondary)
            }
            ForEach(inbox.scripts) { item in
                Button { script = item.text; dismiss() } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Circle().fill(item.id > newSince ? Color.yellow : .clear).frame(width: 8, height: 8).padding(.top, 7)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.headline).lineLimit(1)
                            Text(item.text.replacingOccurrences(of: "\n", with: " "))
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            Text(item.dateText).font(.caption).foregroundStyle(.secondary)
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
                    if camera.hasAppleBlur {
                        Picker("Blur", selection: $camera.blurKind) {
                            Text("Standard").tag(Camera.BlurKind.everywhere)
                            Text("Apple Cinematic").tag(Camera.BlurKind.apple)
                        }
                    }
                    Picker("Stabilization", selection: $camera.stabilization) {
                        Text("Off").tag(Camera.Stabilization.off)
                        Text("Light").tag(Camera.Stabilization.light)
                        Text("Strong").tag(Camera.Stabilization.strong)
                    }
                } header: {
                    Text("Picture")
                } footer: {
                    if camera.stabilization == .strong {
                        Text(camera.hasAppleBlur && camera.blurKind == .apple
                             ? "Strong is for filming in your hand. If you flip the camera in a take, the picture stands still for a moment."
                             : "With Standard blur on, the stabilization is always light.")
                    }
                }
                Section {
                    if FileManager.default.fileExists(atPath: Log.url.path) {
                        ShareLink("Send a problem report", item: Log.url)
                    }
                } footer: {
                    Text("Version \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.bold().tint(.white) } }
        }
        .tint(.yellow)
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }
}

/// Watch the last take, send it on.
struct TakeSheet: View {
    let url: URL
    @State private var player: AVPlayer?
    @State private var length = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea(edges: .bottom)
                .onAppear { player = AVPlayer(url: url); player?.play() }
                .onDisappear { player?.pause() }
                .task {
                    let s = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                    length = Duration.seconds(s).formatted(.time(pattern: .minuteSecond))
                }
                .navigationTitle(length.isEmpty ? "Last take" : "\(length), saved \(Camera.isInPhotos(url) ? "to Photos" : "in the app")")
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
