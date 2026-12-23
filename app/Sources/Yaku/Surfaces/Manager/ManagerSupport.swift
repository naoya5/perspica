import AppKit
import SwiftUI
import YakuCore

/// Hosts `GlowLayerView` inside a SwiftUI view, so the manager's translation
/// pane can show the same processing light as the panel (SPEC 6.5) without a
/// `TimelineView` re-rendering the tree.
struct ProcessingGlowOverlay: NSViewRepresentable {
    var active: Bool
    var cornerRadius: CGFloat
    var cycleSeconds: Double

    func makeNSView(context: Context) -> GlowLayerView {
        let view = GlowLayerView()
        return view
    }

    func updateNSView(_ view: GlowLayerView, context: Context) {
        view.configure(
            active: active,
            cornerRadius: cornerRadius,
            cycleSeconds: cycleSeconds,
            reduceMotion: AppearanceOverrides.reduceMotion
        )
    }
}

/// Reports the `NSWindow` a SwiftUI scene is displayed in, so the app can put
/// the app back into `.accessory` when the last hand-opened window closes.
struct WindowProbe: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    final class ProbeView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                // SwiftUI normally saves frames to the app's real defaults,
                // even when our own settings use a demo JSON file.
                if AppPaths.isUsingDataDirectory {
                    window.setFrameAutosaveName("")
                    window.isRestorable = false
                }
                onWindow?(window)
            }
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onWindow = onWindow
    }
}

/// Brings a user-opened window to the front.
@MainActor
final class WindowActivation {
    static let shared = WindowActivation()

    func activate(_ window: NSWindow, needsSceneSettle: Bool = true) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        AppLog.write("window: appeared; activation policy regular visible=\(window.isVisible) "
            + "num=\(window.windowNumber) level=\(window.level.rawValue) active=\(NSApp.isActive)")
        guard needsSceneSettle else { return }
        // SwiftUI settles the scene's own window state right after the view
        // appears, which can undo the ordering above, so it is repeated once
        // the run loop has finished that pass.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.show(window)
        }
    }

    private func show(_ window: NSWindow) {
        guard window.isVisible == false || window.occlusionState.contains(.visible) == false else {
            AppLog.write("window: settle ok num=\(window.windowNumber)")
            return
        }
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        AppLog.write("window: settle re-ordered num=\(window.windowNumber) "
            + "visible=\(window.isVisible) active=\(NSApp.isActive)")
    }
}

/// The shared look of the manager's pages: a title, a one-line explanation and
/// a large, quiet icon.
struct ManagerPlaceholder: View {
    var systemImage: String
    var title: String
    var message: String
    /// Polly in place of the symbol, for the empty states it belongs to (SPEC 6.6).
    var mascot: PollyPose? = nil

    var body: some View {
        VStack(spacing: Design.Space.m) {
            if let mascot {
                PollyImage(pose: mascot)
                    .frame(width: 120, height: 120)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.tertiary)
            }
            Text(title)
                .font(.system(size: Design.Font.sectionTitle, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.system(size: Design.Font.body))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Design.Space.xxl)
    }
}

/// A short caption used above a group of controls in the manager and settings.
struct ManagerSectionLabel: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.system(size: Design.Font.caption, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}
