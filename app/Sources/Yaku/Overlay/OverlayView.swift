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
    var forceLiveRefresh: () -> Void = {}
    var openSettings: () -> Void = {}
    var openModels: () -> Void = {}
    var openLogs: () -> Void = {}
    var retry: () -> Void = {}
}

/// The overlay's content: one backing per translated block, the bottom band,
/// the top live-follow capsule and the empty / permission states (SPEC 4.6 の 3〜5).
struct OverlayRootView: View {
    @Bindable var model: OverlayModel
    var actions = OverlayActions()
    @FocusState private var focusedBlock: Int?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        systemReduceMotion || AppearanceOverrides.reduceMotion
    }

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
                    OverlayBlockView(
                        block: block,
                        showSource: showsSource,
                        displayFrame: displayFrame,
                        reduceMotion: reduceMotion,
                        interactiveCard: !model.isLiveFollowEnabled || model.isLivePaused,
                        onCopy: { actions.copyBlock(block.id) }
                    )
                    .focusable(!model.isLiveFrameUnverified)
                    .focused($focusedBlock, equals: block.id)
                    .onKeyPress(.return) {
                        actions.copyBlock(block.id)
                        return .handled
                    }
                    .offset(x: displayFrame.minX - 2, y: model.windowHeight - displayFrame.maxY - 1)
                    // Positions describe the underlying source pixels. Never
                    // interpolate a card across other text after a scroll.
                    .opacity(model.isLiveFrameUnverified ? 0 : 1)
                    .allowsHitTesting(!model.isLiveFrameUnverified)
                    .accessibilityHidden(model.isLiveFrameUnverified)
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
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }

            if let toast = model.toast {
                toastView(toast)
            }

            band
        }
        .ignoresSafeArea()
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: model.isLiveFollowEnabled)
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
            GlassEffectContainer(spacing: Design.Space.s) {
                HStack(spacing: Design.Space.s) {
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
                    .disabled(model.isLiveFrameUnverified || !model.blocks.contains(where: \.hasTranslation))
                    bandButton("閉じる", systemImage: "xmark", shortcut: "Esc", active: false) {
                        actions.close()
                    }
                }
                .padding(Design.Space.xs)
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
                    .font(.system(size: Design.Font.caption, weight: .medium))
                Text(title)
                    .font(.system(size: Design.Font.caption))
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

    /// Floating top-center live-follow capsule with breathing status indicator
    /// and compact one-click controls.
    private var liveBadge: some View {
        GeometryReader { proxy in
            let rect = model.liveBadgeRect
            LiveStatusCapsule(
                isPaused: model.isLivePaused,
                isUpdating: model.isLiveUpdating,
                isPositionUnverified: model.isLiveFrameUnverified,
                isWaitingToRetry: model.isLiveRefreshWaitingToRetry,
                showsSource: showsSource,
                reduceMotion: reduceMotion,
                onTogglePause: actions.toggleLivePause,
                onForceRefresh: actions.forceLiveRefresh,
                onToggleSource: actions.toggleSource,
                onClose: actions.close
            )
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: proxy.size.height - rect.midY)
        }
        .allowsHitTesting(true)
    }

    /// Shown while the capture is being read, above the band.
    private var readingIndicator: some View {
        VStack {
            Spacer()
            HStack(spacing: Design.Space.s) {
                ProgressView()
                    .controlSize(.small)
                Text("文字を読み取っています…")
                    .font(.system(size: Design.Font.label))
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
                .font(.system(size: Design.Font.label))
                .foregroundStyle(.primary)
                .padding(.horizontal, Design.Space.m)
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
        VStack(spacing: Design.Space.m) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: Design.Font.body))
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
        .yakuGlass(in: .rect(cornerRadius: Design.Radius.well, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text)
    }
}

// MARK: - Live status capsule

/// macOS 26 Liquid Glass floating capsule showing live tracking state and
/// compact controls (Space / R / ⌥ / Esc).
private struct LiveStatusCapsule: View {
    let isPaused: Bool
    let isUpdating: Bool
    let isPositionUnverified: Bool
    let isWaitingToRetry: Bool
    let showsSource: Bool
    let reduceMotion: Bool
    let onTogglePause: () -> Void
    let onForceRefresh: () -> Void
    let onToggleSource: () -> Void
    let onClose: () -> Void

    private var statusTitle: String {
        if isPaused { return "一時停止" }
        if isWaitingToRetry { return "再試行待ち" }
        if isPositionUnverified { return "位置を確認中" }
        if isUpdating { return "更新中" }
        return "ライブ追従"
    }

    var body: some View {
        HStack(spacing: Design.Space.s) {
            HStack(spacing: 6) {
                LiveStatusIndicator(
                    isPaused: isPaused,
                    isUpdating: !isWaitingToRetry && (isUpdating || isPositionUnverified),
                    reduceMotion: reduceMotion
                )
                Text(statusTitle)
                    .font(.system(size: Design.Font.caption, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize()
            }
            // Keep button positions stable when the status text changes.
            .frame(minWidth: 96, alignment: .leading)
            .padding(.leading, Design.Space.xs)

            Divider()
                .frame(height: 14)

            HStack(spacing: Design.Space.xs) {
                LiveCapsuleControl(
                    systemImage: isPaused ? "play.fill" : "pause.fill",
                    shortcut: "Space",
                    tooltip: isPaused ? "ライブ追従を再開（Space）" : "ライブ追従を一時停止（Space）",
                    accessibilityLabel: isPaused ? "ライブ追従を再開" : "ライブ追従を一時停止",
                    active: isPaused,
                    action: onTogglePause
                )
                LiveCapsuleControl(
                    systemImage: "arrow.clockwise",
                    shortcut: "R",
                    tooltip: "今すぐ再翻訳（R）",
                    accessibilityLabel: "今すぐ再翻訳",
                    active: false,
                    action: onForceRefresh
                )
                LiveCapsuleControl(
                    systemImage: showsSource ? "eye.fill" : "eye",
                    shortcut: "⌥",
                    tooltip: "原文をチラ見（⌥ 長押し）",
                    accessibilityLabel: "原文を表示",
                    active: showsSource,
                    action: onToggleSource
                )
                LiveCapsuleControl(
                    systemImage: "xmark",
                    shortcut: "Esc",
                    tooltip: "ライブ翻訳を停止して閉じる（Esc）",
                    accessibilityLabel: "停止して閉じる",
                    active: false,
                    action: onClose
                )
            }
        }
        .padding(.horizontal, Design.Space.m)
        .padding(.vertical, Design.Space.xs)
        .yakuGlass(in: .capsule, interactive: true)
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("ライブ追従コントロール")
    }
}

/// Animated status glyph: breathing green pulse while tracking, steady amber
/// when paused, and Perspica's angular gradient ring while updating.
private struct LiveStatusIndicator: View {
    let isPaused: Bool
    let isUpdating: Bool
    let reduceMotion: Bool

    @State private var pulse = false
    @State private var spinAngle: Double = 0

    var body: some View {
        ZStack {
            if isUpdating && !isPaused {
                Circle()
                    .strokeBorder(
                        Palette.angular(angle: reduceMotion ? 0 : spinAngle),
                        lineWidth: 2
                    )
                    .frame(width: 11, height: 11)
                    .onAppear {
                        guard !reduceMotion else { return }
                        spinAngle = 0
                        withAnimation(.linear(duration: 1.0).repeatForever(autoreverses: false)) {
                            spinAngle = 360
                        }
                    }
                    .onDisappear { spinAngle = 0 }
            } else {
                if !isPaused && !reduceMotion {
                    Circle()
                        .fill(Color.green.opacity(pulse ? 0.0 : 0.42))
                        .frame(width: 7, height: 7)
                        .scaleEffect(pulse ? 2.2 : 1.0)
                        .onAppear {
                            pulse = false
                            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                                pulse = true
                            }
                        }
                        .onDisappear { pulse = false }
                }
                Circle()
                    .fill(isPaused ? Color.orange : Color.green)
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 12, height: 12)
        .accessibilityHidden(true)
    }
}

private struct LiveCapsuleControl: View {
    let systemImage: String
    let shortcut: String
    let tooltip: String
    let accessibilityLabel: String
    let active: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                Text(shortcut)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(active ? Color.accentColor : Color.primary)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(
                (active || isHovered) ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                in: .capsule
            )
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - Translated block card

/// One translated block: the backing painted with the original's background,
/// the translation in the original's colour, plus hover hairline and quick
/// peek/copy actions (SPEC 4.6 の 3).
private struct OverlayBlockView: View {
    let block: OverlayBlock
    let showSource: Bool
    let displayFrame: CGRect
    let reduceMotion: Bool
    let interactiveCard: Bool
    let onCopy: () -> Void

    @State private var visible = false
    @State private var isHovered = false
    @State private var isPeekingSource = false
    @State private var justCopied = false

    private var effectiveShowSource: Bool { showSource || isPeekingSource }
    private var text: String { effectiveShowSource ? block.source : (block.translation ?? "") }
    private var fontSize: CGFloat {
        // Showing the source uses the original line height, so the reader can
        // compare the two; the translation uses the size that was fitted.
        effectiveShowSource
            ? OverlayTextFit.originalFontSize(forLineHeight: block.lineHeight)
            : (block.layout?.fontSize ?? 12)
    }
    /// The width the backing is drawn at. A one-line block whose translation
    /// needed more room grew to the right, and the backing grew with it so the
    /// original text underneath is still covered (SPEC 4.6 の 3).
    private var width: CGFloat {
        effectiveShowSource ? block.frame.width : displayFrame.width
    }

    var body: some View {
        // The backing covers the original text and grows downward when the
        // translation needs more room (SPEC 4.6 の 3). It never shrinks below
        // the block, and it always covers what was fitted into it, so a line is
        // never clipped.
        let height = effectiveShowSource
            ? max(block.frame.height, block.lineHeight)
            : (block.resolvedFrame != nil ? displayFrame.height : max(displayFrame.height, block.layout?.textHeight ?? 0))
        let hairlineOpacity = AppearanceOverrides.increaseContrast ? 0.55 : 0.22

        ZStack(alignment: .topTrailing) {
            ZStack(alignment: .topLeading) {
                Text(text)
                    .font(.system(size: fontSize, weight: block.isBold ? .bold : .regular))
                    .foregroundStyle(block.textColor.color)
                    .multilineTextAlignment(.leading)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(effectiveShowSource)
                    .transition(.opacity)
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .clipped()
            .padding(.horizontal, 2)
            .padding(.vertical, 1)
            .background(block.background.color, in: .rect(cornerRadius: 4, style: .continuous))
                .overlay {
                    if interactiveCard && (isHovered || isPeekingSource) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(
                                (isPeekingSource ? Color.accentColor : Color.primary).opacity(hairlineOpacity),
                                lineWidth: 1
                            )
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard interactiveCard else { return }
                    triggerCopy()
                }

            if interactiveCard && (isHovered || isPeekingSource) {
                hoverQuickActions
                    .offset(x: -Design.Space.xs, y: -12)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .frame(width: width + 4, height: height + 2, alignment: .topLeading)
        .opacity(visible ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.10), value: showSource)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
                if !hovering { isPeekingSource = false }
            } else {
                withAnimation(.easeOut(duration: 0.14)) {
                    isHovered = hovering
                    if !hovering { isPeekingSource = false }
                }
            }
        }
        .onAppear {
            if reduceMotion {
                visible = true
            } else {
                withAnimation(.easeInOut(duration: 0.16)) { visible = true }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
        .accessibilityHint("この訳文をコピー")
    }

    private var hoverQuickActions: some View {
        HStack(spacing: 2) {
            Button {
                isPeekingSource.toggle()
            } label: {
                Image(systemName: isPeekingSource ? "eye.fill" : "eye")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isPeekingSource ? Color.accentColor : Color.primary)
                    .frame(width: 22, height: 20)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help(isPeekingSource ? "訳文に戻す" : "原文をチラ見")
            .accessibilityLabel(isPeekingSource ? "訳文に戻す" : "原文をチラ見")

            Divider()
                .frame(height: 10)

            Button {
                triggerCopy()
            } label: {
                Image(systemName: justCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(justCopied ? Color.green : Color.primary)
                    .frame(width: 22, height: 20)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help("この訳文をコピー")
            .accessibilityLabel("この訳文をコピー")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .yakuGlass(in: .capsule)
        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
    }

    private func triggerCopy() {
        onCopy()
        justCopied = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            justCopied = false
        }
    }
}

extension YakuCore.RGBColor {
    /// The SwiftUI colour for this value.
    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }
}
