import AVFoundation
import SwiftUI
import UIKit

@main
struct PrompterApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class Prompter: ObservableObject {
    @Published private(set) var position = 0
    private(set) var matcher = ScriptMatcher(script: "")

    func load(_ script: String) {
        matcher = ScriptMatcher(script: script)
        position = 0
    }

    func reset() {
        matcher.reset()
        position = 0
    }

    func jump(toCharacter offset: Int) {
        matcher.jump(to: matcher.tokenIndex(atCharacter: offset))
        position = matcher.position
    }

    func hear(_ transcript: String) {
        if matcher.update(transcript: transcript) { position = matcher.position }
    }
}

struct ContentView: View {
    @StateObject private var rec = Recorder()
    @StateObject private var prompter = Prompter()
    @StateObject private var inbox = ScriptInbox()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("script") private var script = sampleScript
    @AppStorage("fontSize") private var fontSize = 30.0
    @AppStorage("voiceMode") private var voiceMode = "both"
    // Text box layout, as fractions of the screen. Saved between launches.
    @AppStorage("boxTop") private var boxTop = 0.0
    @AppStorage("boxHeight") private var boxHeight = 0.4
    @AppStorage("boxWidth") private var boxWidth = 1.0
    @State private var dragStart: (top: Double, height: Double, width: Double)?
    @State private var editing = false
    @State private var editorTab = "script"
    @State private var heard = ""
    @State private var speechStatus = ""
    private let demo = ProcessInfo.processInfo.arguments.contains("-demo") || speechTestFile != nil

    var body: some View {
        ZStack {
            if demo {
                LinearGradient(colors: [.gray, .black], startPoint: .top, endPoint: .bottom)
                    .overlay(Image(systemName: "person.fill").font(.system(size: 220)).foregroundStyle(.white.opacity(0.15)))
                    .ignoresSafeArea()
            } else {
                CameraPreview(session: rec.session, onPinch: { rec.pinch(began: $0, scale: $1) }).ignoresSafeArea()
            }
            GeometryReader { geo in
                let W = geo.size.width, H = geo.size.height
                let w = W * boxWidth, h = H * boxHeight
                ZStack(alignment: .topLeading) {
                    PrompterText(script: script, tokens: prompter.matcher.tokens,
                                 position: prompter.position, fontSize: fontSize,
                                 onTap: { prompter.jump(toCharacter: $0) })
                        .frame(width: w, height: h)
                        .background(.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: boxWidth < 0.99 ? 14 : 0))
                        .overlay(alignment: .bottom) { moveHandle(screenHeight: H).offset(y: 28) } // below the text
                        .overlay(alignment: .bottomTrailing) { resizeHandle(screenWidth: W, screenHeight: H) }
                        .offset(x: (W - w) / 2, y: H * boxTop)
                    if rec.isRecording {
                        Text(heard.isEmpty ? speechStatus : "\(heard)  ·  \(speechStatus)")
                            .font(.caption2).foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                            .frame(width: W)
                            .offset(y: H * boxTop + h + 34)
                    }
                }
            }
            VStack {
                Spacer()
                controls
            }
        }
        .statusBarHidden()
        .task {
            prompter.load(script)
            rec.speech.onTranscript = { text in
                prompter.hear(text)
                heard = String(text.suffix(24))
            }
            rec.speech.onStatus = { text in
                speechStatus = text
            }
            UIApplication.shared.isIdleTimerDisabled = true
            // v4: mixed mode tracks best in tests (12/12 lines vs 8-10 for Chinese only). Switch once.
            if !UserDefaults.standard.bool(forKey: "v4VoiceDefault") {
                UserDefaults.standard.set(true, forKey: "v4VoiceDefault")
                voiceMode = "both"
            }
            if !demo { await inbox.refresh() }
            if let file = speechTestFile { await runSpeechTest(file) } else if demo { await runDemo() } else { await rec.start() }
        }
        .onChange(of: script) { prompter.load(script) }
        .onChange(of: scenePhase) { if scenePhase == .active { Task { await inbox.refresh() } } }
        .sheet(isPresented: $editing) { ScriptEditor(script: $script, voiceMode: $voiceMode, inbox: inbox, tab: $editorTab) }
    }

    /// Drag to move the box up or down. Double-tap to reset the layout.
    private func moveHandle(screenHeight H: Double) -> some View {
        Capsule().fill(.white.opacity(0.8)).frame(width: 44, height: 5)
            .frame(width: 88, height: 28).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { v in
                    let start = dragStart ?? (boxTop, boxHeight, boxWidth)
                    dragStart = start
                    boxTop = min(max(start.top + v.translation.height / H, 0), 1 - boxHeight)
                }
                .onEnded { _ in dragStart = nil })
            .onTapGesture(count: 2) { boxTop = 0; boxHeight = 0.4; boxWidth = 1 }
    }

    /// Drag the corner to change width (stays centred) and height.
    private func resizeHandle(screenWidth W: Double, screenHeight H: Double) -> some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            .frame(width: 30, height: 30).background(.black.opacity(0.5), in: Circle())
            .padding(6).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { v in
                    let start = dragStart ?? (boxTop, boxHeight, boxWidth)
                    dragStart = start
                    boxWidth = min(max(start.width + 2 * v.translation.width / W, 0.4), 1)
                    boxHeight = min(max(start.height + v.translation.height / H, 0.15), 1 - boxTop)
                }
                .onEnded { _ in dragStart = nil })
    }

    private var controls: some View {
        VStack(spacing: 14) {
            if inbox.newCount > 0, !rec.isRecording {
                HStack(spacing: 10) {
                    Button { editorTab = "inbox"; editing = true } label: {
                        Label(inbox.newCount == 1 ? "New script: \(inbox.scripts[0].title)" : "\(inbox.newCount) new scripts",
                              systemImage: "tray.and.arrow.down.fill").lineLimit(1)
                    }
                    Button { inbox.markAllSeen() } label: { Image(systemName: "xmark") }
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.blue.opacity(0.85), in: Capsule())
            }
            if !rec.message.isEmpty {
                Text(rec.message).font(.footnote).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
            }
            HStack(spacing: 10) {
                Image(systemName: "textformat.size")
                Slider(value: $fontSize, in: 18...56)
            }
            HStack(spacing: 8) {
                Image(systemName: rec.isExternalMic ? "mic.fill" : "iphone")
                Text(rec.isExternalMic ? rec.inputName : "iPhone mic")
                    .foregroundStyle(rec.isExternalMic ? .white : .orange)
                    .lineLimit(1)
                GeometryReader { g in
                    Capsule().fill(.white.opacity(0.2))
                        .overlay(alignment: .leading) {
                            Capsule().fill(.green).frame(width: g.size.width * CGFloat(rec.level))
                        }
                }
                .frame(height: 6)
            }
            .font(.footnote)
            if rec.cinematicActive {
                HStack(spacing: 10) {
                    Text(String(format: "f/%.1f", rec.aperture)).font(.caption.monospacedDigit().bold())
                    Slider(value: Binding(get: { rec.aperture }, set: { rec.setAperture($0) }), in: rec.apertureRange)
                }
            }
            HStack(spacing: 8) {
                Button { rec.cinematic.toggle() } label: {
                    Text("电影")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(rec.cinematicActive ? .black : .white)
                        .padding(.horizontal, 10).frame(height: 34)
                        .background(rec.cinematicActive ? Color.yellow : Color.black.opacity(0.5), in: Capsule())
                }
                .disabled(rec.isRecording)
                ForEach(rec.zoomOptions, id: \.self) { z in
                    let on = abs(rec.zoom - z) < 0.05
                    Button { rec.setZoom(z) } label: {
                        Text(on ? String(format: "%gx", z) : String(format: "%g", z))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(on ? .yellow : .white)
                            .frame(width: on ? 40 : 34, height: on ? 40 : 34)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                }
            }
            HStack {
                Button { editorTab = "script"; editing = true } label: {
                    Image(systemName: "doc.text").font(.title2)
                        .frame(width: 52, height: 52).background(.ultraThinMaterial, in: Circle())
                }
                .disabled(rec.isRecording)
                Button { rec.stabilize.toggle() } label: {
                    VStack(spacing: 1) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 15))
                        Text(rec.stabilize ? "防抖" : "Off").font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(rec.stabilize ? .yellow : .white)
                    .frame(width: 52, height: 52).background(.ultraThinMaterial, in: Circle())
                }
                Spacer()
                Button(action: toggleRecording) {
                    ZStack {
                        Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                        if rec.isRecording {
                            RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 30, height: 30)
                        } else {
                            Circle().fill(.red).frame(width: 64, height: 64)
                        }
                    }
                }
                Spacer()
                Button { rec.flip() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title2)
                        .frame(width: 52, height: 52).background(.ultraThinMaterial, in: Circle())
                }
                Menu {
                    ForEach(rec.inputs, id: \.uid) { port in
                        Button(port.portName) { rec.select(port) }
                    }
                } label: {
                    Image(systemName: "mic").font(.title2)
                        .frame(width: 52, height: 52).background(.ultraThinMaterial, in: Circle())
                }
                .disabled(rec.isRecording)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24)
        .padding(.bottom, 20)
    }

    /// Simulator speech test: plays an audio file from Documents into the real recognizer,
    /// through the same append path as the mic, and writes a log to Documents/speechtest.txt.
    @MainActor private func runSpeechTest(_ name: String) async {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var log = ""
        // Optional "-script <file>": a test script in Documents. Log the token count at each line end.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-script"), i + 1 < args.count,
           let text = try? String(contentsOf: docs.appendingPathComponent(args[i + 1]), encoding: .utf8) {
            script = text.trimmingCharacters(in: .whitespacesAndNewlines)
            prompter.load(script)
        }
        var count = 0
        for (k, line) in script.components(separatedBy: "\n").enumerated() {
            count += Tokenizer.tokenize(line).count
            log += "lineEnd \(k + 1) \(count)\n"
        }
        var t0 = Date()
        var lastPos = -1
        rec.speech.onTranscript = { t in
            prompter.hear(t)
            heard = String(t.suffix(24))
            log += "heard: \(t) -> position \(prompter.position)\n"
            if prompter.position != lastPos {
                lastPos = prompter.position
                log += String(format: "t=%.2f pos=%d\n", Date().timeIntervalSince(t0), lastPos)
            }
        }
        rec.speech.onStatus = { st in
            speechStatus = st
            log += "status: \(st)\n"
        }
        rec.speech.onDebug = { d in log += String(format: "t=%.2f ", Date().timeIntervalSince(t0)) + d + "\n" }
        log += "authorized: \(await rec.speech.requestAccess())\n"
        rec.inputName = "Test audio"
        rec.isExternalMic = true
        prompter.reset()
        rec.isRecording = true
        rec.speech.contextualStrings = englishWords(in: script)
        // Optional "-voice zh|en|both" overrides the saved voice mode.
        if let v = args.firstIndex(of: "-voice"), v + 1 < args.count { voiceMode = args[v + 1] }
        log += "voice: \(voiceMode)\n"
        rec.speech.start(mode: voiceMode)
        do {
            let asset = AVURLAsset(url: docs.appendingPathComponent(name))
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                throw NSError(domain: "speechtest", code: 1, userInfo: [NSLocalizedDescriptionKey: "no audio track"])
            }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(out)
            reader.startReading()
            t0 = Date() // times in the log count from the start of the audio
            var played = 0.0
            while let sb = out.copyNextSampleBuffer() {
                rec.speech.append(sb)
                rec.level = Float.random(in: 0.4...0.9)
                let d = CMSampleBufferGetDuration(sb).seconds
                played += d.isFinite && d > 0 ? d : 0.02
                // Real-time pace against the clock, so log times match the audio file.
                let wait = played - Date().timeIntervalSince(t0)
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            }
        } catch {
            log += "audio error: \(error.localizedDescription)\n"
        }
        try? await Task.sleep(for: .seconds(3))
        rec.speech.stop()
        rec.isRecording = false
        log += "final position: \(prompter.position) of \(prompter.matcher.tokens.count) tokens\n"
        try? log.write(to: docs.appendingPathComponent("speechtest.txt"), atomically: true, encoding: .utf8)
    }

    /// Simulator demo: no camera or mic, so it feeds recognizer-style partial transcripts
    /// (one per word, with a homophone error) into the real matcher.
    @MainActor private func runDemo() async {
        rec.zoomOptions = [0.5, 1, 2, 3]
        inbox.scripts = [
            SentScript(id: 3, title: "清华申请 口播", text: sampleScript, created_at: "2026-12-10T08:05:00Z"),
            SentScript(id: 2, title: "Why China, not the US", text: "Most of my friends went to the US.\n我选择了中国。", created_at: "2026-12-10T08:04:00Z"),
            SentScript(id: 1, title: "HSK 五级 30 天", text: "HSK 五级其实没有你想的那么难。", created_at: "2026-12-10T08:03:00Z"),
        ]
        rec.inputName = "DJI Mic 2"
        rec.isExternalMic = true
        try? await Task.sleep(for: .seconds(2))
        rec.isRecording = true
        let utterances = [
            "大家好，我是Leo。今天我们辽一辽怎么申请清华",
            "Most people think the hardest part is the exam it is not",
            "真正难的是你的personal statement因为它要讲清楚你为什么来中国",
        ]
        for text in utterances {
            for t in Tokenizer.tokenize(text) {
                rec.speech.onTranscript?((text as NSString).substring(to: NSMaxRange(t.range)))
                rec.level = Float.random(in: 0.4...0.9)
                try? await Task.sleep(for: .milliseconds(t.key.count > 3 ? 420 : 280))
            }
            rec.level = 0.05
            try? await Task.sleep(for: .milliseconds(700))
        }
        try? await Task.sleep(for: .seconds(1))
        rec.isRecording = false
        rec.message = "Saved to Photos"
        try? await Task.sleep(for: .seconds(3))
        editorTab = "inbox"
        editing = true
    }

    private func toggleRecording() {
        if rec.isRecording {
            rec.stopRecording()
        } else {
            prompter.reset()
            heard = ""
            speechStatus = ""
            rec.speechMode = voiceMode
            rec.speech.contextualStrings = englishWords(in: script)
            rec.startRecording()
        }
    }

    /// English words of the script, as hints for the recognizers.
    private func englishWords(in text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { !($0.isASCII && $0.isLetter) })
            .map(String.init)
            .filter { $0.count > 1 && seen.insert($0.lowercased()).inserted }
            .prefix(100).map { $0 }
    }
}

private let speechTestFile: String? = {
    let a = ProcessInfo.processInfo.arguments
    guard let i = a.firstIndex(of: "-speechtest"), i + 1 < a.count else { return nil }
    return a[i + 1]
}()

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onPinch: ((Bool, CGFloat) -> Void)? = nil

    final class Coordinator: NSObject {
        var onPinch: ((Bool, CGFloat) -> Void)?
        @objc func pinched(_ g: UIPinchGestureRecognizer) {
            if g.state == .began || g.state == .changed { onPinch?(g.state == .began, g.scale) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.onPinch = onPinch
        v.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator,
                                                        action: #selector(Coordinator.pinched(_:))))
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) { context.coordinator.onPinch = onPinch }
}

/// The script, near the camera. Read text dims; the current line sits near the top.
struct PrompterText: UIViewRepresentable {
    let script: String
    let tokens: [ScriptToken]
    let position: Int
    let fontSize: Double
    var onTap: ((Int) -> Void)? = nil

    final class Coordinator: NSObject {
        var onTap: ((Int) -> Void)?
        var lastScript = ""
        var lastPosition = -1
        var lastFont = 0.0

        /// Tap on a word: report its character offset in the script.
        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let v = g.view as? UITextView, v.textStorage.length > 0 else { return }
            var p = g.location(in: v)
            p.x -= v.textContainerInset.left
            p.y -= v.textContainerInset.top
            let i = v.layoutManager.characterIndex(for: p, in: v.textContainer,
                                                   fractionOfDistanceBetweenInsertionPoints: nil)
            onTap?(i)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView(usingTextLayoutManager: false)
        v.isEditable = false
        v.isSelectable = false
        v.backgroundColor = .clear
        v.showsVerticalScrollIndicator = false
        v.textContainerInset = UIEdgeInsets(top: 16, left: 18, bottom: 600, right: 18)
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator,
                                                      action: #selector(Coordinator.tapped(_:))))
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        let c = context.coordinator
        c.onTap = onTap
        guard script != c.lastScript || position != c.lastPosition || fontSize != c.lastFont else { return }
        let textChanged = script != c.lastScript || fontSize != c.lastFont
        c.lastScript = script
        c.lastPosition = position
        c.lastFont = fontSize

        let length = (script as NSString).length
        if textChanged {
            let para = NSMutableParagraphStyle()
            para.lineSpacing = fontSize * 0.35
            v.attributedText = NSAttributedString(string: script, attributes: [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: para,
            ])
        }
        // Recolor in place: replacing the text would reset the scroll position.
        let readEnd = min(length, position > 0 && position <= tokens.count ? NSMaxRange(tokens[position - 1].range) : 0)
        let storage = v.textStorage
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: UIColor.white, range: NSRange(location: 0, length: length))
        storage.addAttribute(.foregroundColor, value: UIColor.white.withAlphaComponent(0.35),
                             range: NSRange(location: 0, length: readEnd))
        storage.endEditing()

        guard length > 0 else { return }
        let animated = !textChanged
        DispatchQueue.main.async {
            let lm = v.layoutManager
            lm.ensureLayout(for: v.textContainer)
            let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: min(readEnd, length - 1), length: 1),
                                       actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: glyphs, in: v.textContainer)
            // Keep one read line above the current line.
            let y = position == 0 ? 0 : max(0, rect.minY + v.textContainerInset.top - fontSize * 1.6)
            if abs(v.contentOffset.y - y) > 1 {
                v.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
            }
        }
    }
}

struct ScriptEditor: View {
    @Binding var script: String
    @Binding var voiceMode: String
    @ObservedObject var inbox: ScriptInbox
    @Binding var tab: String // "script" or "inbox"
    @State private var newSince = 0 // scripts above this id show a blue dot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Picker("Page", selection: $tab) {
                    Text("Script").tag("script")
                    Text(inbox.newCount > 0 ? "Inbox (\(inbox.newCount) new)" : "Inbox (\(inbox.scripts.count))").tag("inbox")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                if tab == "inbox" { inboxList } else { editor }
            }
            .task {
                newSince = inbox.seenID
                await inbox.refresh()
                if tab == "inbox" { inbox.markAllSeen() }
            }
            .onChange(of: tab) { if tab == "inbox" { inbox.markAllSeen() } }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if tab == "script" {
                        Button("Paste") { if let s = UIPasteboard.general.string { script = s } }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }

    private var editor: some View {
        VStack(spacing: 8) {
            Picker("Voice", selection: $voiceMode) {
                Text("中英混合 (best)").tag("both")
                Text("中文").tag("zh")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            TextEditor(text: $script)
                .font(.body)
                .padding(.horizontal)
        }
    }

    /// Every script sent to the inbox, newest first. Tap to load, swipe to delete.
    private var inboxList: some View {
        List {
            if inbox.needsKey {
                VStack(alignment: .leading, spacing: 8) {
                    Text(inbox.status).foregroundStyle(.secondary)
                    Button { Task { await inbox.pasteKey() } } label: {
                        Label("Paste inbox key", systemImage: "key.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if inbox.scripts.isEmpty {
                Text(inbox.status.isEmpty ? "No scripts yet. Ask Claude to send one to Prompter." : inbox.status)
                    .foregroundStyle(.secondary)
            }
            ForEach(inbox.scripts) { item in
                Button {
                    script = item.text
                    tab = "script"
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Circle().fill(item.id > newSince ? Color.blue : Color.clear).frame(width: 8, height: 8).padding(.top, 6)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.headline).lineLimit(1)
                            Text(item.text.replacingOccurrences(of: "\n", with: " "))
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            Text(item.dateText).font(.caption2).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 0)
                        if item.text == script { Image(systemName: "checkmark").foregroundStyle(.green) }
                    }
                }
                .foregroundStyle(.primary)
            }
            .onDelete { rows in
                for r in rows { let item = inbox.scripts[r]; Task { await inbox.delete(item) } }
            }
        }
        .listStyle(.plain)
        .refreshable { await inbox.refresh() }
    }
}

let sampleScript = """
大家好，我是 Leo。今天我们聊一聊怎么申请清华。
Most people think the hardest part is the exam. It is not.
真正难的是你的 personal statement，因为它要讲清楚你为什么来中国。
"""
