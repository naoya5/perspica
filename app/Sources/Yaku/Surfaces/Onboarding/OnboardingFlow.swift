import AppKit
import Observation
import YakuCore

/// Where the reader is in the first-run guide (SPEC 4.7), and what the guide
/// tells Polly about it. The card shows it and `OnboardingController` moves
/// the windows.
@MainActor
@Observable
final class OnboardingFlow {
    enum Step: Int, CaseIterable, Sendable {
        case welcome = 1, model, permission, menuBar
    }

    /// Something happened that Polly should react to.
    enum Reaction { case poke, picked(TranslationModel), turned, fetched, granted }

    private(set) var step: Step
    /// The card has condensed, and then its words appear.
    var isCardShown = false
    var areWordsShown = false
    /// The menu bar has no room for the icon beside the notch.
    var isIconBehindNotch = false
    /// The model that is ticked on the second page, which is the one the app is
    /// going to use. None while it uses a file of the reader's own.
    var picked: String?

    @ObservationIgnored var onStep: (Step) -> Void = { _ in }
    @ObservationIgnored var onReaction: (Reaction) -> Void = { _ in }
    @ObservationIgnored var onFinish: () -> Void = {}
    @ObservationIgnored var onClose: () -> Void = {}

    init(step: Step) {
        self.step = step
        let settings = AppSettings.shared
        if settings.customModelPath.isEmpty {
            picked = ModelCatalog.model(id: settings.selectedModelID)?.id ?? ModelCatalog.defaultModelID
        }
    }

    var pickedModel: TranslationModel? { ModelCatalog.model(id: picked) }

    func go(to next: Step) {
        guard next != step else { return }
        step = next
        AppLog.write("onboarding: page=\(next.rawValue)")
        onStep(next)
    }

    func advance() {
        guard let next = Step(rawValue: step.rawValue + 1) else { return onFinish() }
        go(to: next)
    }

    func back() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        go(to: previous)
    }
}
