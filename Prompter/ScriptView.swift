import SwiftUI
import UIKit

/// The script close to the lens. The text glides with the voice, a line at the speed it is read.
/// Drag it to another place, tap a word to go there, pinch to change the size. A double tap flips the camera.
struct ScriptView: UIViewRepresentable {
    let script: String
    let tokens: [Token]
    let position: Int
    let fontSize: Double
    let sideMargin: Double
    let topInset: Double // room for the Dynamic Island
    var onMove: (Int) -> Void = { _ in }       // UTF-16 offset in the script
    var onFontSize: (Double) -> Void = { _ in }
    var onDoubleTap: () -> Void = {}

    func makeUIView(context: Context) -> ScriptScroller { ScriptScroller() }

    func updateUIView(_ v: ScriptScroller, context: Context) {
        v.onMove = onMove
        v.onFontSize = onFontSize
        v.onDoubleTap = onDoubleTap
        v.show(script: script, tokens: tokens, fontSize: fontSize, sideMargin: sideMargin, topInset: topInset)
        v.follow(position)
    }
}

final class ScriptScroller: UIView, UITextViewDelegate {
    var onMove: (Int) -> Void = { _ in }
    var onFontSize: (Double) -> Void = { _ in }
    var onDoubleTap: () -> Void = {}

    private let text = UITextView(usingTextLayoutManager: false)
    private let fade = CAGradientLayer()
    private var link: CADisplayLink?
    private var script = ""
    private var tokens: [Token] = []
    private var fontSize = 0.0, sideMargin = 0.0, topInset = 0.0
    private var width: CGFloat = 0
    private var position = 0
    private var dimmed = 0             // characters shown as read
    private var target: CGFloat = 0    // scroll offset that puts the current word on the reading line
    private var lastTick: CFTimeInterval = 0
    private var handOnText = false
    private var pinchStart = 0.0

    private var lineHeight: CGFloat { UIFont.systemFont(ofSize: fontSize, weight: .semibold).lineHeight + fontSize * 0.32 }
    /// Where the current line starts. One read line stays above it.
    private var readingLine: CGFloat { topInset + 4 + lineHeight * 0.95 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        text.isEditable = false
        text.isSelectable = false
        text.backgroundColor = .clear
        text.showsVerticalScrollIndicator = false
        text.contentInsetAdjustmentBehavior = .never
        text.textContainer.lineFragmentPadding = 0
        text.layoutManager.allowsNonContiguousLayout = false // else line places are guesses after a big jump
        text.delegate = self
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        single.require(toFail: double) // the text keeps its place when the camera flips
        for g in [double, single] { text.addGestureRecognizer(g) }
        text.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        addSubview(text)
        fade.colors = [UIColor.clear, .black, .black, .clear].map(\.cgColor)
        layer.mask = fade
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        #if targetEnvironment(simulator)
        Self.onScreen = self
        #endif
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        text.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let h = max(1, bounds.height)
        fade.locations = [topInset - 6, topInset + 12, h - 40, h].map { NSNumber(value: Double($0 / h)) }
        CATransaction.commit()
        if bounds.width != width { width = bounds.width; layOut() }
        text.textContainerInset.bottom = bounds.height
    }

    func show(script: String, tokens: [Token], fontSize: Double, sideMargin: Double, topInset: Double) {
        // At the start, and when the script changes, the words come a moment after the text.
        let new = script != self.script || tokens != self.tokens || fontSize != self.fontSize || sideMargin != self.sideMargin || topInset != self.topInset
        guard new else { return }
        self.script = script
        self.tokens = tokens
        self.fontSize = fontSize
        self.sideMargin = sideMargin
        self.topInset = topInset
        layOut()
        setNeedsLayout()
    }

    private func layOut() {
        guard fontSize > 0, width > 0 else { return }
        text.textContainerInset = UIEdgeInsets(top: readingLine, left: sideMargin, bottom: bounds.height, right: sideMargin)
        let p = NSMutableParagraphStyle()
        p.lineSpacing = fontSize * 0.32
        p.paragraphSpacing = fontSize * 0.35
        text.attributedText = NSAttributedString(string: script, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: UIColor.white, .paragraphStyle: p])
        text.layoutManager.ensureLayout(for: text.textContainer)
        dimmed = 0
        dim()
        target = offset(for: position)
        text.contentOffset.y = target
    }

    /// `position`: the next word to say.
    func follow(_ position: Int) {
        guard position != self.position else { return }
        self.position = position
        dim()
        target = offset(for: position)
    }

    private func dim() {
        let length = text.textStorage.length
        let end = position < 1 || position > tokens.count ? 0
            : position == tokens.count ? length : min(tokens[position - 1].range.upperBound, length) // all read: the last full stop too
        guard end != dimmed else { return }
        let changed = NSRange(location: min(end, dimmed), length: abs(end - dimmed))
        text.textStorage.addAttribute(.foregroundColor, value: end > dimmed ? UIColor.white.withAlphaComponent(0.42) : .white, range: changed)
        dimmed = end
    }

    /// Inside a line the offset grows with each word, so the text moves evenly and not in jumps.
    private func offset(for position: Int) -> CGFloat {
        guard !tokens.isEmpty, text.textStorage.length > 0 else { return 0 }
        let lm = text.layoutManager
        let atEnd = position >= tokens.count
        let c = atEnd ? tokens[tokens.count - 1].range.upperBound - 1 : tokens[position].range.lowerBound
        let g = lm.glyphIndexForCharacter(at: min(max(0, c), text.textStorage.length - 1))
        var line = NSRange()
        let rect = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: &line)
        let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
        let x = lm.location(forGlyphAt: g).x
        let part = used.width > 0 ? min(1, max(0, x / used.width)) : 0
        return rect.minY + part * rect.height
    }

    @objc private func tick(_ l: CADisplayLink) {
        let dt = l.timestamp - lastTick // the real time: when frames drop, the text still arrives on time
        lastTick = l.timestamp
        guard !handOnText, !text.isDecelerating else { return }
        let gap = target - text.contentOffset.y
        guard abs(gap) > 0.3 else { return }
        // Calm while reading, quick when the speaker went to another part.
        let ease = abs(gap) > lineHeight * 2.5 ? 0.16 : 0.42
        text.contentOffset.y += gap * (1 - exp(-dt / ease))
    }

    #if targetEnvironment(simulator)
    // MARK: Tests

    /// For the tests: the part of the script that a reader can see right now, without lines cut by the fade.
    static weak var onScreen: ScriptScroller?
    var state: String { "at \(text.contentOffset.y), goes to \(target), text \(text.contentSize), word \(position), \(dimmed) letters grey, last tick \(lastTick)" }
    var readable: Range<Int> {
        guard text.textStorage.length > 0 else { return 0..<0 }
        let lm = text.layoutManager, half = lineHeight / 2
        let top = text.contentOffset.y - text.textContainerInset.top + topInset + 12 + half
        let area = CGRect(x: 0, y: top, width: width, height: max(1, bounds.height - 40 - topInset - 12 - 2 * half))
        return Range(lm.characterRange(forGlyphRange: lm.glyphRange(forBoundingRect: area, in: text.textContainer), actualGlyphRange: nil)) ?? 0..<0
    }
    #endif

    // MARK: Hands

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { handOnText = true }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate: Bool) { if !willDecelerate { dropped() } }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { dropped() }

    /// The line that now stands on the reading line is the new place.
    private func dropped() {
        handOnText = false
        guard text.textStorage.length > 0 else { return }
        let lm = text.layoutManager
        let g = lm.glyphIndex(for: CGPoint(x: 0, y: text.contentOffset.y + lineHeight * 0.4), in: text.textContainer)
        var line = NSRange()
        lm.lineFragmentRect(forGlyphAt: g, effectiveRange: &line)
        onMove(lm.characterIndexForGlyph(at: line.location))
    }

    @objc private func doubleTapped() { onDoubleTap() }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard text.textStorage.length > 0 else { return }
        var p = g.location(in: text)
        p.x -= text.textContainerInset.left
        p.y -= text.textContainerInset.top
        onMove(text.layoutManager.characterIndex(for: p, in: text.textContainer, fractionOfDistanceBetweenInsertionPoints: nil))
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchStart = fontSize }
        if g.state == .changed { onFontSize(min(64, max(18, (pinchStart * g.scale).rounded()))) }
    }
}
