import Combine
import SwiftUI
import UIKit

@main
struct PrompterApp: App {
    init() {
        if let u = Bundle.main.url(forResource: "pinyin", withExtension: "txt"), let t = try? String(contentsOf: u, encoding: .utf8) {
            Pinyin.load(t)
        }
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// The script and the speaker's place in it.
final class Prompter: ObservableObject {
    @Published private(set) var position = 0
    private(set) var follower = Follower(script: "")

    func load(_ script: String) {
        follower = Follower(script: script)
        position = 0
    }

    func jump(toOffset offset: Int) {
        follower.jump(to: follower.index(atOffset: offset))
        position = follower.position
    }

    func hear(_ text: String, segment: Int) {
        guard follower.hear(text, segment: segment) else { return }
        if abs(follower.position - position) > 12 { Log.add("jump \(position) -> \(follower.position) at: \(text.suffix(30))") }
        position = follower.position
    }
}

/// Where the text stands, in points below the Dynamic Island. It always shows some lines and never runs into the controls.
struct TextPlace: Equatable {
    static let least = 120.0
    let room, low, height: Double

    init(room: Double, low: Double, height: Double) {
        self.room = max(Self.least, room)
        self.low = min(max(0, low), self.room - Self.least)
        self.height = min(max(Self.least, height), self.room - self.low)
    }

    func moved(by d: Double) -> TextPlace { TextPlace(room: room, low: low + d, height: height) }
    func taller(by d: Double) -> TextPlace { TextPlace(room: room, low: low, height: height + d) }
}

struct ContentView: View {
    @StateObject private var camera = Camera()
    @StateObject private var prompter = Prompter()
    @StateObject private var inbox = ScriptInbox()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("script") private var script = sampleScript
    @AppStorage("fontSize") private var fontSize = 32.0
    @AppStorage("textHeight") private var textHeight = 0.42 // lower edge when the text stands at the top, part of the picture
    @AppStorage("textLow") private var textLow = 0.0 // how far the text was moved down, part of the picture
    @AppStorage("sideMargin") private var sideMargin = 22.0
    @State private var sheet: Sheet?
    @State private var placeAtStart: TextPlace? // when a finger took one of the two handles

    enum Sheet: String, Identifiable { case script, inbox, settings, take; var id: String { rawValue } }

    var body: some View {
        GeometryReader { geo in
            let top = geo.safeAreaInsets.top
            let W = geo.size.width, H = geo.size.height + top + geo.safeAreaInsets.bottom
            let picture = min(W * 16 / 9, H)
            let controlRow = max(96, H - picture - geo.safeAreaInsets.bottom + 8), underControls = max(8, geo.safeAreaInsets.bottom - 8)
            // The text ends above the mic, the zoom steps and the blur slider.
            let place = TextPlace(room: H - controlRow - underControls - 120 - top, low: picture * textLow, height: picture * textHeight - top)
            ZStack(alignment: .top) {
                Color.black
                PreviewView(camera: camera, onRecordButton: toggleRecording)
                    .frame(width: W, height: picture)
                shade(place, top: top)
                scriptArea(place, top: top, picture: picture)
                VStack(spacing: 0) {
                    Spacer()
                    overPicture
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                        .background { // so the white signs also show on a white shirt
                            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.45), location: 0.45),
                                                   .init(color: .black.opacity(0.6), location: 1)], startPoint: .top, endPoint: .bottom)
                                .padding(.top, -60).allowsHitTesting(false)
                        }
                    controls
                        .padding(.horizontal, 26)
                        .frame(height: controlRow)
                        .padding(.bottom, underControls)
                }
            }
            .ignoresSafeArea()
        }
        .background(.black)
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .task { await begin() }
        .onChange(of: script) { prompter.load(script) }
        .onChange(of: scenePhase) {
            if scenePhase == .active { Task { await inbox.refresh() } }
            if scenePhase == .background { camera.stopRecording() }
        }
        .sheet(item: $sheet) { s in
            switch s {
            case .script, .inbox: ScriptSheet(script: $script, inbox: inbox, page: s)
            case .settings: SettingsSheet(camera: camera, fontSize: $fontSize, sideMargin: $sideMargin)
            case .take: if let url = camera.lastTake { TakeSheet(url: url) }
            }
        }
    }

    private func begin() async {
        prompter.load(script)
        camera.speech.onText = { text, segment in prompter.hear(text, segment: segment) }
        camera.speech.onProblem = { camera.say($0, stay: true) }
        UIApplication.shared.isIdleTimerDisabled = true
        #if targetEnvironment(simulator)
        if TestRun.isOn {
            await TestRun.go(camera: camera, prompter: prompter, inbox: inbox, setScript: { script = $0 },
                             toggle: toggleRecording, open: { sheet = $0 })
            return
        }
        #endif
        async let mail: Void = inbox.refresh()
        await camera.start()
        await mail
    }

    // MARK: Script

    private func scriptArea(_ place: TextPlace, top: Double, picture: Double) -> some View {
        let inset = min(12, top) // where the text fades out
        return ScriptView(script: script, tokens: prompter.follower.tokens, position: prompter.position,
                          fontSize: fontSize, sideMargin: sideMargin, topInset: inset,
                          onMove: { prompter.jump(toOffset: $0) }, onFontSize: { fontSize = $0 },
                          onDoubleTap: { camera.flip() })
            .frame(height: inset + place.height)
            .overlay(alignment: .top) {
                if !camera.isRecording { moveHandle(place, picture: picture) }
            }
            .overlay(alignment: .bottom) {
                if !camera.isRecording { heightHandle(place, top: top, picture: picture) }
            }
            .padding(.top, top - inset + place.low)
    }

    /// The dark ground under the text. At the top it goes to the edge of the screen, lower down it fades in.
    private func shade(_ place: TextPlace, top: Double) -> some View {
        let start = max(0, top + place.low - 70), text = top + place.low - start
        let height = text + place.height + 50
        return LinearGradient(stops: [.init(color: .black.opacity(0.72 * (1 - min(1, place.low / 50))), location: 0),
                                      .init(color: .black.opacity(0.7), location: text / height),
                                      .init(color: .black.opacity(0.62), location: 0.78),
                                      .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
            .frame(height: height)
            .padding(.top, start)
            .allowsHitTesting(false)
    }

    /// Drag to move the text up or down. It stays there, also after the app was closed.
    private func moveHandle(_ place: TextPlace, picture: Double) -> some View {
        Image(systemName: "arrow.up.and.down").font(.system(size: 13, weight: .bold))
            .frame(width: 48, height: 24)
            .background(.black.opacity(0.55), in: Capsule())
            .overlay { Capsule().stroke(.white.opacity(0.4)) }
            .frame(width: 120, height: 44).contentShape(Rectangle())
            .gesture(handle(place) { start, moved in textLow = start.moved(by: moved).low / picture })
            .accessibilityElement()
            .accessibilityLabel("Move text")
    }

    /// Drag to show more or less text.
    private func heightHandle(_ place: TextPlace, top: Double, picture: Double) -> some View {
        Capsule().fill(.white.opacity(0.55)).frame(width: 40, height: 4)
            .frame(width: 120, height: 36).contentShape(Rectangle())
            .offset(y: 32)
            .gesture(handle(place) { start, moved in textHeight = (start.taller(by: moved).height + top) / picture })
            .accessibilityElement()
            .accessibilityLabel("Text height")
    }

    private func handle(_ place: TextPlace, _ change: @escaping (TextPlace, Double) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                let start = placeAtStart ?? place
                placeAtStart = start
                change(start, v.translation.height)
            }
            .onEnded { _ in placeAtStart = nil }
    }

    // MARK: Controls

    /// Lines that lie on the lower edge of the picture.
    private var overPicture: some View {
        VStack(spacing: 14) {
            if !camera.notice.isEmpty {
                Text(camera.notice).font(.footnote.weight(.semibold)).multilineTextAlignment(.center)
            }
            if camera.blurOn, !camera.isRecording {
                HStack(spacing: 12) {
                    Image(systemName: "camera.aperture").font(.footnote)
                    Slider(value: $camera.blurStrength, in: 0...1).tint(.yellow)
                        .background { Capsule().fill(.white.opacity(0.4)).frame(height: 4) }
                }
                .frame(maxWidth: 230)
                .accessibilityLabel("Blur strength")
            }
            if inbox.newCount > 0, !camera.isRecording {
                Button { sheet = .inbox } label: {
                    Text(inbox.newCount == 1 ? "New script: \(inbox.scripts[0].title)" : "\(inbox.newCount) new scripts")
                        .font(.subheadline.weight(.bold)).foregroundStyle(.yellow).lineLimit(1)
                }
            }
            HStack(spacing: 0) { // the zoom steps stand in the middle of the free room, so no name runs into them
                micMenu.layoutPriority(1)
                Spacer(minLength: 14)
                HStack(spacing: camera.zoomSteps.count > 3 ? 8 : 22) { // each step is 36 points wide or more
                    ForEach(camera.zoomSteps, id: \.self) { z in
                        let on = abs(camera.zoom - z) < 0.05
                        Button { camera.setZoom(z) } label: {
                            Text(on ? String(format: "%gx", z) : String(format: "%g", z))
                                .font(.system(size: on ? 17 : 15, weight: .bold).monospacedDigit())
                                .foregroundStyle(on ? .yellow : .white)
                                .frame(minWidth: 28, minHeight: 36)
                        }
                    }
                }
                .fixedSize()
                Spacer(minLength: 14)
                Group {
                    if let since = camera.recordingSince {
                        Text(since, style: .timer).font(.system(size: 17, weight: .bold).monospacedDigit()).foregroundStyle(.red)
                            .multilineTextAlignment(.trailing).lineLimit(1).minimumScaleFactor(0.7)
                    } else {
                        Button { sheet = .settings } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 19, weight: .semibold)) }
                            .accessibilityLabel("Settings")
                    }
                }
                .frame(width: 56, alignment: .trailing) // room for the time, so nothing moves when a take starts
            }
        }
        .shadow(color: .black.opacity(0.7), radius: 3, y: 1)
    }

    /// The mic in use, with its live level. Yellow means the iPhone's own mic.
    private var micMenu: some View {
        Menu {
            ForEach(camera.mics, id: \.uid) { port in Button(port.portName) { camera.select(port) } }
        } label: {
            HStack(spacing: 7) {
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(0..<5) { i in
                        Capsule().fill(camera.level > Float(i) * 0.17 + 0.1 ? .green : .white.opacity(0.35))
                            .frame(width: 3, height: 6 + CGFloat(i) * 2.5)
                    }
                }
                Text(camera.micName).font(.system(size: 12, weight: .semibold))
                    .lineLimit(camera.micName.count > 14 ? 2 : 1).minimumScaleFactor(0.8)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(camera.micIsExternal ? .white : .yellow)
            }
        }
        .disabled(camera.isRecording)
        .accessibilityLabel("Microphone \(camera.micName)")
    }

    private var controls: some View {
        HStack(spacing: 0) {
            icon("text.alignleft", "Script") { sheet = .script }.opacity(camera.isRecording ? 0 : 1)
            Spacer()
            icon("camera.aperture", "Blur", on: camera.blurOn) { camera.blurOn.toggle() }.opacity(camera.isRecording ? 0 : 1)
            Spacer()
            Button(action: toggleRecording) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                    RoundedRectangle(cornerRadius: camera.isRecording ? 7 : 31).fill(.red)
                        .frame(width: camera.isRecording ? 30 : 62, height: camera.isRecording ? 30 : 62)
                        .animation(.snappy(duration: 0.2), value: camera.isRecording)
                }
            }
            .accessibilityLabel(camera.isRecording ? "Stop" : "Record")
            Spacer()
            icon("arrow.triangle.2.circlepath", "Flip camera") { camera.flip() }
            Spacer()
            Button { sheet = .take } label: { TakeThumbnail(url: camera.lastTake) }
                .disabled(camera.lastTake == nil).opacity(camera.isRecording || camera.lastTake == nil ? 0 : 1)
                .accessibilityLabel("Last take")
        }
    }

    private func icon(_ name: String, _ label: String, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 23, weight: .semibold))
                .foregroundStyle(on ? .yellow : .white)
                .frame(width: 46, height: 46).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    /// The take starts where the text stands. After the last line it starts at the top again.
    private func toggleRecording() {
        if camera.isRecording { camera.stopRecording(); return }
        if prompter.position >= prompter.follower.tokens.count - 3 { prompter.jump(toOffset: 0) }
        camera.startRecording()
    }
}

let sampleScript = """
大家好，我是 Leo。今天我们聊一聊怎么申请清华。
Most people think the hardest part is the exam. It is not.
真正难的是你的 personal statement，因为它要讲清楚你为什么来中国。
"""
