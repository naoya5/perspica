import AppKit
import SwiftUI
import YakuCore

/// The first-run guide (SPEC 4.7): four pages in a manager-sized window.
struct OnboardingView: View {
    @Bindable var model: ManagerModel
    @Bindable var coordinator: TranslationCoordinator
    let initialPage: Int

    @State private var page = 0
    private var accessibilityGranted: Bool { PermissionState.shared.accessibilityGranted }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 820, minHeight: 560)
        .background(WindowProbe { window in
            WindowActivation.shared.activate(window)
        })
        .onAppear {
            page = min(max(initialPage - 1, 0), 3)
            model.refreshInstalled()
            AppLog.write("onboarding: appeared page=\(page + 1)")
        }
        .onDisappear {
            DispatchQueue.main.async {
                WindowActivation.shared.windowDidDisappear()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch page {
        case 0: welcomePage
        case 1: modelPage
        case 2: permissionPage
        default: menuBarPage
        }
    }

    private var footer: some View {
        HStack(spacing: Design.Space.m) {
            HStack(spacing: Design.Space.s) {
                ForEach(0..<4, id: \.self) { index in
                    Circle()
                        .fill(index == page ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: 7, height: 7)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("ステップ \(page + 1) / 4")
            Spacer()
            if page > 0 {
                Button("戻る") { withAnimation(.snappy(duration: 0.25)) { page -= 1 } }
                    .fixedSize()
            }
            Button(page == 3 ? "使い始める" : "続ける") {
                if page == 3 {
                    AppSettings.shared.hasSeenOnboarding = true
                    AppLog.write("onboarding: finished")
                    dismiss()
                } else {
                    withAnimation(.snappy(duration: 0.25)) { page += 1 }
                }
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .frame(minWidth: 84)
        }
        .padding(.horizontal, Design.Space.xxl)
        .frame(height: 56)
    }

    // MARK: 1. ようこそ

    private var welcomePage: some View {
        pageLayout(
            systemImage: "character.bubble",
            mascot: .wave,
            title: "Perspica へようこそ",
            message: "選んだ文、入力した文、PDF、画面の文字を、この Mac の中だけで訳します。"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                bullet("訳した文はネットワークに出ません。使うのはモデルの取得のときだけです。")
                bullet("メニューバーに常駐し、⌃⌥J で選んだ文をすぐ訳せます。")
                bullet("Apple の Liquid Glass に合わせた見た目で、ほかのアプリの邪魔をしません。")
            }
        }
    }

    // MARK: 2. モデル

    private var modelPage: some View {
        pageLayout(
            systemImage: "shippingbox",
            title: "翻訳モデルを用意する",
            message: "0.8B をおすすめします（0.57 GB）。あとから 2B / 8B に変えられます。"
        ) {
            VStack(alignment: .leading, spacing: Design.Space.m) {
                if let entry = ModelCatalog.models.first {
                    VStack(alignment: .leading, spacing: Design.Space.s) {
                        HStack(alignment: .center, spacing: Design.Space.m) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.displayName)
                                    .font(.system(size: Design.Font.body, weight: .semibold))
                                Text("\(entry.sizeInGigabytes) · 必要なメモリ \(entry.memoryHint) · \(entry.speedHint)")
                                    .font(.system(size: Design.Font.caption))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Spacer(minLength: Design.Space.s)
                            if model.isInstalled(entry) {
                                DesignBadge(text: "取得済み", systemImage: "checkmark.circle.fill", tone: .success)
                                    .fixedSize()
                            } else if model.downloader.state.modelID == entry.id,
                                      model.downloader.state.isActive {
                                Button("取り消す") { model.cancelDownload() }
                                    .fixedSize()
                            } else {
                                Button("取得する") { model.requestDownload(entry) }
                                    .buttonStyle(.glassProminent)
                                    .fixedSize()
                            }
                        }

                        if model.downloader.state.modelID == entry.id,
                           model.downloader.state.isActive {
                            ProgressView(value: model.downloader.state.progress)
                            HStack(spacing: Design.Space.xs) {
                                Text(model.downloader.state.progressText)
                                if !model.downloader.state.speedText.isEmpty {
                                    Text("· \(model.downloader.state.speedText)")
                                }
                            }
                            .font(.system(size: Design.Font.caption))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        }
                    }
                    .designCard(padding: Design.Space.m)
                }

                HStack(alignment: .center, spacing: Design.Space.s) {
                    Button("既存のファイルを使う…") { chooseExistingFile() }
                        .fixedSize()
                    Text(AppSettings.shared.customModelPath.isEmpty
                         ? "手元の GGUF を選べます（開発用）。"
                         : AppSettings.shared.customModelPath)
                        .font(.system(size: Design.Font.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }

                Text("取得前にPLaMo Community Licenseの全文を表示します。同意はモデルとライセンスの改訂日ごとに保存します。")
                    .font(.system(size: Design.Font.caption))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Built with PLaMo")
                    .font(.system(size: Design.Font.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(item: $model.licenseModel) { entry in
            LicenseSheet(model: model, entry: entry)
        }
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

    // MARK: 3. 許可

    private var permissionPage: some View {
        pageLayout(
            systemImage: "hand.raised",
            title: "アクセシビリティの許可",
            message: "⌃⌥J で選んだ文を読むために必要です。あとからでもかまいません。"
        ) {
            VStack(alignment: .leading, spacing: Design.Space.m) {
                HStack(alignment: .center, spacing: Design.Space.m) {
                    DesignBadge(
                        text: accessibilityGranted ? "許可済み" : "未許可",
                        systemImage: accessibilityGranted ? "checkmark.circle.fill" : "circle",
                        tone: accessibilityGranted ? .success : .neutral
                    )
                    .fixedSize()
                    Text(accessibilityGranted ? "許可されています" : "まだ許可されていません")
                        .font(.system(size: Design.Font.body))
                    Spacer(minLength: Design.Space.s)
                    Button("システム設定を開く") { AccessibilityPermission.openSettings() }
                        .disabled(accessibilityGranted)
                        .fixedSize()
                }
                .designCard(padding: Design.Space.m)
                Text("「システム設定 > プライバシーとセキュリティ > アクセシビリティ」で Perspica を入れます。画面収録の許可は、初めて ⌃⌥O を押したときに聞きます。")
                    .font(.system(size: Design.Font.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 4. メニューバー

    private var menuBarPage: some View {
        pageLayout(
            systemImage: "menubar.rectangle",
            mascot: .point,
            title: "メニューバーから使う",
            message: "画面の右上のアイコンが Perspica です。クリックでパネルが開きます。"
        ) {
            VStack(alignment: .leading, spacing: Design.Space.l) {
                menuBarIllustration
                VStack(alignment: .leading, spacing: Design.Space.s) {
                    shortcutLine("⌃⌥J", "選んだ文を訳す")
                    shortcutLine("⌃⌥K", "パネルを開く / 閉じる")
                    shortcutLine("⌃⌥O", "画面を翻訳")
                }
            }
        }
    }

    private var menuBarIllustration: some View {
        HStack(alignment: .center, spacing: Design.Space.s) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.quaternary)
                .frame(width: 220, height: 26)
                .overlay {
                    HStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "wifi").font(.system(size: 11)).foregroundStyle(.secondary)
                        Image(systemName: "battery.100").font(.system(size: 11)).foregroundStyle(.secondary)
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(0.18))
                                .frame(width: 22, height: 22)
                            Image(systemName: "character.bubble")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.trailing, 4)
                }
            Text("← ここ")
                .font(.system(size: Design.Font.caption))
                .foregroundStyle(.secondary)
        }
    }

    private func shortcutLine(_ keys: String, _ text: String) -> some View {
        HStack(alignment: .center, spacing: Design.Space.m) {
            Text(keys)
                .font(.system(size: Design.Font.label, weight: .medium))
                .monospacedDigit()
                .frame(minWidth: 56, alignment: .center)
                .padding(.horizontal, Design.Space.s)
                .padding(.vertical, 3)
                .background(.quaternary, in: .rect(cornerRadius: 5, style: .continuous))
            Text(text)
                .font(.system(size: Design.Font.body))
        }
    }

    // MARK: shared page chrome

    private func pageLayout<Content: View>(
        systemImage: String,
        mascot: PollyPose? = nil,
        title: String,
        message: String,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        // SPEC 15: centre the content in a fixed-width stage so switching steps
        // keeps a steady horizontal and vertical anchor while tall content still
        // scrolls cleanly.
        GeometryReader { proxy in
            ScrollView {
                HStack(alignment: .center, spacing: 28) {
                    // Polly stands beside the first and the last page (SPEC 6.6).
                    if let mascot {
                        PollyImage(pose: mascot)
                            .frame(width: 190, height: 190)
                    }
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .top, spacing: Design.Space.m) {
                            if mascot == nil {
                                Image(systemName: systemImage)
                                    .font(.system(size: 26, weight: .light))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 34, height: 34, alignment: .center)
                            }
                            VStack(alignment: .leading, spacing: Design.Space.xs) {
                                Text(title)
                                    .font(.system(size: 19, weight: .semibold))
                                Text(message)
                                    .font(.system(size: Design.Font.body))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        content()
                    }
                    .frame(maxWidth: mascot == nil ? 520 : 420, alignment: .leading)
                }
                .frame(maxWidth: 640, alignment: .center)
                .padding(28)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
            }
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "circle.fill")
                .font(.system(size: 4))
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            Text(text)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
