import AppKit
import CoreGraphics
import Foundation
import os
import YakuCore

/// Owns the whole F4 flow (SPEC 4.6): the region picker, the capture, the text
/// reading, the translation and the overlay window that draws the result.
///
/// A still overlay disappears 200ms after the screen changes underneath it
/// (SPEC 4.6 の 5). Live follow instead refreshes the selected region.
@MainActor
final class OverlayController {
    let model = OverlayModel()

    private let coordinator: TranslationCoordinator
    private let translator: OverlayTranslator
    private let picker = OverlayPickerController()

    private var window: OverlayWindow?
    private var monitors: [Any] = []
    private var dismissTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var captureGeneration = 0
    private var captureRight: CGFloat = 0
    private var displayScale: CGFloat = 1
    private var translationAllowed = true
    private var readingComplete = false
    private var retryBlocks: [OCRBlock] = []
    /// Monotonic block ID generator so matched blocks keep a stable identity
    /// across live-follow frames.
    private var nextBlockID = 0
    /// Target region in global CoreGraphics points for live-follow recaptures.
    private var activeCaptureRect: CGRect?
    private var captureOriginPID: Int32?
    /// Zero-overhead Instruments signpost emitter for live frame diff, OCR,
    /// and differential translation intervals (never records user text).
    private static let signposter = OSSignposter(subsystem: "com.perspica.yaku", category: "LiveOverlay")
    /// Luminance fingerprint of the last processed frame for skipping static OCR.
    private var lastFrameFingerprint: LiveOverlayDiff.FrameFingerprint?
    private var livePollTask: Task<Void, Never>?
    private var liveDebounceTask: Task<Void, Never>?
    private var activeLiveRefreshTask: Task<Void, Never>?
    /// Coalesced follow-up refresh requested while a previous refresh was in flight,
    /// ensuring rapid continuous scrolling never drops the final resting frame.
    private var pendingLiveRefreshTrigger: String?
    private var pendingLiveRefreshForce = false
    private var activeLiveRefreshForce = false
    private var liveBackoff = LiveOverlayDiff.AdaptiveBackoff()
    private var scrollGate = LiveOverlayScrollGate()
    /// The toast's 1.2-second wait. A new toast replaces it, so a second copy
    /// keeps 「コピーしました」 up for its own 1.2 seconds.
    private var toastTask: Task<Void, Never>?
    /// When the current run began, so the time from the capture to the first and
    /// the last block being drawn can be logged (SPEC 14 の F4 の目標).
    private var runStarted: CFAbsoluteTime = 0
    private var firstBlockLogged = false
    /// True between the picker opening and the overlay going away, so a second
    /// hotkey press is ignored rather than stacking pickers.
    private(set) var isActive = false

    init(engine: EngineManager, store: TranslationStore, coordinator: TranslationCoordinator) {
        self.coordinator = coordinator
        self.translator = OverlayTranslator(engine: engine, store: store)

        picker.onSelect = { [weak self] rect, liveFollow in
            self?.startCapture(rect: rect, liveFollow: liveFollow)
        }
        picker.onCancel = { [weak self] in
            self?.finish(reason: "picker cancelled")
        }
        translator.onTranslation = { [weak self] blockID, translation in
            await self?.apply(translation, toBlockID: blockID)
        }
        translator.onFinished = { [weak self] completed in
            guard completed else { return }
            self?.finishTranslations()
        }
    }

    private func finishTranslations() {
        guard readingComplete, isActive, translationAllowed, !translator.isRunning,
              model.phase == .showing else { return }
        // Keep the first-pass blocks until tiled recovery finishes, even when
        // all first-pass translations were skipped or failed.
        if model.translatedCount == 0 {
            // In live-follow mode keep the overlay open so scrolling to new
            // text can recover immediately.
            if model.isLiveFollowEnabled && translator.failure == nil {
                updateHitRects()
                return
            }
            model.translationFailure = translator.failure
            model.hitRects = []
            if let failure = translator.failure {
                model.phase = .failed(failure.message)
            } else {
                model.blocks = []
                model.phase = translator.skippedCount > 0 ? .empty : .failed("翻訳できませんでした")
            }
            // The notice can be outside the live capsule/band. Restore mouse
            // delivery now so its first click doesn't go to the app underneath.
            updateMousePassThrough()
            AppLog.write("overlay: no translated blocks after both reading passes")
            return
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - runStarted
        AppLog.write(String(format: "overlay: all %d block(s) drawn %.3fs after capture",
                            model.translatedCount, elapsed))
    }

    // MARK: starting

    /// ⌃⌥O and the panel's 「画面を翻訳」 (SPEC 4.6 の 1).
    func begin() {
        guard !isActive else {
            AppLog.write("overlay: already active")
            return
        }
        // The permission is asked for right before the first capture and only
        // once (SPEC 10).
        guard ScreenRecordingPermission.isGranted || ScreenRecordingPermission.requestOnce() else {
            AppLog.write("overlay: screen recording permission missing")
            showPermissionNotice()
            return
        }
        isActive = true
        model.reset()
        retryBlocks = []
        model.phase = .picking
        picker.show()
    }

    /// `--demo-surface overlay-picker`: the picker on its own (SPEC 15).
    func showPickerDemo() {
        isActive = true
        model.reset()
        retryBlocks = []
        model.phase = .picking
        picker.show()
    }

    /// SPEC 7.3: a dialogue request takes the engine ahead of the screen
    /// overlay, so its translations stop. The overlay itself stays up with
    /// whatever has already been drawn.
    func yieldToDialogue() {
        guard isActive else { return }
        translationAllowed = false
        translator.cancel(notify: false)
        AppLog.write("overlay: gave way to a dialogue request")
    }

    // MARK: capture

    private func startCapture(rect: CGRect, liveFollow: Bool = false) {
        guard isActive else { return }
        stopLiveFollowTasks()
        captureTask?.cancel()
        translator.cancel(notify: false)
        model.reset()
        nextBlockID = 0
        readingComplete = false
        activeCaptureRect = rect
        captureOriginPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        lastFrameFingerprint = nil
        model.canUseLiveFollow = true
        model.isLiveFollowEnabled = liveFollow
        model.isLivePaused = false
        captureGeneration += 1
        let generation = captureGeneration
        translationAllowed = true
        model.phase = .reading
        showWindow(on: ScreenGeometry.screen(containingCGRect: rect))
        let started = CFAbsoluteTimeGetCurrent()
        runStarted = started
        firstBlockLogged = false

        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                let capture = try await ScreenCapturer.capture(rect: rect) {
                    !liveFollow || self.permitsLiveCapture
                }
                guard !Task.isCancelled, generation == self.captureGeneration else { return }
                self.activeCaptureRect = capture.rect
                try await self.read(capture: capture, started: started)
                guard !Task.isCancelled, generation == self.captureGeneration, self.isActive else { return }
                if self.model.isLiveFollowEnabled {
                    self.startLivePollingLoop()
                    self.drainLiveRefresh()
                }
            } catch {
                guard !Task.isCancelled, generation == self.captureGeneration else { return }
                if case ScreenCapturer.CaptureError.foregroundChanged = error {
                    self.endLiveFollowForForegroundChange()
                    return
                }
                AppLog.write("overlay: capture failed \(error)")
                self.fail(ScreenRecordingPermission.isGranted
                    ? "画面を読み取れませんでした: \(error.localizedDescription)"
                    : "画面の文字を読むには、画面収録の許可が必要です")
            }
        }
    }

    /// `--demo-image <png>`: read a file instead of the screen (SPEC 15).
    func showImage(path: String, scale: CGFloat) {
        captureGeneration += 1
        let generation = captureGeneration
        captureTask?.cancel()
        translator.cancel(notify: false)
        translationAllowed = true
        isActive = true
        stopLiveFollowTasks()
        activeCaptureRect = nil
        captureOriginPID = nil
        lastFrameFingerprint = nil
        nextBlockID = 0
        model.reset()
        model.canUseLiveFollow = false
        guard let image = ScreenCapturer.loadImage(at: path) else {
            AppLog.write("overlay: demo image not readable \(path)")
            fail("画像を読み込めませんでした")
            return
        }
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let factor = scale > 0 ? scale : 1
        let capture = ScreenCapturer.Capture(
            image: image,
            rect: CGRect(
                x: screen.frame.minX,
                y: ScreenGeometry.primaryHeight - screen.frame.maxY,
                width: CGFloat(image.width) / factor,
                height: CGFloat(image.height) / factor
            ),
            scale: factor,
            screen: screen
        )
        model.phase = .reading
        showWindow(on: screen)
        // Demo only: draw the picture in the window, so a screenshot shows the
        // translations over the text they cover. The window is shrunk to the
        // picture, anchored at the screen's top left, which is where the demo
        // places it — the block coordinates are unaffected because they are
        // measured from that same corner.
        model.backdrop = image
        model.backdropScale = factor
        let pictureSize = CGSize(width: CGFloat(image.width) / factor, height: CGFloat(image.height) / factor)
        model.windowWidth = pictureSize.width
        model.windowHeight = pictureSize.height
        window?.setFrame(
            CGRect(
                x: screen.frame.minX,
                y: screen.frame.maxY - pictureSize.height,
                width: pictureSize.width,
                height: pictureSize.height
            ),
            display: true
        )
        let started = CFAbsoluteTimeGetCurrent()
        runStarted = started
        firstBlockLogged = false
        captureTask = Task { [weak self] in
            do {
                try await self?.read(capture: capture, started: started)
            } catch {
                guard !Task.isCancelled, generation == self?.captureGeneration else { return }
                AppLog.write("overlay: demo read failed \(error)")
                self?.fail("画面を読み取れませんでした")
            }
        }
    }

    // MARK: reading

    private func read(capture: ScreenCapturer.Capture, started: CFAbsoluteTime) async throws {
        readingComplete = false
        let generation = captureGeneration
        defer {
            if !Task.isCancelled, generation == captureGeneration, isActive {
                readingComplete = true
                finishTranslations()
            }
        }
        let language = AppSettings.shared.overlayLanguage
        // Run Vision whole-frame OCR and RGBA8 PixelImage decoding concurrently
        // so the first blocks start translating sooner.
        let visionStarted = CFAbsoluteTimeGetCurrent()
        let protectEdges = model.isLiveFollowEnabled
        let image = capture.image
        async let wholePassTask: [OCRLine] = ScreenOCR.wholeLines(
            in: image, language: language, protectEdges: protectEdges
        )
        async let pixelsTask: PixelImage? = Self.background {
            PixelImage(cgImage: image)
        }
        let wholePass = try await wholePassTask
        let neededEarlyRecovery = wholePass.isEmpty
        let wholeLines = neededEarlyRecovery
            ? try await ScreenOCR.recoveredLines(in: image, language: language, protectEdges: protectEdges)
            : wholePass
        try Task.checkCancellation()
        let visionSeconds = CFAbsoluteTimeGetCurrent() - visionStarted

        guard let pixels = try await pixelsTask else {
            throw ScreenCapturer.CaptureError.failed("画像を読み取れませんでした")
        }
        // Only compute the live-diff fingerprint when Live Follow is enabled or
        // available, and run it concurrently with line ink measurement.
        let needsFingerprint = model.isLiveFollowEnabled || model.canUseLiveFollow
        let pointsPerPixel = 1 / max(1, capture.scale)
        let inkStarted = CFAbsoluteTimeGetCurrent()
        async let fingerprintTask: LiveOverlayDiff.FrameFingerprint? = needsFingerprint
            ? Self.background { LiveOverlayDiff.fingerprint(of: pixels) }
            : nil
        async let readingsTask: [CGRect: TextInk.Reading] = Self.background {
            Self.measure(wholeLines, pixels: pixels, pointsPerPixel: pointsPerPixel)
        }
        var readings = try await readingsTask
        lastFrameFingerprint = try await fingerprintTask
        try Task.checkCancellation()
        let inkSeconds = CFAbsoluteTimeGetCurrent() - inkStarted
        let initialReadings = readings
        let sizeOf: (OCRLine) -> CGFloat? = { initialReadings[$0.rect]?.size }

        let groupStarted = CFAbsoluteTimeGetCurrent()
        let blocks = OCRBlockBuilder.blocks(from: wholeLines, sizeOf: sizeOf)
        let groupSeconds = CFAbsoluteTimeGetCurrent() - groupStarted
        let readSeconds = CFAbsoluteTimeGetCurrent() - started
        AppLog.write(String(format: "overlay: read %d line(s) → %d block(s) in %.3fs "
                            + "(vision %.3f, ink %.3f, group %.3f) language=%@ %@",
                            wholeLines.count, blocks.count, readSeconds, visionSeconds, inkSeconds,
                            groupSeconds, language, TextInk.summary(readings.values.map(\.source))))

        guard !blocks.isEmpty else {
            if model.isLiveFollowEnabled {
                model.blocks = []
                model.phase = .showing
                updateHitRects()
            } else {
                model.phase = .empty
            }
            return
        }

        // The window's own size is the space the block coordinates are in; the
        // demo picture path makes it smaller than the screen.
        let windowSize = window?.frame.size ?? capture.screen.frame.size
        model.windowHeight = windowSize.height
        model.windowWidth = windowSize.width
        displayScale = max(1, capture.screen.backingScaleFactor)
        // `windowRect` measures from the screen's bottom left. The real window
        // covers the screen, but the demo window is shrunk to the picture at
        // the screen's top, so the frames are moved into the window's own space.
        let windowOffset = window.map {
            CGPoint(x: $0.frame.minX - capture.screen.frame.minX, y: $0.frame.minY - capture.screen.frame.minY)
        } ?? .zero
        let imageSize = CGSize(width: image.width, height: image.height)
        captureRight = ScreenGeometry.windowRect(
            forPixelRect: CGRect(origin: .zero, size: imageSize),
            imageSize: imageSize,
            capture: capture.rect,
            screen: capture.screen
        ).maxX - windowOffset.x
        // The page's usual line height, so a heading can be told from body text
        // when the weight is measured (`OverlayEmphasis`). It comes from the
        // picture's ink like the size itself, so the two are compared in the
        // same units and with the same precision (`TextInk`).
        let measured = blocks.map { Self.measuredLineHeight(of: $0, readings: readings, fallback: $0.lineHeight) }
        let sortedHeights = measured.map(\.pixels).sorted()
        let medianLineHeight = sortedHeights.isEmpty ? 0 : sortedHeights[sortedHeights.count / 2]
        let ringWidth = max(OverlayBackground.ringWidth, OverlayBackground.ringWidth * capture.scale)
        let buildStarted = CFAbsoluteTimeGetCurrent()
        let appearances = try await Self.background {
            blocks.enumerated().map { index, block in
                Self.appearance(block, pixels: pixels, lineHeight: measured[index].pixels,
                                medianLineHeight: medianLineHeight, ringWidth: ringWidth)
            }
        }
        try Task.checkCancellation()
        let assignedIDs = blocks.map { _ in allocateBlockID() }
        model.blocks = blocks.enumerated().map { index, block in
            overlayBlock(
                block,
                id: assignedIDs[index],
                capture: capture,
                appearance: appearances[index],
                windowOffset: windowOffset,
                medianLineHeight: medianLineHeight,
                lineHeightPixels: measured[index].pixels,
                lineHeightSource: measured[index].source,
                origin: "whole"
            )
        }
        let buildSeconds = CFAbsoluteTimeGetCurrent() - buildStarted
        AppLog.write(String(format: "overlay: built %d block(s) in %.3fs (colours and weight)",
                            blocks.count, buildSeconds))
        model.phase = .showing
        updateWidenLimits()
        updateHitRects()

        // The first block's translation is what the reader waits for; the
        // measurement of "reading to everything drawn" starts here.
        retryBlocks = blocks
        let priorityOrder = OverlayReadingOrder.prioritizedIndexes(for: blocks)
        if translationAllowed, !scrollGate.isHolding {
            translator.start(blocks: blocks, blockIDs: assignedIDs, priorityOrder: priorityOrder)
        }
        guard !neededEarlyRecovery else { return }

        // The tiled pass, which is what finds small text such as a sidebar's.
        // It runs after the first blocks are up. A block that overlaps one that
        // is already on the screen is not added: the block it would replace is
        // already being translated, and adding it would draw the same text
        // twice.
        let tiledStarted = CFAbsoluteTimeGetCurrent()
        let recovered = try await ScreenOCR.recoveredLines(in: capture.image, language: language, protectEdges: protectEdges)
        try Task.checkCancellation()
        guard !recovered.isEmpty else { return }
        let extraReadings = try await Self.background {
            Self.measure(recovered, pixels: pixels, pointsPerPixel: pointsPerPixel)
        }
        try Task.checkCancellation()
        readings.merge(extraReadings) { existing, _ in existing }
        let allReadings = readings
        let merged = OCRBlockBuilder.blocks(
            from: OCRTiling.mergeRecovered(base: wholeLines, extra: recovered),
            sizeOf: { allReadings[$0.rect]?.size }
        )
        let additions = merged.filter { candidate in
            let frame = windowFrame(for: candidate, capture: capture, windowOffset: windowOffset)
            return !model.blocks.contains { $0.frame.intersects(frame) }
        }
        guard !additions.isEmpty else { return }
        let addedReadings = additions.map { Self.measuredLineHeight(of: $0, readings: readings, fallback: $0.lineHeight) }
        let addedAppearances = try await Self.background {
            additions.enumerated().map { index, block in
                Self.appearance(block, pixels: pixels, lineHeight: addedReadings[index].pixels,
                                medianLineHeight: medianLineHeight, ringWidth: ringWidth)
            }
        }
        try Task.checkCancellation()
        let previousWidenLimits = Dictionary(uniqueKeysWithValues: model.blocks.map { ($0.id, $0.widenTo) })
        let firstNewIndex = model.blocks.count
        let addedIDs = additions.map { _ in allocateBlockID() }
        for (offset, block) in additions.enumerated() {
            let reading = addedReadings[offset]
            model.blocks.append(overlayBlock(
                block,
                id: addedIDs[offset],
                capture: capture,
                appearance: addedAppearances[offset],
                windowOffset: windowOffset,
                medianLineHeight: medianLineHeight,
                lineHeightPixels: reading.pixels,
                lineHeightSource: reading.source,
                origin: "tiled"
            ))
        }
        updateWidenLimits()
        updateHitRects()
        // Only re-layout already-translated blocks whose widening room actually
        // changed due to a newly recovered neighbor.
        for block in model.blocks where block.hasTranslation && previousWidenLimits[block.id] != block.widenTo {
            try Task.checkCancellation()
            await apply(block.translation ?? "", toBlockID: block.id)
        }
        if translationAllowed {
            retryBlocks.append(contentsOf: additions)
            guard !scrollGate.isHolding else { return }
            translator.extend(
                blocks: additions,
                indexes: Array(firstNewIndex..<model.blocks.count),
                blockIDs: addedIDs
            )
        }
        AppLog.write(String(format: "overlay: the tiled pass added %d block(s) in %.3fs",
                            additions.count, CFAbsoluteTimeGetCurrent() - tiledStarted))
    }

    /// Where a recognised block lands in the overlay window's own coordinates.
    private func windowFrame(
        for block: OCRBlock,
        capture: ScreenCapturer.Capture,
        windowOffset: CGPoint
    ) -> CGRect {
        let imageSize = CGSize(width: capture.image.width, height: capture.image.height)
        let raw = ScreenGeometry.windowRect(
            forPixelRect: block.rect,
            imageSize: imageSize,
            capture: capture.rect,
            screen: capture.screen
        ).offsetBy(dx: -windowOffset.x, dy: -windowOffset.y)
        return OverlayGeometry.snapToPixelGrid(raw, scale: capture.screen.backingScaleFactor)
    }

    /// One recognised block placed on the overlay, with its colours, its fitted
    /// font size and its weight.
    private struct Appearance: Sendable {
        let background: YakuCore.RGBColor
        let textColor: YakuCore.RGBColor
        let isBold: Bool
    }

    nonisolated private static func appearance(
        _ block: OCRBlock,
        pixels: PixelImage,
        lineHeight: CGFloat,
        medianLineHeight: CGFloat,
        ringWidth: CGFloat = OverlayBackground.ringWidth
    ) -> Appearance {
        let background = OverlayBackground.color(in: pixels, around: block.rect, ringWidth: ringWidth)
        return Appearance(
            background: background,
            textColor: OverlayBackground.textColor(in: pixels, block: block.rect, background: background),
            isBold: OverlayEmphasis.isBold(in: pixels, block: block.rect, text: block.text,
                                         lineHeight: lineHeight, medianLineHeight: medianLineHeight)
        )
    }

    private func overlayBlock(
        _ block: OCRBlock,
        id: Int,
        capture: ScreenCapturer.Capture,
        appearance: Appearance,
        windowOffset: CGPoint,
        medianLineHeight: CGFloat,
        lineHeightPixels: CGFloat,
        lineHeightSource: TextInk.Reading.Source,
        origin: String
    ) -> OverlayBlock {
        let frame = windowFrame(for: block, capture: capture, windowOffset: windowOffset)
        let pointsPerPixel = block.rect.height > 0 ? frame.height / block.rect.height : 1
        let boxLineHeight = block.lineHeight * pointsPerPixel
        let lineHeight = lineHeightPixels * pointsPerPixel
        let isBold = appearance.isBold
        // The drawn size comes from the line height, so the reading that
        // produced it is recorded here: the whole-picture pass and a tile report
        // different boxes for the same line, which is what made equally sized
        // labels come out at different sizes. `from` says whether
        // the height was measured from the ink or came from Vision's box, which
        // is not comparable with a measured one.
        AppLog.write(String(format: "overlay: block %d %@ frame=%.0fx%.0f lineHeight=%.1f (box %.1f, from %@) lines=%d bold=%@ chars=%d",
                            id, origin, frame.width, frame.height, lineHeight, boxLineHeight,
                            lineHeightSource.rawValue,
                            block.lines.count, isBold ? "yes" : "no", block.text.count))
        AppLog.content("overlay: block \(id) text=\(block.text.prefix(40))")
        return OverlayBlock(
            id: id,
            source: block.text,
            frame: frame,
            pixelRect: block.rect,
            lineHeight: lineHeight,
            availableHeight: max(frame.height, lineHeight),
            lineCount: block.lines.count,
            background: appearance.background,
            textColor: appearance.textColor,
            isBold: isBold,
            translation: nil,
            layout: nil
        )
    }

    private func allocateBlockID() -> Int {
        defer { nextBlockID += 1 }
        return nextBlockID
    }

    /// How far right each one-line block may grow before it would reach the
    /// next block on the same line (SPEC 4.6 の 3). Called after every batch of
    /// blocks, because a block the tiled pass adds can sit beside one that is
    /// already up.
    private func updateWidenLimits() {
        // wideningWidth only considers neighbors extending beyond frame.maxX,
        // so every block can share the same snapshot (including itself).
        let frames = model.blocks.map(\.frame)
        for index in model.blocks.indices {
            let frame = frames[index]
            guard model.blocks[index].lineCount == 1, frame.width > 0 else {
                model.blocks[index].widenTo = nil
                continue
            }
            // The nearest block sharing this block's rows and starting to its
            // right, or the edge of what was captured when there is none.
            model.blocks[index].widenTo = OverlayGeometry.wideningWidth(
                frame: frame, neighbors: frames,
                captureRight: captureRight, gap: OverlayModel.widenGap
            )
        }
    }

    /// One size reading per recognised line, keyed by the line's box.
    ///
    /// The size the overlay draws at and the size the split rule compares must
    /// come from the same reading, or a line the ink cannot be measured from
    /// would be split on Vision's box height in one place and drawn from it in
    /// another. The picture is scanned once per line here.
    nonisolated private static func measure(
        _ lines: [OCRLine],
        pixels: PixelImage,
        pointsPerPixel: CGFloat
    ) -> [CGRect: TextInk.Reading] {
        var readings: [CGRect: TextInk.Reading] = [:]
        readings.reserveCapacity(lines.count)
        for line in lines where readings[line.rect] == nil {
            guard !Task.isCancelled else { break }
            readings[line.rect] = TextInk.reading(
                in: pixels, line: line.rect, text: line.text, pointsPerPixel: pointsPerPixel
            )
        }
        return readings
    }

    /// A block's line height in image pixels, with the reading it came from.
    private struct LineHeight: Sendable {
        let pixels: CGFloat
        let source: TextInk.Reading.Source
    }

    /// One block's line height in **image pixels**, with the reading it came
    /// from. `fallback` is Vision's own box height, used only when the ink
    /// cannot be read at all.
    ///
    /// The width of the ink against the recognised text's width is preferred: it
    /// reads every script the same, where the ink band follows the x-height and
    /// so reads Japanese text far larger than English text of the same size
    /// (`TextInk.fontSize(in:line:text:)`). The band is the fallback and
    /// Vision's box the last resort — a box value is not comparable with a
    /// measured one, which is why the source travels with it and is logged.
    nonisolated private static func measuredLineHeight(
        of block: OCRBlock,
        readings: [CGRect: TextInk.Reading],
        fallback: CGFloat
    ) -> LineHeight {
        let found = block.lines.compactMap { readings[$0.rect] }
        // The upper median: taking the lower one would drag a block that holds
        // both a title and its description down to the smaller of the two.
        let ordered = found.sorted { first, second in
            (first.size ?? -1) < (second.size ?? -1)
        }
        let chosen = ordered.dropFirst(ordered.count / 2).first ?? ordered.last
        guard let size = chosen?.size else {
            return LineHeight(pixels: fallback, source: .box)
        }
        return LineHeight(pixels: OverlayTextFit.lineHeightToFontSize * size, source: chosen?.source ?? .box)
    }

    /// Sizes and stores one block's translation, which makes the view draw it.
    private func apply(_ translation: String, toBlockID blockID: Int) async {
        guard let initialIndex = model.blocks.firstIndex(where: { $0.id == blockID }) else { return }
        let generation = captureGeneration
        let block = model.blocks[initialIndex]
        guard !Task.isCancelled, block.hasTranslation || !scrollGate.isHolding else { return }
        let frame = block.frame
        let minimumScale = CGFloat(AppSettings.shared.overlayMinScale)
        // The room the translation is fitted into is the block's box, but never
        // less than one line at the original size: Vision's box is the ink, and
        // a single line's ink is shorter than the line the translation needs,
        // which would shrink every one-line block to the floor (`TextInk`).
        let available = CGSize(
            width: frame.width,
            height: max(block.availableHeight, 1)
        )
        guard let layout = try? await Self.background({
            OverlayTextFit.layout(
                text: translation,
                blockSize: available,
                originalFontSize: OverlayTextFit.originalFontSize(forLineHeight: block.lineHeight),
                minimumScale: minimumScale,
                widenTo: block.widenTo,
                measure: { text, width, size in
                    TextMetrics.height(text, width: width, size: size, lineSpacing: 0,
                                       weight: block.isBold ? .bold : .regular)
                }
            )
        }), !Task.isCancelled, generation == captureGeneration, isActive,
              let currentIndex = model.blocks.firstIndex(where: { $0.id == blockID }) else { return }
        // A live frame can change the layout inputs while CoreText is running.
        let current = model.blocks[currentIndex]
        guard current.hasTranslation || !scrollGate.isHolding else { return }
        if current.widenTo != block.widenTo || current.frame.width != frame.width
            || current.availableHeight != block.availableHeight || current.lineHeight != block.lineHeight
            || current.isBold != block.isBold {
            await apply(translation, toBlockID: blockID)
            return
        }
        model.blocks[currentIndex].translation = translation
        model.blocks[currentIndex].layout = layout
        updateHitRects()
        AppLog.write("overlay: block \(blockID) translated (\(translation.count) chars)")
        AppLog.content("overlay: block \(blockID) translation=\(translation)")
        // The fitted size, so a block that came out too small can be traced to
        // its input (the frame and the line height) rather than guessed at.
        AppLog.write(String(format: "overlay: block %d layout size=%.1fpt scale=%.2f width=%.0f (box %.0f) height=%.0f overflow=%.1f",
                            blockID, layout.fontSize, layout.scale, layout.width, frame.width,
                            layout.textHeight, layout.overflow))
        if !firstBlockLogged {
            firstBlockLogged = true
            let elapsed = CFAbsoluteTimeGetCurrent() - runStarted
            AppLog.write(String(format: "overlay: first block drawn %.3fs after capture (block %d)",
                                elapsed, blockID))
        }
    }

    // MARK: window

    private func showWindow(on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        model.screenSafeTopInset = screen.safeAreaInsets.top
        if let window {
            window.setFrame(screen.frame, display: true)
            model.windowHeight = screen.frame.height
            model.windowWidth = screen.frame.width
            updateHitRects()
            return
        }
        model.windowHeight = screen.frame.height
        model.windowWidth = screen.frame.width
        updateHitRects()

        let actions = OverlayActions(
            copyBlock: { [weak self] index in self?.copyBlock(index) },
            copyAll: { [weak self] in self?.copyAll() },
            close: { [weak self] in self?.finish(reason: "band close") },
            toggleSource: { [weak self] in
                guard let self else { return }
                self.model.showSource.toggle()
            },
            toggleLiveFollow: { [weak self] in self?.toggleLiveFollow() },
            toggleLivePause: { [weak self] in self?.toggleLivePause() },
            forceLiveRefresh: { [weak self] in self?.forceLiveRefresh() },
            openSettings: { ScreenRecordingPermission.openSettings() },
            openModels: { [weak self] in
                self?.finish(reason: "open models")
                WindowBridge.shared.openManager(page: .models)
            },
            openLogs: { [weak self] in
                self?.finish(reason: "open logs")
                NSWorkspace.shared.open(AppPaths.logsDirectory)
            },
            retry: { [weak self] in self?.retryTranslation() }
        )
        let container = OverlayContainerView(model: model, actions: actions)
        container.frame = CGRect(origin: .zero, size: screen.frame.size)

        let window = OverlayWindow(
            contentRect: container.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovable = false
        window.isMovableByWindowBackground = false
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.ignoresMouseEvents = false
        window.contentView = container
        window.setFrame(screen.frame, display: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        self.window = window

        setUpMonitors()
        AppLog.write("overlay: window on \(screen.localizedName) \(screen.frame)")
    }

    private func showPermissionNotice() {
        model.reset()
        model.phase = .needsPermission
        showWindow(on: OverlayPickerPlacement.screenForMouse())
        isActive = true
    }

    /// `--demo-surface overlay --demo-state permission` (SPEC 15).
    func showPermissionDemo() {
        showPermissionNotice()
    }

    /// Foreground refresh never prompts or captures a screen on its own.
    func refreshPermissions(screenRecordingGranted: Bool) {
        if screenRecordingGranted {
            if model.phase == .needsPermission {
                finish(reason: "screen recording permission granted")
            }
            return
        }
        guard isActive, model.phase != .needsPermission else { return }
        finish(reason: "screen recording permission revoked")
        showPermissionNotice()
    }

    /// `--demo-surface overlay` with no image: the empty state (SPEC 13).
    func showEmptyDemo() {
        isActive = true
        model.reset()
        model.phase = .empty
        showWindow(on: OverlayPickerPlacement.screenForMouse())
    }

    private func fail(_ message: String) {
        model.reset()
        model.phase = .failed(message)
        showWindow(on: OverlayPickerPlacement.screenForMouse())
    }

    // MARK: dismissal (SPEC 4.6 の 5)

    private func setUpMonitors() {
        guard monitors.isEmpty else { return }

        // Scroll and a window being dragged are other apps' events, so a global
        // monitor sees them.
        let global = NSEvent.addGlobalMonitorForEvents(
            matching: [.scrollWheel, .leftMouseDragged, .rightMouseDragged],
            handler: { [weak self] event in
                MainActor.assumeIsolated {
                    guard event.type != .scrollWheel || event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
                    self?.handleScreenChange(
                        reason: event.type == .scrollWheel ? "scroll" : "screen changed",
                        debounceNanoseconds: event.type == .scrollWheel
                            ? LiveOverlayDiff.AdaptiveBackoff.scrollDebounceNanoseconds
                            : LiveOverlayDiff.AdaptiveBackoff.activityDebounceNanoseconds
                    )
                }
            }
        )
        if let global { monitors.append(global) }
        let localChanges = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .leftMouseDragged, .rightMouseDragged]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard event.type != .scrollWheel || event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
                self?.handleScreenChange(
                    reason: event.type == .scrollWheel ? "scroll" : "screen changed",
                    debounceNanoseconds: event.type == .scrollWheel
                        ? LiveOverlayDiff.AdaptiveBackoff.scrollDebounceNanoseconds
                        : LiveOverlayDiff.AdaptiveBackoff.activityDebounceNanoseconds
                )
            }
            return event
        }
        if let localChanges { monitors.append(localChanges) }

        // Dynamic pass-through in live-follow mode: let scrolls and clicks go
        // straight through translated blocks to the underlying app, while keeping
        // the top live capsule and bottom control band instantly interactive.
        let globalMove = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged],
            handler: { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateMousePassThrough()
                }
            }
        )
        if let globalMove { monitors.append(globalMove) }

        let localMove = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged],
            handler: { [weak self] event in
                MainActor.assumeIsolated {
                    self?.updateMousePassThrough()
                }
                return event
            }
        )
        if let localMove { monitors.append(localMove) }

        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main,
            using: { [weak self] notification in
                let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    guard let self, let activated,
                          activated.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                    if self.model.isLiveFollowEnabled {
                        if activated.processIdentifier != self.captureOriginPID {
                            self.endLiveFollowForForegroundChange()
                        }
                        return
                    }
                    self.handleScreenChange(
                        reason: "front app changed",
                        debounceNanoseconds: LiveOverlayDiff.AdaptiveBackoff.appSwitchDebounceNanoseconds
                    )
                }
            }
        )
        workspaceObservers.append(observer)

        let keys = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown,
            handler: { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
                return consumed ? nil : event
            }
        )
        if let keys { monitors.append(keys) }

        let localFlags = NSEvent.addLocalMonitorForEvents(
            matching: .flagsChanged,
            handler: { [weak self] event in
                MainActor.assumeIsolated {
                    self?.model.optionDown = event.modifierFlags.contains(.option)
                }
                return event
            }
        )
        if let localFlags { monitors.append(localFlags) }

        // Global Option-hold monitor so source peek works even while the user
        // is interacting with a browser or PDF reader underneath the overlay.
        let globalFlags = NSEvent.addGlobalMonitorForEvents(
            matching: .flagsChanged,
            handler: { [weak self] event in
                MainActor.assumeIsolated {
                    self?.model.optionDown = event.modifierFlags.contains(.option)
                }
            }
        )
        if let globalFlags { monitors.append(globalFlags) }
    }

    private var workspaceObservers: [NSObjectProtocol] = []

    private func handleKey(_ event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true else { return false }
        switch event.keyCode {
        case 53: // esc
            finish(reason: "esc")
            return true
        case 8: // C
            if event.modifierFlags.contains(.command) {
                copyAll()
                return true
            }
        case 37: // L
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if !event.isARepeat && modifiers.isEmpty && model.canUseLiveFollow {
                toggleLiveFollow()
                return true
            }
        case 49: // Space
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if !event.isARepeat && modifiers.isEmpty && model.isLiveFollowEnabled {
                toggleLivePause()
                return true
            }
        case 15: // R
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if !event.isARepeat && modifiers.isEmpty && model.isLiveFollowEnabled {
                forceLiveRefresh()
                return true
            }
        default:
            break
        }
        return false
    }

    private func handleScreenChange(reason: String, debounceNanoseconds: UInt64) {
        guard isActive, window != nil else { return }
        if model.isLiveFollowEnabled {
            guard !model.isLivePaused else { return }
            scheduleLiveRefresh(reason: reason, debounceNanoseconds: debounceNanoseconds)
            return
        }
        dismissSoon(reason: reason)
    }

    /// A short delay, so a scroll that is really part of the reading does not
    /// take the overlay away the instant the wheel moves.
    private func dismissSoon(reason: String) {
        guard isActive, window != nil, dismissTask == nil else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            self?.finish(reason: reason)
        }
    }

    // MARK: live follow

    private var permitsLiveCapture: Bool {
        LiveOverlayScrollGate.permitsCapture(
            origin: captureOriginPID,
            foreground: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            ownPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    private func endLiveFollowForForegroundChange() {
        model.isLiveFrameUnverified = true
        model.hitRects = model.controlHitRects
        finish(reason: "live follow foreground changed")
    }

    private func toggleLiveFollow() {
        guard isActive, model.canUseLiveFollow, activeCaptureRect != nil else { return }
        if model.isLiveFollowEnabled {
            let disposition = LiveOverlayScrollGate.stopDisposition(
                readingComplete: readingComplete, alignmentUnverified: model.isLiveFrameUnverified
            )
            if disposition == .dismissUnverifiedInitialCapture {
                // This capture's whole/tiled OCR can still publish blocks.
                // Closing cancels it instead of exposing the stale snapshot.
                finish(reason: "live stopped during invalidated initial read")
                return
            }
            stopLiveFollowTasks()
            model.isLiveFollowEnabled = false
            model.isLivePaused = false
            model.isLiveUpdating = false
            model.isLiveRefreshWaitingToRetry = false
            if disposition == .discardUnverifiedFrame {
                // A frozen overlay must not revive the pre-scroll placement.
                translator.cancel(notify: false)
                model.blocks = []
                retryBlocks = []
                lastFrameFingerprint = nil
                model.isLiveFrameUnverified = false
            }
            updateHitRects()
            AppLog.write("overlay: live follow stopped")
            toast("ライブ追従を停止しました")
        } else {
            guard permitsLiveCapture else {
                endLiveFollowForForegroundChange()
                return
            }
            dismissTask?.cancel()
            dismissTask = nil
            liveBackoff.resetForActivity()
            model.isLiveFollowEnabled = true
            model.isLivePaused = false
            updateHitRects()
            startLivePollingLoop()
            scheduleLiveRefresh(reason: "enabled", debounceNanoseconds: 220_000_000)
            AppLog.write("overlay: live follow started")
            toast("ライブ追従を開始しました")
        }
    }

    private func toggleLivePause() {
        guard isActive, model.isLiveFollowEnabled else { return }
        model.isLivePaused.toggle()
        if model.isLivePaused {
            cancelLiveRefresh()
            updateMousePassThrough()
            AppLog.write("overlay: live follow paused")
        } else {
            liveBackoff.resetForActivity()
            updateMousePassThrough()
            AppLog.write("overlay: live follow resumed")
            scheduleLiveRefresh(reason: "resumed", debounceNanoseconds: 220_000_000)
        }
    }

    private func forceLiveRefresh() {
        guard isActive, model.isLiveFollowEnabled, activeCaptureRect != nil else { return }
        if model.isLivePaused {
            model.isLivePaused = false
            updateMousePassThrough()
        }
        liveBackoff.resetForActivity()
        if scrollGate.isHolding {
            cancelLiveRefresh()
        } else {
            liveDebounceTask?.cancel()
            liveDebounceTask = nil
        }
        model.isLiveRefreshWaitingToRetry = false
        requestLiveRefresh(trigger: "manual", force: true)
    }

    private func startLivePollingLoop() {
        livePollTask?.cancel()
        livePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = self.liveBackoff.currentIntervalNanoseconds
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isActive, self.model.isLiveFollowEnabled else { return }
                guard !self.model.isLivePaused,
                      self.activeLiveRefreshTask == nil,
                      self.liveDebounceTask == nil,
                      self.readingComplete else { continue }
                self.requestLiveRefresh(trigger: "poll")
            }
        }
    }

    private func stopLiveFollowTasks() {
        livePollTask?.cancel()
        livePollTask = nil
        cancelLiveRefresh()
        liveBackoff.resetForActivity()
    }

    private func cancelLiveRefresh() {
        if scrollGate.needsRecovery { lastFrameFingerprint = nil }
        scrollGate.reset()
        cancelLiveWorker()
    }

    private func cancelLiveWorker() {
        liveDebounceTask?.cancel()
        liveDebounceTask = nil
        activeLiveRefreshTask?.cancel()
        activeLiveRefreshTask = nil
        activeLiveRefreshForce = false
        pendingLiveRefreshTrigger = nil
        pendingLiveRefreshForce = false
        model.isLiveUpdating = false
    }

    private func scheduleLiveRefresh(reason: String, debounceNanoseconds: UInt64) {
        guard isActive, model.isLiveFollowEnabled, !model.isLivePaused else { return }
        liveBackoff.resetForActivity()
        let delay: UInt64
        if reason == "scroll" {
            // Invalidate captures already inside Vision, delayed reveals, and
            // translations still being fitted. Keep the IDs for matching, but
            // expose the source until we have placements for the new frame.
            if !model.isLiveFrameUnverified {
                model.isLiveFrameUnverified = true
                model.hitRects = model.controlHitRects
            }
            // Re-target an explicit refresh at the new viewport instead of
            // dropping it or forcing a read of the old position.
            let forced = activeLiveRefreshForce || pendingLiveRefreshForce
            scrollGate.scrolled(interruptingTranslation: translator.isRunning || !readingComplete || forced)
            cancelLiveWorker()
            if translator.isRunning { translator.cancel(notify: false) }
            delay = LiveOverlayScrollGate.captureDelayNanoseconds
        } else {
            liveDebounceTask?.cancel()
            delay = debounceNanoseconds
        }
        liveDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.liveDebounceTask = nil
            self.requestLiveRefresh(trigger: reason)
        }
    }

    // Polls, gestures and manual refreshes share a single cancellable worker.
    // During initial tiled OCR, only remember the last event (and any forced read).
    private func requestLiveRefresh(trigger: String, force: Bool = false) {
        guard isActive, model.isLiveFollowEnabled, !model.isLivePaused else { return }
        pendingLiveRefreshTrigger = trigger
        pendingLiveRefreshForce = pendingLiveRefreshForce || force
        drainLiveRefresh()
    }

    private func drainLiveRefresh() {
        guard readingComplete, activeLiveRefreshTask == nil,
              let trigger = pendingLiveRefreshTrigger else { return }
        let force = pendingLiveRefreshForce
        activeLiveRefreshForce = force
        pendingLiveRefreshTrigger = nil
        pendingLiveRefreshForce = false
        activeLiveRefreshTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.performLiveRefresh(trigger: trigger, force: force)
            // Pause/stop already released this slot. Never clear a newer worker.
            guard !Task.isCancelled else { return }
            self.activeLiveRefreshTask = nil
            self.activeLiveRefreshForce = false
            self.model.isLiveUpdating = false
            self.drainLiveRefresh()
        }
    }

    private func performLiveRefresh(trigger: String, force: Bool) async {
        guard isActive,
              model.isLiveFollowEnabled,
              !model.isLivePaused,
              let rect = activeCaptureRect else { return }
        let generation = captureGeneration

        do {
            let capture = try await ScreenCapturer.capture(rect: rect) { self.permitsLiveCapture }
            guard !Task.isCancelled,
                  generation == captureGeneration,
                  isActive,
                  model.isLiveFollowEnabled,
                  !model.isLivePaused else { return }

            let safeTopInset = capture.screen.safeAreaInsets.top
            if let window, window.frame != capture.screen.frame || model.screenSafeTopInset != safeTopInset {
                if window.frame != capture.screen.frame {
                    window.setFrame(capture.screen.frame, display: true)
                }
                model.windowWidth = window.frame.width
                model.windowHeight = window.frame.height
                model.screenSafeTopInset = safeTopInset
                updateHitRects()
            }

            let image = capture.image
            let previousFingerprint = lastFrameFingerprint
            let requiresRead = force || scrollGate.needsRecovery
            let alignmentUnverified = model.isLiveFrameUnverified
            // Run idle background polls at `.utility` QoS (Apple Silicon E-cores) and
            // active user-triggered refreshes at `.userInitiated` QoS (P-cores).
            let diffPriority: TaskPriority = (trigger == "poll" && !force) ? .utility : .userInitiated

            let fingerprint: LiveOverlayDiff.FrameFingerprint
            let frameUpdate: LiveOverlayScrollGate.FrameUpdate
            do {
                let state = Self.signposter.beginInterval("LiveFrameDiff")
                defer { Self.signposter.endInterval("LiveFrameDiff", state) }
                (fingerprint, frameUpdate) = try await Self.background(priority: diffPriority) {
                    // Avoid decoding a full-screen PixelImage on static frames.
                    let fp = LiveOverlayDiff.fingerprint(of: image)
                    return (fp, LiveOverlayScrollGate.classifyFrame(
                        from: previousFingerprint, to: fp,
                        requiresRead: requiresRead, alignmentUnverified: alignmentUnverified
                    ))
                }
            }
            try Task.checkCancellation()
            if case .unchanged = frameUpdate {
                model.isLiveRefreshWaitingToRetry = false
                if model.isLiveFrameUnverified {
                    model.isLiveFrameUnverified = false
                    updateHitRects()
                }
                scrollGate.reset()
                liveBackoff.recordUnchanged()
                return
            }
            let scrollEstimate: LiveOverlayDiff.VerticalScrollEstimate?
            if case .changed(let estimate) = frameUpdate {
                scrollEstimate = estimate
            } else {
                scrollEstimate = nil
            }
            liveBackoff.resetForActivity()
            // Commit only a fully processed fingerprint. Failed or cancelled OCR
            // must not make a changed, now-stationary frame look up to date.
            model.isLiveUpdating = true

            // Clear stale translations immediately on an abrupt tab/app/page switch
            // instead of leaving ghost overlays while Vision OCR runs.
            if case .sceneCut = frameUpdate, !model.blocks.isEmpty {
                lastFrameFingerprint = nil
                translator.cancel(notify: false)
                model.blocks = []
                retryBlocks = []
                updateHitRects()
                AppLog.write("overlay: live scene cut cleared stale blocks (\(trigger))")
            }

            let imageSize = CGSize(width: image.width, height: image.height)
            let stripPlan: LiveOverlayDiff.ScrollStripPlan? = {
                guard !requiresRead, !model.blocks.isEmpty, let scrollEstimate else { return nil }
                return LiveOverlayDiff.scrollStripPlan(
                    imageSize: imageSize,
                    estimate: scrollEstimate,
                    marginPixels: max(48, 32 * capture.scale)
                )
            }()

            // Run OCR (exposed scroll strip when confident, otherwise full frame)
            // concurrently with RGBA8 PixelImage decoding.
            let language = AppSettings.shared.overlayLanguage
            async let pixelsTask: PixelImage? = Self.background { PixelImage(cgImage: image) }

            var usedPartialStrip = false
            var retainedOCRBlocks: [OCRBlock] = []
            let lines: [OCRLine]
            do {
                let state = Self.signposter.beginInterval("LiveOCR")
                defer { Self.signposter.endInterval("LiveOCR", state) }
                if let plan = stripPlan {
                    let stripLines = try await ScreenOCR.lines(
                        in: image,
                        region: plan.ocrRegion,
                        language: language,
                        protectEdges: true
                    )
                    // Carry over previously recognized blocks whose shifted
                    // rects stay wholly inside the viewport and clear of the
                    // newly OCR'd strip.
                    let shiftedRetained: [OCRBlock] = model.blocks.compactMap { block -> OCRBlock? in
                        let shifted = block.pixelRect.offsetBy(dx: 0, dy: plan.dyPixels)
                        guard plan.canRetain(shiftedRect: shifted, in: imageSize) else { return nil }
                        let line = OCRLine(text: block.source, rect: shifted, confidence: 1)
                        return OCRBlock(lines: [line], rect: shifted)
                    }
                    if !shiftedRetained.isEmpty || !stripLines.isEmpty {
                        usedPartialStrip = true
                        retainedOCRBlocks = shiftedRetained
                        lines = stripLines
                    } else {
                        let wholePass = try await ScreenOCR.wholeLines(in: image, language: language, protectEdges: true)
                        lines = wholePass.isEmpty
                            ? try await ScreenOCR.recoveredLines(in: image, language: language, protectEdges: true)
                            : wholePass
                    }
                } else {
                    let wholePass = try await ScreenOCR.wholeLines(in: image, language: language, protectEdges: true)
                    lines = wholePass.isEmpty
                        ? try await ScreenOCR.recoveredLines(in: image, language: language, protectEdges: true)
                        : wholePass
                }
            }
            guard !Task.isCancelled,
                  generation == captureGeneration,
                  isActive,
                  model.isLiveFollowEnabled,
                  !model.isLivePaused else { return }

            if lines.isEmpty && retainedOCRBlocks.isEmpty {
                model.isLiveRefreshWaitingToRetry = false
                model.isLiveFrameUnverified = false
                scrollGate.reset()
                lastFrameFingerprint = fingerprint
                translator.cancel(notify: false)
                model.blocks = []
                retryBlocks = []
                model.phase = .showing
                updateHitRects()
                AppLog.write("overlay: live refresh (\(trigger)) found 0 blocks")
                return
            }

            guard let pixels = try await pixelsTask else {
                throw ScreenCapturer.CaptureError.failed("画像を読み取れませんでした")
            }
            let pointsPerPixel = 1 / max(1, capture.scale)
            let readings: [CGRect: TextInk.Reading] = lines.isEmpty
                ? [:]
                : try await Self.background {
                    Self.measure(lines, pixels: pixels, pointsPerPixel: pointsPerPixel)
                }
            guard !Task.isCancelled,
                  generation == captureGeneration,
                  isActive,
                  model.isLiveFollowEnabled else { return }

            let stripBlocks = OCRBlockBuilder.blocks(from: lines, sizeOf: { readings[$0.rect]?.size })
            let nextOCRBlocks = usedPartialStrip ? (retainedOCRBlocks + stripBlocks) : stripBlocks
            if usedPartialStrip {
                AppLog.write(String(
                    format: "overlay: live partial strip OCR dy=%.0f retained=%d new=%d",
                    stripPlan?.dyPixels ?? 0, retainedOCRBlocks.count, stripBlocks.count
                ))
            }
            if nextOCRBlocks.isEmpty {
                model.isLiveRefreshWaitingToRetry = false
                model.isLiveFrameUnverified = false
                scrollGate.reset()
                lastFrameFingerprint = fingerprint
                translator.cancel(notify: false)
                model.blocks = []
                retryBlocks = []
                model.phase = .showing
                updateHitRects()
                AppLog.write("overlay: live refresh (\(trigger)) found 0 blocks")
                return
            }

            let windowSize = window?.frame.size ?? capture.screen.frame.size
            model.windowHeight = windowSize.height
            model.windowWidth = windowSize.width
            displayScale = max(1, capture.screen.backingScaleFactor)
            let windowOffset = window.map {
                CGPoint(x: $0.frame.minX - capture.screen.frame.minX, y: $0.frame.minY - capture.screen.frame.minY)
            } ?? .zero
            captureRight = ScreenGeometry.windowRect(
                forPixelRect: CGRect(origin: .zero, size: imageSize),
                imageSize: imageSize,
                capture: capture.rect,
                screen: capture.screen
            ).maxX - windowOffset.x

            let tracked = model.blocks.map { block in
                LiveOverlayDiff.TrackedBlock(
                    id: block.id,
                    text: block.source,
                    rect: block.pixelRect,
                    translation: block.translation
                )
            }
            let estimatedScrollDy = scrollEstimate?.dyPixels ?? 0
            let blockDiffState = Self.signposter.beginInterval("LiveBlockDiff")
            let diff = LiveOverlayDiff.diff(
                previous: tracked,
                next: nextOCRBlocks,
                estimatedScrollDy: estimatedScrollDy
            )
            Self.signposter.endInterval("LiveBlockDiff", blockDiffState)
            let matchedByIndex = diff.matchedByNextIndex

            let measured = nextOCRBlocks.map {
                Self.measuredLineHeight(of: $0, readings: readings, fallback: $0.lineHeight)
            }
            let sortedHeights = measured.map(\.pixels).sorted()
            let medianLineHeight = sortedHeights.isEmpty ? 0 : sortedHeights[sortedHeights.count / 2]
            let ringWidth = max(OverlayBackground.ringWidth, OverlayBackground.ringWidth * capture.scale)
            // Only sample background/ink appearance for newly appeared blocks;
            // matched scrolled blocks inherit their already-measured styling in O(1).
            let addedIndexList = diff.addedIndexes
            let addedAppearances = try await Self.background {
                Dictionary(uniqueKeysWithValues: addedIndexList.map { index in
                    (
                        index,
                        Self.appearance(
                            nextOCRBlocks[index],
                            pixels: pixels,
                            lineHeight: measured[index].pixels,
                            medianLineHeight: medianLineHeight,
                            ringWidth: ringWidth
                        )
                    )
                })
            }
            guard !Task.isCancelled,
                  generation == captureGeneration,
                  isActive,
                  model.isLiveFollowEnabled else { return }

            var rebuilt: [OverlayBlock] = []
            rebuilt.reserveCapacity(nextOCRBlocks.count)
            var blockIDs: [Int] = []
            blockIDs.reserveCapacity(nextOCRBlocks.count)
            var relayoutIDs = Set<Int>()
            // Translations may have completed during appearance measurement.
            // Read the latest layout and text, not the earlier match snapshot.
            let previousByID = Dictionary(uniqueKeysWithValues: model.blocks.map { ($0.id, $0) })

            for (index, block) in nextOCRBlocks.enumerated() {
                if let match = matchedByIndex[index], let previous = previousByID[match.previousID] {
                    let reusedAppearance = Appearance(
                        background: previous.background,
                        textColor: previous.textColor,
                        isBold: previous.isBold
                    )
                    var updated = overlayBlock(
                        block,
                        id: previous.id,
                        capture: capture,
                        appearance: reusedAppearance,
                        windowOffset: windowOffset,
                        medianLineHeight: medianLineHeight,
                        lineHeightPixels: measured[index].pixels,
                        lineHeightSource: measured[index].source,
                        origin: "live-matched"
                    )
                    if let existingTranslation = previous.translation, !existingTranslation.isEmpty {
                        updated.translation = existingTranslation
                        let sameMetrics = abs(updated.frame.width - previous.frame.width) < 1
                            && abs(updated.availableHeight - previous.availableHeight) < 1
                            && abs(updated.lineHeight - previous.lineHeight) < 0.5
                            && updated.isBold == previous.isBold
                        if sameMetrics, let existingLayout = previous.layout {
                            updated.layout = existingLayout
                        } else {
                            relayoutIDs.insert(updated.id)
                        }
                    }
                    rebuilt.append(updated)
                    blockIDs.append(updated.id)
                } else {
                    let newID = allocateBlockID()
                    let appearance = addedAppearances[index] ?? Appearance(
                        background: .white,
                        textColor: .black,
                        isBold: false
                    )
                    let fresh = overlayBlock(
                        block,
                        id: newID,
                        capture: capture,
                        appearance: appearance,
                        windowOffset: windowOffset,
                        medianLineHeight: medianLineHeight,
                        lineHeightPixels: measured[index].pixels,
                        lineHeightSource: measured[index].source,
                        origin: "live-added"
                    )
                    rebuilt.append(fresh)
                    blockIDs.append(newID)
                }
            }

            // The new model replaces the frame associated with the old fingerprint.
            // Until relayout completes, cancellation must force another read.
            lastFrameFingerprint = nil
            model.blocks = rebuilt
            model.phase = .showing
            retryBlocks = nextOCRBlocks
            updateWidenLimits()
            for block in model.blocks where block.hasTranslation {
                if let previous = previousByID[block.id], previous.widenTo != block.widenTo {
                    relayoutIDs.insert(block.id)
                }
            }
            model.isLiveRefreshWaitingToRetry = false
            model.isLiveFrameUnverified = false
            updateHitRects()

            let targets = model.blocks.indices.filter { !model.blocks[$0].hasTranslation }
            // Reused translations have already moved. Only new work waits for
            // quiet, including cache hits that would otherwise flash instantly.
            if scrollGate.isHolding, !targets.isEmpty, translationAllowed {
                try await scrollGate.waitForNewTranslations()
                try Task.checkCancellation()
            }
            scrollGate.reset()
            if translationAllowed {
                let priorityOrder = targets.isEmpty ? nil : OverlayReadingOrder.prioritizedIndexes(for: nextOCRBlocks)
                translator.reconcileLiveFrame(
                    allBlocks: nextOCRBlocks,
                    blockIDs: blockIDs,
                    removedIDs: diff.removedIDs,
                    targetIndexes: targets,
                    priorityOrder: priorityOrder
                )
            } else if !diff.removedIDs.isEmpty {
                translator.cancelBlocks(ids: Set(diff.removedIDs))
            }

            for block in model.blocks where relayoutIDs.contains(block.id) {
                guard !Task.isCancelled, generation == captureGeneration, isActive else { return }
                if let translation = block.translation, !translation.isEmpty {
                    await apply(translation, toBlockID: block.id)
                }
            }

            try Task.checkCancellation()
            lastFrameFingerprint = fingerprint
            let dyLog = scrollEstimate.map { String(format: "%.0fpx", $0.dyPixels) } ?? "0px"
            AppLog.write("overlay: live refresh (\(trigger)) dy=\(dyLog) matched=\(diff.matched.count) "
                + "added=\(diff.addedIndexes.count) removed=\(diff.removedIDs.count) "
                + "queued=\(targets.count)")
        } catch {
            guard !Task.isCancelled else { return }
            liveBackoff.recordUnchanged()
            if case ScreenCapturer.CaptureError.foregroundChanged = error {
                endLiveFollowForForegroundChange()
                return
            }
            model.isLiveRefreshWaitingToRetry = true
            AppLog.write("overlay: live refresh failed (\(trigger)): \(error)")
        }
    }

    // MARK: actions

    private func retryTranslation() {
        guard isActive, !retryBlocks.isEmpty else { return }
        if scrollGate.isHolding {
            forceLiveRefresh()
            return
        }
        model.translationFailure = nil
        model.phase = .showing
        translationAllowed = true
        readingComplete = true
        updateHitRects()
        let ids = model.blocks.count == retryBlocks.count ? model.blocks.map(\.id) : nil
        translator.start(blocks: retryBlocks, blockIDs: ids)
    }

    private func copyBlock(_ blockID: Int) {
        guard !model.isLiveFrameUnverified,
              let block = model.blocks.first(where: { $0.id == blockID }) else { return }
        let text = block.translation ?? ""
        guard Clipboard.copy(text) else { return }
        AppLog.write("overlay: copied block \(blockID) (\(text.count) chars)")
        toast("コピーしました")
    }

    private func copyAll() {
        guard !model.isLiveFrameUnverified else { return }
        let text = model.blocks.compactMap(\.translation).filter { !$0.isEmpty }.joined(separator: "\n")
        guard Clipboard.copy(text) else { return }
        AppLog.write("overlay: copied all (\(model.blocks.count) blocks)")
        toast("コピーしました")
    }

    private func toast(_ message: String) {
        model.toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1.2))
            } catch {
                return
            }
            self?.model.toast = nil
        }
    }

    // MARK: teardown

    /// Puts everything away with a 200ms fade (SPEC 4.6 の 5).
    func finish(reason: String) {
        guard isActive || window != nil else { return }
        dismissTask?.cancel()
        dismissTask = nil
        stopLiveFollowTasks()
        activeCaptureRect = nil
        captureOriginPID = nil
        lastFrameFingerprint = nil
        model.isLiveFollowEnabled = false
        model.isLivePaused = false
        model.isLiveUpdating = false
        captureGeneration += 1
        captureTask?.cancel()
        captureTask = nil
        translationAllowed = false
        retryBlocks = []
        toastTask?.cancel()
        toastTask = nil
        translator.cancel(notify: false)
        picker.hide()
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers = []

        let closing = window
        window = nil
        isActive = false
        if let closing {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                closing.animator().alphaValue = 0
            } completionHandler: {
                MainActor.assumeIsolated {
                    closing.orderOut(nil)
                }
            }
        }
        model.phase = .idle
        AppLog.write("overlay: finished (\(reason))")
    }

    // MARK: helpers

    /// Expensive image and CoreText work never runs on the UI executor.
    /// Detached work still stops when its capture/translation is cancelled.
    nonisolated private static func background<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () -> T
    ) async throws -> T {
        let worker = Task.detached(priority: priority) {
            try Task.checkCancellation()
            return operation()
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
        }
    }

    /// Resolves non-overlapping, clamped, pixel-snapped frames for every
    /// translated block and updates the AppKit hit-test regions to match 1:1.
    private func updateHitRects() {
        let translated = model.blocks.filter(\.hasTranslation)
        let inputs = translated.map { block in
            OverlayGeometry.PlacementInput(
                id: block.id,
                frame: block.frame,
                width: block.layout?.width ?? block.frame.width,
                height: max(block.frame.height, block.layout?.textHeight ?? block.lineHeight)
            )
        }
        let windowBounds = CGRect(x: 0, y: 0, width: model.windowWidth, height: model.windowHeight)
        let placements = OverlayGeometry.resolvePlacements(
            inputs,
            in: windowBounds,
            scale: displayScale
        )
        var rects: [CGRect] = []
        rects.reserveCapacity(translated.count + 1)
        for index in model.blocks.indices {
            let id = model.blocks[index].id
            if let placed = placements[id] {
                if model.blocks[index].resolvedFrame != placed {
                    model.blocks[index].resolvedFrame = placed
                }
                if !model.isLiveFrameUnverified {
                    rects.append(placed.insetBy(dx: -4, dy: -2))
                }
            } else if model.blocks[index].resolvedFrame != nil {
                model.blocks[index].resolvedFrame = nil
            }
        }
        var controls: [CGRect] = []
        if model.windowHeight > 0 {
            let windowSize = CGSize(width: model.windowWidth, height: model.windowHeight)
            let band = OverlayModel.bandRect(windowSize: windowSize).insetBy(dx: -10, dy: -10)
            rects.append(band)
            controls.append(band)
            if model.isLiveFollowEnabled {
                let badge = model.liveBadgeRect.insetBy(dx: -10, dy: -10)
                rects.append(badge)
                controls.append(badge)
            }
        }
        model.hitRects = rects
        model.controlHitRects = controls
        updateMousePassThrough()
    }

    /// Toggles `window.ignoresMouseEvents` dynamically during active live-follow
    /// mode so scroll-wheel events and clicks over translated text pass natively
    /// through WindowServer to the underlying app, while hovering the top live
    /// capsule or bottom control band makes them immediately interactive.
    private func updateMousePassThrough(atScreenPoint point: CGPoint = NSEvent.mouseLocation) {
        guard let window else { return }
        guard model.isLiveFollowEnabled && !model.isLivePaused && model.phase == .showing else {
            if window.ignoresMouseEvents {
                window.ignoresMouseEvents = false
            }
            return
        }
        let local = window.convertPoint(fromScreen: point)
        let overControl = model.controlHitRects.contains(where: { $0.contains(local) })
        let shouldIgnore = !overControl
        if window.ignoresMouseEvents != shouldIgnore {
            window.ignoresMouseEvents = shouldIgnore
        }
    }
}
