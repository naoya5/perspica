import AppKit
import SwiftUI
import YakuCore

/// Full-screen, borderless panel that draws the translations over the screen
/// (SPEC 4.6 の 3〜4). Like the panel and the HUD it never activates the app.
final class OverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Claims mouse events only where a block or the band is, so the rest of the
/// screen keeps working.
@MainActor
final class OverlayContainerView: NSView {
    private let model: OverlayModel
    private let hosting: NSHostingView<OverlayRootView>

    init(model: OverlayModel, actions: OverlayActions) {
        self.model = model
        self.hosting = NSHostingView(rootView: OverlayRootView(model: model, actions: actions))
        super.init(frame: .zero)
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("OverlayContainerView does not support NSCoder")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        // Notice buttons and the band must also work before any OCR result.
        let notice: Bool
        switch model.phase {
        case .empty, .needsPermission, .failed: notice = true
        default: notice = false
        }
        guard notice || model.hitRects.contains(where: { $0.contains(local) }) else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        hosting.frame = bounds
    }
}

/// What the overlay's band and blocks do.
struct OverlayActions {
    var copyBlock: (Int) -> Void = { _ in }
    var copyAll: () -> Void = {}
    var close: () -> Void = {}
    var toggleSource: () -> Void = {}
    var toggleLiveFollow: () -> Void = {}
    var toggleLivePause: () -> Void = {}
    var openSettings: () -> Void = {}
    var openModels: () -> Void = {}
    var openLogs: () -> Void = {}
    var retry: () -> Void = {}
}

/// The overlay's content: one backing per translated block, the bottom band and
/// the empty / permission states (SPEC 4.6 の 3〜5).
struct OverlayRootView: View {
    @Bindable var model: OverlayModel
    var actions = OverlayActions()
    @FocusState private var focusedBlock: Int?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .allowsHitTesting(false)

            // Demo only: the picture the blocks were read from, so a screenshot
            // shows whether the backing hides the original text. It sits at the
            // window's top left, which is where the demo places it.
            if let backdrop = model.backdrop {
                Image(decorative: backdrop, scale: model.backdropScale)
                    .allowsHitTesting(false)
            }

            ForEach(Array(model.blocks.enumerated()), id: \.element.id) { index, block in
                if block.hasTranslation {
                    let displayFrame = showsSource ? block.frame : (block.resolvedFrame ?? block.frame)
                    Button {
                        actions.copyBlock(block.id)
                    } label: {
                        OverlayBlockView(block: block, showSource: showsSource, displayFrame: displayFrame)
                    }
                        .buttonStyle(.plain)
                        .focusable()
                        .focused($focusedBlock, equals: block.id)
                        .onKeyPress(.return) {
                            actions.copyBlock(block.id)
                            return .handled
                        }
                        .accessibilityHint("この訳文をコピー")
                        .offset(x: displayFrame.minX - 2, y: model.windowHeight - displayFrame.maxY - 1)
                        .animation(model.isLiveFollowEnabled ? .easeOut(duration: 0.14) : nil, value: displayFrame)
                        // SwiftUI otherwise hands the blocks to VoiceOver in the
                        // order the translations arrived, which is not the order
                        // they are read in (measured: 0, 1, 4, 2, 3 for the
                        // article sample). Priority sorts them back into the
                        // reading order the model already holds (SPEC 18).
                        .accessibilitySortPriority(Double(max(0, model.blocks.count - index)))
                }
            }

            if model.phase == .empty {
                message("訳せる文字が見つかりませんでした", systemImage: "text.viewfinder", button: nil)
            }
            if model.phase == .needsPermission {
                message(
                    "画面の文字を読むには、画面収録の許可が必要です",
                    systemImage: "rectangle.dashed.badge.record",
                    button: ("システム設定を開く", actions.openSettings)
                )
            }
            if case .failed(let text) = model.phase {
                if let failure = model.translationFailure {
                    message(
                        failure.message, systemImage: "exclamationmark.triangle.fill",
                        button: failure == .modelMissing
                            ? ("モデルを取得", actions.openModels) : ("もう一度", actions.retry),
                        secondaryButton: failure.showsLogButton ? ("ログを見る", actions.openLogs) : nil
                    )
                } else {
                    message(text, systemImage: "exclamationmark.triangle.fill", button: nil)
                }
            }

            if model.phase == .reading {
                readingIndicator
            }

            if model.isLiveFollowEnabled {
                liveBadge
            }

            if let toast = model.toast {
                toastView(toast)
            }

            band
        }
        .ignoresSafeArea()
        .onChange(of: model.translatedCount) { _, count in
            if count > 0, focusedBlock == nil {
                focusedBlock = model.blocks.first(where: \.hasTranslation)?.id
            }
        }
    }

    private var showsSource: Bool { model.optionDown || model.showSource }

    // MARK: blocks

    /// The band sits at the bottom centre (SPEC 4.6 の 4).
    private var band: some View {
        GeometryReader { proxy in
            let rect = OverlayModel.bandRect(windowSize: proxy.size)
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    bandButton("原文を表示", systemImage: "text.alignleft", shortcut: "⌥", active: showsSource) {
                        actions.toggleSource()
                    }
                    if model.canUseLiveFollow {
                        bandButton(
                            model.isLiveFollowEnabled ? "ライブ中" : "ライブ追従",
                            systemImage: "dot.radiowaves.left.and.right",
                            shortcut: "L",
                            active: model.isLiveFollowEnabled
                        ) {
                            actions.toggleLiveFollow()
                        }
                    }
                    bandButton("すべてコピー", systemImage: "doc.on.doc", shortcut: "⌘C", active: false) {
                        actions.copyAll()
                    }
                    bandButton("閉じる", systemImage: "xmark", shortcut: "Esc", active: false) {
                        actions.close()
                    }
                }
                .padding(4)
                .yakuGlass(in: .capsule)
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: proxy.size.height - rect.midY)
        }
        .allowsHitTesting(true)
    }

    private func bandButton(
        _ title: String,
        systemImage: String,
        shortcut: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 11))
                Text(shortcut)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .background(active ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .capsule)
        .help("\(title)（\(shortcut)）")
        .accessibilityLabel(title)
    }

    /// Subtle top-center indicator while live-follow mode is active, with
    /// one-click pause/resume and stop controls.
    private var liveBadge: some View {
        GeometryReader { proxy in
            let rect = OverlayModel.liveBadgeRect(windowSize: proxy.size)
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isLivePaused ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                    Text(model.isLivePaused ? "ライブ一時停止" : "ライブ")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                    if model.isLiveUpdating && !model.isLivePaused {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                Divider()
                    .frame(height: 12)
                Button {
                    actions.toggleLivePause()
                } label: {
                    Image(systemName: model.isLivePaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .help(model.isLivePaused ? "ライブ追従を再開" : "ライブ追従を一時停止")
                .accessibilityLabel(model.isLivePaused ? "ライブ追従を再開" : "ライブ追従を一時停止")

                Button {
                    actions.toggleLiveFollow()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .help("ライブ追従を停止（L）")
                .accessibilityLabel("ライブ追従を停止")
            }
            .padding(.horizontal, 12)
            .frame(width: rect.width, height: rect.height)
            .yakuGlass(in: .capsule)
            .position(x: rect.midX, y: proxy.size.height - rect.midY)
        }
        .allowsHitTesting(true)
    }

    /// Shown while the capture is being read, above the band.
    private var readingIndicator: some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("文字を読み取っています…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .yakuGlass(in: .capsule)
            .padding(.bottom, 84)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("文字を読み取っています")
    }

    /// 「コピーしました」, just above the band (SPEC 4.6 の 4).
    private func toastView(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .yakuGlass(in: .capsule)
                .padding(.bottom, 84)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    private func message(
        _ text: String,
        systemImage: String,
        button: (String, () -> Void)?,
        secondaryButton: (String, () -> Void)? = nil
    ) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            if let button {
                HStack {
                    Button(button.0) { button.1() }
                    if let secondaryButton {
                        Button(secondaryButton.0) { secondaryButton.1() }
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .yakuGlass(in: .rect(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text)
    }
}

/// One translated block: the backing painted with the original's background,
/// the translation in the original's colour (SPEC 4.6 の 3).
private struct OverlayBlockView: View {
    let block: OverlayBlock
    let showSource: Bool
    let displayFrame: CGRect

    @State private var visible = false

    private var text: String { showSource ? block.source : (block.translation ?? "") }
    private var fontSize: CGFloat {
        // Showing the source uses the original line height, so the reader can
        // compare the two; the translation uses the size that was fitted.
        showSource ? OverlayTextFit.originalFontSize(forLineHeight: block.lineHeight) : (block.layout?.fontSize ?? 12)
    }
    /// The width the backing is drawn at. A one-line block whose translation
    /// needed more room grew to the right, and the backing grew with it so the
    /// original text underneath is still covered (SPEC 4.6 の 3).
    private var width: CGFloat {
        showSource ? block.frame.width : displayFrame.width
    }

    var body: some View {
        // The backing covers the original text and grows downward when the
        // translation needs more room (SPEC 4.6 の 3). It never shrinks below
        // the block, and it always covers what was fitted into it, so a line is
        // never clipped.
        let height = showSource
            ? max(block.frame.height, block.lineHeight)
            : (block.resolvedFrame != nil ? displayFrame.height : max(displayFrame.height, block.layout?.textHeight ?? 0))
        Text(text)
            .font(.system(size: fontSize, weight: block.isBold ? .bold : .regular))
            .foregroundStyle(block.textColor.color)
            .multilineTextAlignment(.leading)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width, height: height, alignment: .topLeading)
            .clipped()
            .padding(.horizontal, 2)
            .padding(.vertical, 1)
            .background(block.background.color, in: .rect(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
            .frame(width: width + 4, height: height + 2, alignment: .topLeading)
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.16)) { visible = true }
            }
            .accessibilityLabel(text)
    }
}

extension YakuCore.RGBColor {
    /// The SwiftUI colour for this value.
    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }
}
