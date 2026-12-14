import SwiftUI
import YakuCore

/// The settings window (SPEC 4.4). A `Settings` scene with one tab per row of
/// the specification's table; the PDF and overlay tabs show their items
/// but leave them inert.
///
/// Every tab is built the same way (a section heading, the card, the
/// explanation as the section's footer), and the window is only as tall as the
/// tab it is showing, so a short tab does not leave half a window empty.
struct SettingsRootView: View {
    @Bindable var settings: AppSettings
    @Bindable var model: ManagerModel
    @Bindable var coordinator: TranslationCoordinator
    @Bindable var pdf: PDFQueue
    @Bindable var watchFolder: PDFWatchFolder
    @Bindable var state: SettingsState

    @State private var contentHeight: CGFloat = 0

    /// SPEC 4.4: the width is fixed; only the height changes.
    private static let width: CGFloat = 560

    var body: some View {
        TabView(selection: $state.tab) {
            GeneralSettingsTab(settings: settings, state: state)
                .tabItem { Label(SettingsTab.general.title, systemImage: SettingsTab.general.systemImage) }
                .tag(SettingsTab.general)
            ShortcutSettingsTab(settings: settings, state: state)
                .tabItem { Label(SettingsTab.shortcuts.title, systemImage: SettingsTab.shortcuts.systemImage) }
                .tag(SettingsTab.shortcuts)
            EngineSettingsTab(settings: settings, model: model, state: state)
                .tabItem { Label(SettingsTab.engine.title, systemImage: SettingsTab.engine.systemImage) }
                .tag(SettingsTab.engine)
            PDFSettingsTab(settings: settings, pdf: pdf, watchFolder: watchFolder, state: state)
                .tabItem { Label(SettingsTab.pdf.title, systemImage: SettingsTab.pdf.systemImage) }
                .tag(SettingsTab.pdf)
            OverlaySettingsTab(settings: settings, state: state)
                .tabItem { Label(SettingsTab.overlay.title, systemImage: SettingsTab.overlay.systemImage) }
                .tag(SettingsTab.overlay)
            PrivacySettingsTab(settings: settings, model: model, coordinator: coordinator, state: state)
                .tabItem { Label(SettingsTab.privacy.title, systemImage: SettingsTab.privacy.systemImage) }
                .tag(SettingsTab.privacy)
        }
        .frame(width: Self.width)
        // A `Form` in the grouped style has an intrinsic height, so the tab
        // view does too; `fixedSize` makes the view that height instead of
        // stretching to the window. The height is then handed to the window.
        .fixedSize(horizontal: false, vertical: true)
        .measureContentHeight()
        .onPreferenceChange(ContentHeightKey.self) { height in
            guard height > 0 else { return }
            contentHeight = height
        }
        .background(SettingsWindowSizer(contentHeight: contentHeight, width: Self.width))
        // The settings window is a hand-opened window like the manager, so it
        // needs the same treatment: an accessory app's window does not come to
        // the front on its own.
        .background(WindowProbe { window in
            WindowActivation.shared.activate(window)
        })
        .onAppear {
            AppLog.write("settings: appeared on \(state.tab.rawValue)")
        }
        .onDisappear {
            DispatchQueue.main.async {
                WindowActivation.shared.windowDidDisappear()
            }
        }
    }
}

// MARK: 一般

private struct GeneralSettingsTab: View {
    @Bindable var settings: AppSettings
    @Bindable var state: SettingsState

    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var launchAtLoginFailed = false

    var body: some View {
        Form {
            Section {
                Toggle("ログイン時に起動", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, new in
                        launchAtLoginFailed = !LoginItem.setEnabled(new)
                        if launchAtLoginFailed { launchAtLogin = LoginItem.isEnabled }
                    }
                if launchAtLoginFailed {
                    Text("登録できませんでした。~/Applications に置いた Perspica.app で試してください。")
                        .font(.system(size: Design.Font.caption))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("起動")
            } footer: {
                Text("システム設定の「ログイン項目」に「Perspica」として出ます。いまの状態: \(LoginItem.statusText)")
            }

            Section {
                Picker("既定の目的の言語", selection: $settings.defaultTargetLanguage) {
                    ForEach(LanguageCatalog.frequent) { language in
                        Text(language.japaneseName).tag(language.code)
                    }
                    Divider()
                    ForEach(LanguageCatalog.others) { language in
                        Text(language.japaneseName).tag(language.code)
                    }
                }
                Picker("既定の文体", selection: $settings.defaultForm) {
                    Text("である").tag(TranslationForm.plain)
                    Text("です・ます").tag(TranslationForm.polite)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("翻訳")
            } footer: {
                Text("文体は目的の言語が日本語のときだけ使われます。")
            }

            Section {
                Toggle("入力後に自動で訳す", isOn: $settings.autoTranslate)
                Toggle("ノッチを使う", isOn: $settings.useNotch)
            } header: {
                Text("動作")
            } footer: {
                Text("ノッチは PDF のドロップ先と進み具合に使います。ノッチのある画面でだけ出ます。")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
    }
}

// MARK: ショートカット

private struct ShortcutSettingsTab: View {
    @Bindable var settings: AppSettings
    @Bindable var state: SettingsState
    private let hotKeyStatus = HotKeyStatus.shared

    var body: some View {
        Form {
            Section {
                ForEach(settings.shortcutBindings, id: \.id) { binding in
                    ShortcutRow(
                        title: ShortcutDefaults.displayName(for: binding.id),
                        help: help(for: binding.id),
                        settings: settings,
                        bindingID: binding.id,
                        conflicted: conflicts.contains(binding.id),
                        registrationFailed: hotKeyStatus.failedBindingIDs.contains(binding.id)
                    )
                }
            } header: {
                Text("キー")
            } footer: {
                Text("欄を押してからキーを押すと登録できます。どれもどこでも効きます。")
            }

            if !hotKeyStatus.failedBindingIDs.isEmpty {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: Design.Space.s) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text("他のアプリが同じキーを使っているので、このキーは効きません。別のキーにしてください。")
                            .font(.system(size: Design.Font.label))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("使えないキー")
                }
            }

            if !conflicts.isEmpty {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: Design.Space.s) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text("同じキーが重なっています。どちらかを変えてください。")
                            .font(.system(size: Design.Font.label))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("重なり")
                }
            }

            Section {
                Text("パネルの中では ⌘↩（訳す）、⌘⇧C（コピー）、⌘D（入れ替え）、⌘O（PDF）、⌘P（ピン）、⌘N（管理画面）が使えます。")
                    .font(.system(size: Design.Font.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("パネルの中")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
    }

    private func help(for id: String) -> String {
        "どこでも効きます"
    }

    private var conflicts: Set<String> {
        ShortcutConflict.conflictingIDs(settings.shortcutBindings)
    }
}

// MARK: エンジン

private struct EngineSettingsTab: View {
    @Bindable var settings: AppSettings
    @Bindable var model: ManagerModel
    @Bindable var state: SettingsState

    var body: some View {
        Form {
            Section {
                Picker("使うモデル", selection: $settings.selectedModelID) {
                    ForEach(ModelCatalog.models) { entry in
                        Text(entry.displayName).tag(entry.id)
                    }
                }
                .onChange(of: settings.selectedModelID) { _, _ in
                    settings.customModelPath = ""
                    Task { await model.engine.restart() }
                }
            } header: {
                Text("モデル")
            } footer: {
                Text("変えるとエンジンを起動し直します。ファイルは「モデル」の画面で取得できます。Built with PLaMo（PLaMo 3 Translate、Preferred Networks）。")
            }

            Section {
                Picker("使わないときに止めるまでの時間", selection: $settings.engineIdleMinutes) {
                    Text("5 分").tag(5)
                    Text("10 分").tag(10)
                    Text("30 分").tag(30)
                    Text("止めない").tag(0)
                }
                .onChange(of: settings.engineIdleMinutes) { _, new in
                    model.engine.configure(idleSeconds: new <= 0 ? 0 : Double(new) * 60)
                }
            } header: {
                Text("停止")
            } footer: {
                Text("PDF の処理中は止まりません。")
            }

            Section {
                LabeledContent("状態", value: model.engineStatusText)
                LabeledContent("メモリ") {
                    Text(model.engineMemoryText)
                        .monospacedDigit()
                }
                HStack(spacing: Design.Space.s) {
                    Button("起動し直す") { Task { await model.engine.restart() } }
                    Button("止める") { Task { await model.engine.stop() } }
                        .disabled(!model.engine.isRunning)
                }
            } header: {
                Text("状態")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
    }
}

// MARK: PDF（SPEC 4.4）

private struct PDFSettingsTab: View {
    @Bindable var settings: AppSettings
    @Bindable var pdf: PDFQueue
    @Bindable var watchFolder: PDFWatchFolder
    @Bindable var state: SettingsState

    var body: some View {
        Form {
            Section {
                Picker("出力先", selection: $settings.pdfOutputSameFolder) {
                    Text("元のファイルと同じ場所").tag(true)
                    Text("選んだフォルダ").tag(false)
                }
                if !settings.pdfOutputSameFolder {
                    HStack(alignment: .center, spacing: Design.Space.s) {
                        Text(outputFolderText)
                            .font(.system(size: Design.Font.label))
                            .foregroundStyle(settings.pdfOutputFolder.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Design.Space.s)
                        Button("選ぶ…") { chooseOutputFolder() }
                            .controlSize(.small)
                            .fixedSize()
                    }
                }
                Toggle("完了したら翻訳版を開く", isOn: $settings.pdfOpenWhenDone)
                Toggle(isOn: $settings.pdfMakeDual) {
                    Text("見開き対訳版も作る")
                    Text("左に原文、右に訳文を並べた PDF を追加で保存します。")
                }
            } header: {
                Text("出力")
            }

            Section {
                Toggle("追加した PDF を自動翻訳", isOn: Binding(
                    get: { settings.pdfWatchFolderEnabled },
                    set: { enabled in
                        if enabled && settings.pdfWatchFolderPath.isEmpty && !chooseWatchFolder() { return }
                        settings.pdfWatchFolderEnabled = enabled
                    }
                ))
                watchFolderStatusCard
            } header: {
                Text("監視フォルダ")
            } footer: {
                Text("アプリの起動時や監視の再開時にすでにある PDF は翻訳しません。サブフォルダ、翻訳済みの出力、直近の履歴と同じ内容の PDF は対象外です。")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
    }

    private var watchFolderStatusCard: some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            if settings.pdfWatchFolderPath.isEmpty {
                Text("翻訳専用のフォルダを選んでください。選択画面で新規作成もできます。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: Design.Space.s) {
                    Label(statusTitle, systemImage: statusIcon)
                        .font(.system(size: Design.Font.body, weight: .semibold))
                        .foregroundStyle(statusColor)
                    Spacer(minLength: 0)
                    if watchFolder.status == .watching {
                        Text("検出 \(watchFolder.detectedCount) 件 ・ 重複除外 \(watchFolder.duplicateCount) 件")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .help("今回の監視開始からの件数です。翻訳の完了件数ではありません。")
                    }
                }
                Text(Self.abbreviatingHome(settings.pdfWatchFolderPath))
                    .font(.system(size: Design.Font.label, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(settings.pdfWatchFolderPath)
                    .textSelection(.enabled)
                if watchFolder.rejectedCount > 0 {
                    Text("\(watchFolder.rejectedCount) 件を追加できませんでした。保存状態やパスワードの有無を確認し、「今すぐ確認」で再試行してください。")
                        .font(.system(size: Design.Font.caption))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                statusDetail
                    .font(.system(size: Design.Font.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Design.Space.s) {
                Button(settings.pdfWatchFolderPath.isEmpty ? "フォルダを選ぶ…" : "変更…") {
                    chooseWatchFolder()
                }
                if !settings.pdfWatchFolderPath.isEmpty && !needsRetry {
                    Button {
                        watchFolder.openInFinder(fallbackPath: settings.pdfWatchFolderPath)
                    } label: {
                        Label("Finder で開く", systemImage: "folder")
                    }
                }
                Spacer(minLength: 0)
                if needsRetry {
                    Button("再試行") {
                        watchFolder.configure(enabled: settings.pdfWatchFolderEnabled, folderPath: settings.pdfWatchFolderPath)
                    }
                } else if watchFolder.status == .watching {
                    Button {
                        watchFolder.scanNow()
                    } label: {
                        Label("今すぐ確認", systemImage: "arrow.clockwise")
                    }
                    .help("新しい PDF を確認します。開始前の PDF は翻訳しません。")
                    .disabled(isChecking)
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.system(size: Design.Font.label))
    }

    @ViewBuilder private var statusDetail: some View {
        switch watchFolder.status {
        case .permissionDenied:
            Text("読み取り権限を確認して再試行するか、別のフォルダを選んでください。")
        case .invalidFolder:
            Text("移動した場合は「変更」で選び直してください。外付けドライブは接続後に再試行できます。")
        case .stopped:
            Text("自動翻訳をオンにすると、このフォルダの監視を開始します。")
        case .watching:
            switch watchFolder.scanStatus {
            case .waiting(let count):
                Text("\(count) 件の書き込み完了を待っています。")
            case .incomplete(let count):
                Text("\(count) 件を読み取れませんでした。保存完了後に「今すぐ確認」を押してください。")
                    .foregroundStyle(.orange)
            case .failed:
                Text("フォルダを読み取れません。接続とアクセス権を確認してください。")
                    .foregroundStyle(.orange)
            case .finished(let date):
                HStack(spacing: Design.Space.s) {
                    Text("最終確認 \(date, style: .time)")
                        .fixedSize()
                    if let name = watchFolder.lastDetectedFileName {
                        Text("直近の検出：\(name)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            case .idle, .checking:
                Text("新しい PDF を確認しています…")
            }
        case .starting, .missingFolder:
            EmptyView()
        }
    }

    private var needsRetry: Bool {
        watchFolder.status == .permissionDenied || watchFolder.status == .invalidFolder
    }

    private var isChecking: Bool {
        switch watchFolder.scanStatus {
        case .idle, .checking, .waiting: true
        default: false
        }
    }

    private var statusColor: Color {
        if needsRetry { return .orange }
        return watchFolder.status == .watching ? .accentColor : .secondary
    }

    private var statusIcon: String {
        if needsRetry { return "exclamationmark.triangle" }
        return watchFolder.status == .watching ? "folder.fill" : "folder"
    }

    private var statusTitle: String {
        switch watchFolder.status {
        case .starting: "監視を準備中…"
        case .watching: "監視中"
        case .stopped: "停止中"
        case .missingFolder: "フォルダ未選択"
        case .invalidFolder: "フォルダを開けません"
        case .permissionDenied: "アクセス権がありません"
        }
    }

    private var outputFolderText: String {
        settings.pdfOutputFolder.isEmpty ? "まだ選んでいません" : Self.abbreviatingHome(settings.pdfOutputFolder)
    }

    private static func abbreviatingHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "選ぶ"
        if panel.runModal() == .OK, let url = panel.url {
            settings.pdfOutputFolder = url.path
        }
    }

    @discardableResult
    private func chooseWatchFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "自動翻訳する PDF だけを入れる専用フォルダを選んでください。"
        panel.prompt = "選ぶ"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        settings.pdfWatchFolderPath = url.path
        return true
    }
}

// MARK: 画面翻訳（SPEC 4.4）

private struct OverlaySettingsTab: View {
    @Bindable var settings: AppSettings
    @Bindable var state: SettingsState

    var body: some View {
        Form {
            Section {
                Picker("読み取る言語", selection: $settings.overlayLanguage) {
                    Text("自動").tag("auto")
                    Section("よく使う") {
                        ForEach(LanguageCatalog.frequent) { language in
                            Text(language.japaneseName).tag(language.code)
                        }
                    }
                    Section("その他") {
                        ForEach(LanguageCatalog.others) { language in
                            Text(language.japaneseName).tag(language.code)
                        }
                    }
                }
            } header: {
                Text("読み取り")
            } footer: {
                Text("「自動」にすると、画面の文字から言語を判定します。")
            }

            Section {
                // Keep the label and its slider inside one grouped Form row so
                // macOS does not insert a horizontal divider between them.
                VStack(alignment: .leading, spacing: Design.Space.xs) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("重ねる文字の最小の大きさ")
                        Spacer(minLength: Design.Space.s)
                        Text("元の \(Int((settings.overlayMinScale * 100).rounded()))%")
                            .font(.system(size: Design.Font.label))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    Slider(value: $settings.overlayMinScale, in: 0.5...1.0, step: 0.05) {
                        Text("重ねる文字の最小の大きさ")
                    }
                    .labelsHidden()
                }
            } header: {
                Text("重ねる文字")
            } footer: {
                Text("訳は元の文字の位置に重ねて出ます。小さすぎる文字は訳しません。")
            }

            Section {
                Toggle("既定でライブ追従を有効にする", isOn: $settings.overlayLiveFollowDefault)
            } header: {
                Text("ライブ追従")
            } footer: {
                Text("オンにすると、画面翻訳を開いたときからスクロールに合わせて訳文を自動で追従します。オーバーレイ表示中は L キーでも切り替えられます。")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
    }
}

// MARK: プライバシー

private struct PrivacySettingsTab: View {
    @Bindable var settings: AppSettings
    @Bindable var model: ManagerModel
    @Bindable var coordinator: TranslationCoordinator
    @Bindable var state: SettingsState

    @State private var cleared = false
    @State private var clearFailed = false

    var body: some View {
        Form {
            Section {
                Toggle("履歴を残す", isOn: $settings.keepHistory)
                Picker("残す期間", selection: $settings.historyRetentionDays) {
                    Text("30 日").tag(30)
                    Text("90 日").tag(90)
                    Text("ずっと").tag(0)
                }
                .disabled(!settings.keepHistory)
            } header: {
                Text("履歴")
            } footer: {
                Text("期間を過ぎた履歴は起動時に消します。")
            }

            Section {
                HStack(alignment: .center, spacing: Design.Space.s) {
                    Button("履歴とキャッシュを消す", role: .destructive) {
                        let historyOK = model.store.deleteAllHistory()
                        let cacheOK = model.store.deleteAllCache()
                        let urlCacheOK = URLCacheLeftovers.remove()
                        let pdfCacheOK = LegacyPDFWorker.remove()
                        let logsOK = AppLog.clearAll()
                        model.reloadHistory()
                        model.selectedHistory = nil
                        cleared = historyOK && cacheOK && urlCacheOK && pdfCacheOK && logsOK
                        clearFailed = !cleared
                        AppLog.write(cleared ? "privacy: history, caches and logs cleared" : "privacy: some data could not be cleared")
                    }
                    .fixedSize()
                    if cleared {
                        Text("消しました")
                            .font(.system(size: Design.Font.caption))
                            .foregroundStyle(.secondary)
                    }
                    if clearFailed {
                        Text("一部を消せませんでした。もう一度お試しください")
                            .font(.system(size: Design.Font.caption))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("消去")
            } footer: {
                Text("履歴、訳のキャッシュ、PDF の訳のキャッシュ、ログを消します。訳した文はこの Mac の外に出ません。ネットワークを使うのは、モデルの取得と、PDF 用の部品の取得（初めて PDF を訳すとき）だけです。")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 4)
    }
}
