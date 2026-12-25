import AppKit
import SwiftUI
import YakuCore

/// The measures of the card and of the clear window around it, in points.
enum OnboardingLayout {
    static let cardWidth: CGFloat = 380
    static let cornerRadius: CGFloat = 30
    /// Room for the shadow and for Polly's wings.
    static let margin: CGFloat = 60
    /// How far Polly looks over the card's edge.
    static let polly: CGFloat = 228
    /// Room above the edge for her, also when she hops.
    static let above: CGFloat = 350
    /// Room for the tallest page and its shadow.
    static let below: CGFloat = 580
    static let window = CGSize(width: cardWidth + margin * 2, height: above + below)
    /// The tallest page, used to keep the whole card on the screen.
    static let tallestPage: CGFloat = 480
}

/// The card of the first-run guide (SPEC 4.7). Polly is not in here: she is
/// drawn over the card's top edge by `OnboardingController`.
///
/// It is dark in both appearances, like the app icon, so Polly looks the same
/// on every desktop. Ink, white and one yellow, all of them flat: the light
/// belongs to the entrance.
struct OnboardingCard: View {
    @Bindable var flow: OnboardingFlow
    @Bindable var model: ManagerModel

    private var reduceMotion: Bool { AppearanceOverrides.reduceMotion }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: OnboardingLayout.cornerRadius, style: .continuous)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Polly stands here. A click on her is a poke.
            Color.clear
                .frame(width: 236, height: OnboardingLayout.polly)
                .contentShape(.rect)
                .onTapGesture { flow.onReaction(.poke) }
                .gesture(WindowDragGesture())
                .accessibilityHidden(true)
                .frame(height: OnboardingLayout.above, alignment: .bottom)
            card
            Spacer(minLength: 0)
        }
        .frame(width: OnboardingLayout.window.width, height: OnboardingLayout.window.height)
        .environment(\.colorScheme, .dark)
        .onChange(of: license?.id) { flow.onReaction(.turned) }
        .onChange(of: model.downloader.state.phase) { _, phase in downloadChanged(phase) }
        .onChange(of: PermissionState.shared.accessibilityGranted) { _, granted in
            if granted { flow.onReaction(.granted) }
        }
    }

    /// The licence to agree to before a model is fetched (SPEC 4.4). A page and
    /// not a sheet: a sheet shades the whole clear window around the card.
    private var license: TranslationModel? { flow.step == .model ? model.licenseModel : nil }

    /// What the card shows: a step, or the licence in the middle of one.
    private var page: String { license?.id ?? "\(flow.step)" }

    /// The old words are gone before the new ones can be read.
    private var turn: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .identity,
            removal: AnyTransition(.blurReplace).combined(with: .opacity).animation(.easeOut(duration: 0.18)))
    }

    private var card: some View {
        ZStack(alignment: .top) {
            if let license {
                OnboardingLicensePage(flow: flow, model: model, entry: license)
                    .transition(turn)
            } else {
                OnboardingPage(flow: flow, model: model, step: flow.step)
                    .id(flow.step)
                    .transition(turn)
            }
        }
        .frame(width: OnboardingLayout.cardWidth)
        .overlay(alignment: .topTrailing) { closeButton }
        .opacity(flow.isCardShown ? 1 : 0)
        // It condenses out of the air: wide and faint first, then its own size.
        .frame(width: flow.isCardShown || reduceMotion ? OnboardingLayout.cardWidth : OnboardingLayout.cardWidth + 92)
        .background { glass }
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.44, dampingFraction: 0.80), value: page)
        .contentShape(shape)
        .gesture(WindowDragGesture())
    }

    /// Ink on glass, with one thin line around it.
    private var glass: some View {
        ZStack {
            shape
                .fill(.black.opacity(0.42))
                .blur(radius: 26)
                .offset(y: 20)
                .mask { Rectangle().padding(-90).overlay { shape.blendMode(.destinationOut) }.compositingGroup() }
            if AppearanceOverrides.reduceTransparency {
                shape.fill(Color(hex: 0x17171C))
            } else {
                Color.clear
                    .glassEffect(.regular, in: shape)
                // Not a tint: glass loses its tint when its window is not the
                // key one, and the white words would stand on the bare desktop.
                shape.fill(Color(hex: 0x0E0E14, opacity: 0.82))
            }
            shape.strokeBorder(.white.opacity(AppearanceOverrides.increaseContrast ? 0.6 : 0.16), lineWidth: 1)
        }
        .opacity(flow.isCardShown ? 1 : 0)
        .accessibilityHidden(true)
    }

    private var closeButton: some View {
        Button { flow.onClose() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(0.42))
                .frame(width: 24, height: 24)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .keyboardShortcut("w")
        .help("閉じる（⌘W）")
        .accessibilityLabel("閉じる")
        .padding(.top, 9)
        .padding(.trailing, 9)
        .opacity(flow.areWordsShown ? 1 : 0)
    }

    /// The model this guide fetched becomes the one in use: at once when there
    /// is none yet, otherwise when it is ready.
    private func downloadChanged(_ phase: ModelDownloadState.Phase) {
        guard let wanted = flow.wanted, model.downloader.state.modelID == wanted,
              let entry = ModelCatalog.models.first(where: { $0.id == wanted }) else { return }
        switch phase {
        case .downloading:
            if !model.installed.values.contains(true), AppSettings.shared.customModelPath.isEmpty {
                AppSettings.shared.selectedModelID = wanted
            }
        case .finished:
            flow.wanted = nil
            if AppSettings.shared.selectedModelID != wanted { model.useModel(entry) }
            flow.onReaction(.fetched)
        default:
            break
        }
    }
}

// MARK: - pages

/// One page of the card: a title, one sentence, what the page is about, and
/// the one button that goes on.
private struct OnboardingPage: View {
    @Bindable var flow: OnboardingFlow
    @Bindable var model: ManagerModel
    let step: OnboardingFlow.Step

    /// Each page brings its own words in, one after the other.
    @State private var arrived = false
    private var granted: Bool { PermissionState.shared.accessibilityGranted }

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: step == .welcome ? 25 : 21, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
                .arrives(arrived, order: 0)
            Text(message)
                .font(.system(size: 13.5))
                .lineSpacing(5)
                .foregroundStyle(.white.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
                .arrives(arrived, order: 1)
            details
                .padding(.top, step == .welcome ? 0 : 20)
                .arrives(arrived, order: 2)
            Button(action: primary.action) {
                Text(primary.title)
                    .monospacedDigit()
                    .contentTransition(.opacity)
            }
            .buttonStyle(OnboardingButtonStyle())
            .keyboardShortcut(.defaultAction)
            .padding(.top, 24)
            .arrives(arrived, order: 3)
            footer
                .padding(.top, 14)
                .arrives(arrived, order: 4)
        }
        .multilineTextAlignment(.center)
        .padding(.top, 58)
        .padding(.horizontal, 26)
        .padding(.bottom, 18)
        .onAppear { arrived = flow.areWordsShown }
        .onChange(of: flow.areWordsShown) { _, shown in arrived = shown }
    }

    private var title: String {
        switch step {
        case .welcome: "Perspica へようこそ"
        case .model: "翻訳モデルを選ぶ"
        case .permission: granted ? "ありがとうございます" : "見てもいいですか"
        case .menuBar: "ここにいます"
        }
    }

    private var message: String {
        let selection = AppSettings.shared.selectionShortcut.display
        switch step {
        case .welcome:
            return "選んだ文も、PDF も、画面の文字も。\nこの Mac の中だけで訳します。"
        case .model:
            return "小さいほど速く、大きいほどていねいです。\nあとから変えられます。"
        case .permission:
            return granted
                ? "\(selection) で、選んだ文を読めるようになりました。"
                : "\(selection) で選んだ文を読むには、\nアクセシビリティの許可が必要です。"
        case .menuBar:
            return flow.isIconBehindNotch
                ? "アイコンはノッチの裏に隠れています。\n\(AppSettings.shared.panelShortcut.display) で、いつでも呼べます。"
                : "メニューバーのアイコンから、いつでも呼べます。"
        }
    }

    // MARK: what a page is about

    @ViewBuilder
    private var details: some View {
        switch step {
        case .welcome: EmptyView()
        case .model: modelList
        case .permission: permissionNote
        case .menuBar: shortcuts
        }
    }

    private var modelList: some View {
        VStack(spacing: 8) {
            ForEach(ModelCatalog.models) { entry in
                OnboardingModelRow(
                    entry: entry,
                    isPicked: flow.picked == entry.id,
                    isInstalled: model.isInstalled(entry),
                    download: model.downloader.state.modelID == entry.id ? model.downloader.state : nil,
                    onPick: { pick(entry) },
                    onCancel: { model.cancelDownload() })
            }
            HStack(spacing: 0) {
                Text("Built with PLaMo")
                Spacer(minLength: 8)
                Button(hasOwnFile ? "手元のファイルを使用中" : "手元のファイルを使う…") { chooseExistingFile() }
                    .buttonStyle(.plain)
                    .help("手元の GGUF を選べます（開発用）")
            }
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.46))
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
    }

    private var permissionNote: some View {
        VStack(spacing: 8) {
            Label {
                Text(granted ? "許可されています" : "システム設定で Perspica をオンにします")
            } icon: {
                Image(systemName: granted ? "checkmark.circle.fill" : "hand.raised.fill")
                    .foregroundStyle(granted ? Color(hex: 0x6FE08A) : OnboardingInk.yellow)
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.88))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(.white.opacity(0.07), in: .rect(cornerRadius: 14, style: .continuous))
            Text("画面収録の許可は、初めて \(AppSettings.shared.screenShortcut.display) を押したときに聞きます。")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.46))
        }
    }

    private var shortcuts: some View {
        VStack(spacing: 0) {
            shortcut(AppSettings.shared.selectionShortcut.display, "選んだ文を訳す")
            Divider().overlay(.white.opacity(0.08))
            shortcut(AppSettings.shared.panelShortcut.display, "パネルを開く / 閉じる")
            Divider().overlay(.white.opacity(0.08))
            shortcut(AppSettings.shared.screenShortcut.display, "画面を翻訳")
        }
        .padding(.horizontal, 14)
        .background(.white.opacity(0.07), in: .rect(cornerRadius: 14, style: .continuous))
    }

    private func shortcut(_ keys: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.88))
            Spacer(minLength: 8)
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(String(key))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(.white.opacity(0.13), in: .rect(cornerRadius: 7, style: .continuous))
            }
        }
        .frame(height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(text)、\(keys)")
    }

    // MARK: going on

    private var hasOwnFile: Bool { !AppSettings.shared.customModelPath.isEmpty }

    private var primary: (title: String, action: () -> Void) {
        switch step {
        case .welcome:
            return ("はじめる", flow.advance)
        case .model:
            guard let entry = flow.pickedModel, !model.isInstalled(entry), !hasOwnFile,
                  !model.downloader.state.isActive else { return ("続ける", flow.advance) }
            return ("取得する（\(entry.sizeInGigabytes)）", {
                flow.wanted = entry.id
                model.requestDownload(entry)
            })
        case .permission:
            if granted { return ("続ける", flow.advance) }
            return ("システム設定を開く", { AccessibilityPermission.openSettings() })
        case .menuBar:
            return ("使い始める", flow.advance)
        }
    }

    /// The pages that ask for something can be passed over.
    private var canSkip: Bool {
        switch step {
        case .welcome, .menuBar: false
        case .model: primary.title != "続ける"
        case .permission: !granted
        }
    }

    private var footer: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(OnboardingFlow.Step.allCases, id: \.self) { each in
                    Capsule()
                        .fill(.white.opacity(each == step ? 0.85 : 0.22))
                        .frame(width: each == step ? 16 : 5, height: 5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("ステップ \(step.rawValue) / \(OnboardingFlow.Step.allCases.count)")
            HStack {
                if step != .welcome {
                    Button("戻る") { flow.back() }
                }
                Spacer()
                if canSkip {
                    Button("あとで") { flow.advance() }
                }
            }
            .buttonStyle(OnboardingQuietButtonStyle())
        }
        .frame(height: 24)
    }

    private func pick(_ entry: TranslationModel) {
        guard flow.picked != entry.id else { return }
        flow.picked = entry.id
        flow.onReaction(.picked(entry))
    }

    private func chooseExistingFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = false
        panel.message = "GGUF のファイルを選ぶ"
        panel.directoryURL = ModelStore.developmentModelPath
            .map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.useExistingFile(url)
    }
}

/// The PLaMo Community License, between picking a model and fetching it.
private struct OnboardingLicensePage: View {
    @Bindable var flow: OnboardingFlow
    @Bindable var model: ManagerModel
    let entry: TranslationModel

    @State private var arrived = false

    var body: some View {
        VStack(spacing: 0) {
            Text("PLaMo Community License")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
                .arrives(arrived, order: 0)
            Text("\(entry.displayName) を取得する前に、\nライセンスを確認してください。")
                .font(.system(size: 13.5))
                .lineSpacing(5)
                .foregroundStyle(.white.opacity(0.68))
                .padding(.top, 10)
                .arrives(arrived, order: 1)
            ScrollView {
                Text(LicenseSheet.fullText ?? LicenseSheet.missingText)
                    .font(.system(size: 11))
                    .lineSpacing(3)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(height: 172)
            .background(.white.opacity(0.07), in: .rect(cornerRadius: 14, style: .continuous))
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            .padding(.top, 18)
            .arrives(arrived, order: 2)
            Text(LicenseSheet.revision)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.46))
                .padding(.top, 10)
                .arrives(arrived, order: 2)
            Button("同意して取得する") { model.acceptLicense(for: entry) }
                .buttonStyle(OnboardingButtonStyle())
                .disabled(LicenseSheet.fullText == nil)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 18)
                .arrives(arrived, order: 3)
            HStack {
                Button("やめる") { model.licenseModel = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Link("ライセンスの全文を開く", destination: ModelCatalog.licenseURL)
            }
            .buttonStyle(OnboardingQuietButtonStyle())
            .frame(height: 24)
            .padding(.top, 14)
            .arrives(arrived, order: 4)
        }
        .multilineTextAlignment(.center)
        .padding(.top, 58)
        .padding(.horizontal, 26)
        .padding(.bottom, 18)
        .onAppear { arrived = true }
    }
}

// MARK: - parts

private enum OnboardingInk {
    /// The marker yellow of the brand, for the one primary action and for what
    /// is picked.
    static let yellow = Color(hex: 0xFFE14A)
    static let ink = Color(hex: 0x1B1704)
}

/// One model to pick: its size, what it needs, and how far it has come.
private struct OnboardingModelRow: View {
    let entry: TranslationModel
    let isPicked: Bool
    let isInstalled: Bool
    let download: ModelDownloadState?
    let onPick: () -> Void
    let onCancel: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onPick) {
            HStack(spacing: 12) {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        isPicked ? OnboardingInk.ink : .white.opacity(0.32),
                        isPicked ? OnboardingInk.yellow : .clear)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(entry.id.uppercased())
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                        if entry.id == ModelCatalog.defaultModelID {
                            Text("おすすめ")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(OnboardingInk.yellow)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(OnboardingInk.yellow.opacity(0.16), in: .capsule)
                        }
                    }
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(isFailed ? Color(hex: 0xFF8F7A) : .white.opacity(0.52))
                        .monospacedDigit()
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, 14)
            .frame(height: 54)
            .background(alignment: .leading) { fill }
            .contentShape(.rect(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.snappy(duration: 0.25), value: isPicked)
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .accessibilityLabel("\(entry.displayName)、\(note)\(isInstalled ? "、取得済み" : "")")
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    private var isFailed: Bool {
        if case .failed = download?.phase { return true }
        return false
    }

    private var note: String {
        if let download, download.isActive {
            return download.speedText.isEmpty
                ? download.progressText : "\(download.progressText) · \(download.speedText)"
        }
        if case .failed(let message) = download?.phase { return message }
        return "\(entry.sizeInGigabytes) · メモリ \(entry.memoryHint) · \(entry.speedHint)"
    }

    @ViewBuilder
    private var trailing: some View {
        if isInstalled {
            Text("取得済み")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(hex: 0x6FE08A))
        } else if download?.isActive == true {
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.42))
            }
            .buttonStyle(.plain)
            .help("取得を取り消す")
            .accessibilityLabel("取得を取り消す")
        }
    }

    /// The row itself fills up while its model comes in.
    private var fill: some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.white.opacity(isPicked ? 0.12 : isHovered ? 0.09 : 0.05))
            if let download, download.isActive {
                Rectangle()
                    .fill(OnboardingInk.yellow.opacity(0.26))
                    .frame(width: proxy.size.width * download.progress)
                    .animation(.linear(duration: 0.4), value: download.progress)
            }
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(OnboardingInk.yellow.opacity(isPicked ? 0.75 : 0), lineWidth: 1.5)
        }
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
    }
}

/// The one primary action of a page: the brand's yellow, ink text.
private struct OnboardingButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        configuration.label
            .font(.system(size: 14.5, weight: .semibold))
            .foregroundStyle(OnboardingInk.ink)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background {
                shape.fill(OnboardingInk.yellow)
                shape.fill(.white.opacity(isHovered ? 0.28 : 0))
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.18), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

private struct OnboardingQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.9 : 0.56))
            .padding(.horizontal, 6)
            .frame(minHeight: 24)
            .contentShape(.rect)
    }
}

/// Words come into focus from below, one line after the other. With Reduce
/// Motion they only fade in (SPEC 6.5).
private struct Arrives: ViewModifier {
    let shown: Bool
    let order: Int

    func body(content: Content) -> some View {
        let still = AppearanceOverrides.reduceMotion
        content
            .opacity(shown ? 1 : 0)
            .blur(radius: shown || still ? 0 : 7)
            .offset(y: shown || still ? 0 : 12)
            .animation(.smooth(duration: 0.46).delay(Double(order) * 0.075), value: shown)
    }
}

private extension View {
    func arrives(_ shown: Bool, order: Int) -> some View {
        modifier(Arrives(shown: shown, order: order))
    }
}
