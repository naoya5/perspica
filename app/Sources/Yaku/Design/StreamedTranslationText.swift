import SwiftUI

/// Keep the 60 Hz reveal observation in the text leaf, not the glass surface.
struct StreamedTranslationText: View {
    var state: TranslationCoordinator.SurfaceState
    var visible: Bool
    var showSource = false
    var fontSize: CGFloat
    var lineSpacing: CGFloat
    @State private var reveal = TextRevealDriver()

    private static let windowWidth = FadeInTextRenderer.defaultWindowWidth

    var body: some View {
        Text(showSource ? state.sourceText : state.translation)
            .font(.system(size: fontSize))
            .lineSpacing(lineSpacing)
            .textRenderer(FadeInTextRenderer(
                revealed: effectiveRevealed,
                windowWidth: Self.windowWidth
            ))
            .textSelection(.enabled)
            .onAppear {
                reveal.finish(to: settledCount(for: state.translation))
            }
            .onChange(of: state.translation) { _, text in
                if visible && !AppearanceOverrides.reduceMotion {
                    reveal.update(count: targetCount(for: text))
                } else {
                    reveal.finish(to: settledCount(for: text))
                }
            }
            .onChange(of: state.phase) { _, phase in
                // Advance the reveal window past the final character once no
                // more chunks can arrive, so the last glyphs settle crisply.
                guard phase == .done else { return }
                if visible && !AppearanceOverrides.reduceMotion {
                    reveal.update(count: settledCount(for: state.translation))
                } else {
                    reveal.finish(to: settledCount(for: state.translation))
                }
            }
            .onChange(of: visible) { _, _ in
                reveal.finish(to: settledCount(for: state.translation))
            }
            .onDisappear { reveal.stop() }
    }

    private var effectiveRevealed: Double {
        if showSource {
            return Double(settledCount(for: state.sourceText))
        }
        if !visible || AppearanceOverrides.reduceMotion {
            return Double(settledCount(for: state.translation))
        }
        return reveal.revealed
    }

    private func targetCount(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return state.phase == .done ? settledCount(for: text) : text.count
    }

    private func settledCount(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.count + Int(Self.windowWidth.rounded(.up))
    }
}
