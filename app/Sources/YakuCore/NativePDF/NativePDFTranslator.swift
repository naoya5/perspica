import CoreGraphics
import CoreText
import Foundation
import PDFKit

/// Translates a PDF with its layout kept, with Swift and system frameworks only.
///
/// For each page: interpret the content stream, group glyphs into paragraphs,
/// translate the paragraphs, then build two copies of the document with
/// text operators removed:
/// - the background copy loses every glyph of a translated paragraph;
/// - the formula copy loses only their non-formula glyphs, so it still holds
///   each inline formula exactly where it was.
/// The output page is the background page, the Japanese text typeset into the
/// paragraph boxes, and each inline formula drawn from the formula copy,
/// clipped to its box and moved to where the typesetter placed it.
public enum NativePDFTranslator {
    public struct Options: Sendable {
        /// 0-based page indices to translate. Nil means every page. Other pages are copied unchanged.
        public var pages: Set<Int>?
        /// How many paragraphs are sent to the engine at once.
        public var concurrency: Int

        public init(pages: Set<Int>? = nil, concurrency: Int = 4) {
            self.pages = pages
            self.concurrency = concurrency
        }
    }

    public enum Failure: Error, Equatable {
        case unreadable
        case encrypted
        /// No page had text to translate: a scan, or text drawn as outlines.
        case noText
    }

    /// Source text in, translation out. Inline formulas arrive as `{v0}`, `{v1}`, ...
    public typealias Translate = @Sendable (String) async throws -> String
    /// Fraction done (0...1) and a stage name from `PDFStage`.
    public typealias Progress = @Sendable (Double, String) -> Void

    public struct Result: Sendable {
        public var paragraphs: Int
        public var formulaFallbacks: Int
        /// Paragraphs the model gave back as they were, left untouched.
        public var unchanged: Int
    }

    public static func translate(input: URL, monoOutput: URL, dualOutput: URL?, options: Options = Options(),
                                 translate: @escaping Translate, progress: @escaping Progress) async throws -> Result {
        progress(0, PDFStage.reading)
        guard let document = CGPDFDocument(input as CFURL) else { throw Failure.unreadable }
        guard !document.isEncrypted else { throw Failure.encrypted }

        // 1–2. Pipeline page analysis directly into paragraph translation:
        // as soon as a page finishes content interpretation and layout
        // analysis, its paragraphs enter the shared translation workers
        // (with document-wide deduplication) while remaining pages analyze.
        let pipelined = try await analyzeAndTranslatePipeline(
            in: document,
            input: input,
            selected: options.pages,
            concurrency: options.concurrency,
            translate: translate,
            progress: progress
        )
        var pages = pipelined.pages
        guard pipelined.totalParagraphs > 0 else { throw Failure.noText }
        for offset in pages.indices { pages[offset].restoreDroppedText() }

        // 3. Strip the text and compose the output.
        progress(0.9, PDFStage.writing)
        try Task.checkCancellation()
        let needsFormulaSource = pages.contains { work in
            work.pieces.values.contains { !$0.formulas.isEmpty }
        }
        var backgroundEdits: [Int: [UInt8]] = [:]
        var formulaEdits: [Int: [UInt8]] = [:]
        var backgroundStreams: [UnsafeRawPointer: [UInt8]] = [:]
        var formulaStreams: [UnsafeRawPointer: [UInt8]] = [:]
        for work in pages {
            let stripped = work.stripped(includeFormulas: needsFormulaSource)
            backgroundEdits[work.index] = stripped.background
            backgroundStreams.merge(stripped.backgroundStreams) { $1 }
            if needsFormulaSource {
                formulaEdits[work.index] = stripped.formulas
                // A form drawn on several pages is stripped by the last page that
                // touches it. Its text is the same everywhere, so the result is too.
                formulaStreams.merge(stripped.formulaStreams) { $1 }
            }
        }
        let backgroundData = try PDFRewriter.rewrite(document, replacements: backgroundEdits,
                                                     streamReplacements: backgroundStreams)
        guard let backgroundProvider = CGDataProvider(data: backgroundData as CFData),
              let background = CGPDFDocument(backgroundProvider)
        else { throw Failure.unreadable }

        let formulaSource: CGPDFDocument?
        if needsFormulaSource {
            let formulaData = try PDFRewriter.rewrite(document, replacements: formulaEdits,
                                                      streamReplacements: formulaStreams)
            guard let formulaProvider = CGDataProvider(data: formulaData as CFData),
                  let source = CGPDFDocument(formulaProvider)
            else { throw Failure.unreadable }
            formulaSource = source
        } else {
            formulaSource = nil
        }

        try compose(document: document, background: background, formulaSource: formulaSource,
                    pages: Dictionary(uniqueKeysWithValues: pages.map { ($0.index, $0) }),
                    to: monoOutput, dualOutput: dualOutput)
        progress(1, PDFStage.writing)
        return Result(
            paragraphs: pipelined.totalParagraphs,
            formulaFallbacks: pipelined.formulaFallbacks,
            unchanged: pipelined.unchanged
        )
    }

    // MARK: - Analysis

    struct Translated: Sendable {
        var pieces: [PDFFormulaPlaceholders.Piece]
        var formulas: [PDFTextSegment]
        var isFallback: Bool
    }

    struct PageWork: Sendable {
        var index: Int
        var mediaBox: CGRect
        /// Visible crop box (intersected with `mediaBox`) used for margins, alignment and growth bounds.
        var cropBox: CGRect
        var page: PDFPageContent
        var paragraphs: [PDFParagraph]
        var pieces: [Int: Translated] = [:]
        /// Address of each form stream this page draws, by stream index, for
        /// `PDFRewriter`'s stream replacements. A pointer is not `Sendable`, so
        /// the address travels as an integer.
        var formStreamKeys: [Int: UInt] = [:]

        init(index: Int, mediaBox: CGRect, cropBox: CGRect? = nil, page: PDFPageContent,
             paragraphs: [PDFParagraph], pieces: [Int: Translated] = [:],
             formStreamKeys: [Int: UInt] = [:]) {
            self.index = index
            self.mediaBox = mediaBox
            self.cropBox = cropBox ?? mediaBox
            self.page = page
            self.paragraphs = paragraphs
            self.pieces = pieces
            self.formStreamKeys = formStreamKeys
        }

        /// The stripped page content and the stripped form streams of both copies.
        struct StrippedContents {
            var background: [UInt8]
            var formulas: [UInt8]
            var backgroundStreams: [UnsafeRawPointer: [UInt8]]
            var formulaStreams: [UnsafeRawPointer: [UInt8]]
        }

        /// Text operators go as a whole: one that draws mostly translated text is
        /// removed. When it also draws a paragraph that stays as it was (two figure
        /// labels in one operator, one translated), that paragraph is set again in
        /// its own words at its place, or it would vanish. Conversely, if a
        /// translated paragraph's visible glyphs all live inside operators that were
        /// kept, skip redrawing it so translated text is never painted over original glyphs.
        mutating func restoreDroppedText() {
            func visible(_ glyph: Int) -> Bool {
                page.glyphs.indices.contains(glyph)
                    && !page.glyphs[glyph].unicode.trimmingCharacters(in: .whitespaces).isEmpty
            }
            var changed = true
            var dropped = Set<Int>()
            while changed {
                changed = false
                var translated = Set<Int>()
                for index in pieces.keys { translated.formUnion(paragraphs[index].glyphIndices) }
                dropped.removeAll(keepingCapacity: true)
                for op in page.showOps where !op.glyphRange.isEmpty {
                    let count = op.glyphRange.filter { translated.contains($0) }.count
                    if count * 2 > op.glyphRange.count { dropped.formUnion(op.glyphRange) }
                }
                for (index, paragraph) in paragraphs.enumerated() where pieces[index] == nil {
                    guard paragraph.role != .formula,
                          paragraph.glyphIndices.contains(where: { dropped.contains($0) && visible($0) })
                    else { continue }
                    let text = PDFFormulaPlaceholders.plainSource(for: paragraph.segments)
                    guard text.contains(where: \.isLetter) || text.contains(where: \.isNumber) else { continue }
                    pieces[index] = Translated(pieces: [.text(text)], formulas: [], isFallback: true)
                    changed = true
                }
            }
            // Prevent double-drawing when every visible glyph of a translated
            // paragraph sits in an operator that was not stripped.
            for index in Array(pieces.keys) {
                let visibleGlyphs = paragraphs[index].glyphIndices.filter(visible)
                guard !visibleGlyphs.isEmpty else { continue }
                if !visibleGlyphs.contains(where: { dropped.contains($0) }) {
                    pieces.removeValue(forKey: index)
                }
            }
        }

        /// Content without the translated paragraphs' glyphs, and content
        /// without only their non-formula glyphs.
        func stripped(includeFormulas: Bool = true) -> StrippedContents {
            var translatedGlyphs = Set<Int>()
            var formulaGlyphs = Set<Int>()
            var movedFormulaBoxes: [CGRect] = []
            for (index, paragraph) in paragraphs.enumerated() where pieces[index] != nil {
                let formulas = paragraph.segments.compactMap { segment -> (box: CGRect, baseline: CGFloat)? in
                    if case .formula(_, let bounds, let baseline) = segment {
                        return (bounds.insetBy(dx: -0.5, dy: -0.5), baseline)
                    }
                    return nil
                }
                if !(pieces[index]?.isFallback ?? true) { movedFormulaBoxes += formulas.map(\.box) }
                for glyph in paragraph.glyphIndices {
                    translatedGlyphs.insert(glyph)
                    if includeFormulas {
                        let item = page.glyphs[glyph]
                        let center = CGPoint(x: item.bounds.midX, y: item.bounds.midY)
                        // A tall formula (a radical, a fraction) reaches over the next line's
                        // text, so a glyph counts only if it is a math glyph or sits on the
                        // formula's own line.
                        if formulas.contains(where: { formula in
                            formula.box.contains(center)
                                && (item.style.isMath || abs(item.origin.y - formula.baseline) <= item.fontSize * 0.8)
                        }) {
                            formulaGlyphs.insert(glyph)
                        }
                    }
                }
            }
            var dropAll = Set<Int>()
            var dropText = Set<Int>()
            for (opIndex, op) in page.showOps.enumerated() where !op.glyphRange.isEmpty {
                let glyphs = op.glyphRange
                let translated = glyphs.filter { translatedGlyphs.contains($0) }.count
                // An operator is removed when most of its glyphs belong to translated text.
                guard translated * 2 > glyphs.count else { continue }
                dropAll.insert(opIndex)
                if includeFormulas {
                    // The formula copy keeps an operator that draws part of a formula (TeX
                    // draws "= 8" as one operator) as long as its other glyphs fall outside
                    // every formula box, because each formula is drawn by clipping this copy
                    // to its box. A tall formula's box can reach over a neighbouring line.
                    let drawsFormula = glyphs.contains { formulaGlyphs.contains($0) }
                    let textInsideAFormulaBox = glyphs.contains { glyph in
                        guard !formulaGlyphs.contains(glyph) else { return false }
                        let box = page.glyphs[glyph].bounds
                        let center = CGPoint(x: box.midX, y: box.midY)
                        return movedFormulaBoxes.contains { $0.contains(center) }
                    }
                    if !drawsFormula || textInsideAFormulaBox { dropText.insert(opIndex) }
                }
            }
            // Fraction bars and radical signs are paths. They move with their
            // formula, so the background must not keep them at the old place.
            let movedPaths: [PDFStreamRange] = movedFormulaBoxes.isEmpty ? [] : page.graphics.compactMap { graphic in
                guard graphic.kind == .path, let range = graphic.byteRange,
                      movedFormulaBoxes.contains(where: { $0.contains(graphic.bounds) }) else { return nil }
                return PDFStreamRange(stream: graphic.stream, range: range)
            }
            let background = PDFContentStripper.removing(dropAll, from: page.streams,
                                                         showOps: page.showOps, paths: movedPaths)
            let pageContent = page.streams.first ?? []
            if !includeFormulas {
                return StrippedContents(background: background[0] ?? pageContent,
                                        formulas: pageContent,
                                        backgroundStreams: formReplacements(background),
                                        formulaStreams: [:])
            }
            let formulas = PDFContentStripper.removing(dropText, from: page.streams, showOps: page.showOps)
            return StrippedContents(background: background[0] ?? pageContent,
                                    formulas: formulas[0] ?? pageContent,
                                    backgroundStreams: formReplacements(background),
                                    formulaStreams: formReplacements(formulas))
        }

        /// The changed form streams, keyed by the stream pointer the rewriter sees.
        private func formReplacements(_ streams: [Int: [UInt8]]) -> [UnsafeRawPointer: [UInt8]] {
            var replacements: [UnsafeRawPointer: [UInt8]] = [:]
            for (index, bytes) in streams {
                guard index != 0, let address = formStreamKeys[index],
                      let key = UnsafeRawPointer(bitPattern: address) else { continue }
                replacements[key] = bytes
            }
            return replacements
        }

        /// Only the page streams, for diagnostics that do not look at forms.
        func strippedContents() -> (background: [UInt8], formulas: [UInt8]) {
            let stripped = stripped()
            return (stripped.background, stripped.formulas)
        }
    }

    /// Visible crop box of `page`, intersected with its media box per PDF 1.7 §14.11.2.
    static func effectiveCropBox(of page: CGPDFPage) -> CGRect {
        let media = page.getBoxRect(.mediaBox)
        let crop = page.getBoxRect(.cropBox)
        guard crop.width > 0, crop.height > 0 else { return media }
        let clipped = (media.width > 0 && media.height > 0) ? crop.intersection(media) : crop
        return (!clipped.isNull && clipped.width > 0 && clipped.height > 0) ? clipped : media
    }

    static func analyze(_ page: CGPDFPage, index: Int, textSource: PDFPage? = nil) -> PageWork {
        let mediaBox = page.getBoxRect(.mediaBox)
        let cropBox = effectiveCropBox(of: page)
        let reading = PDFPageReader.read(page)
        var interpreted = reading.content
        if let textSource { PDFTextRecovery.fill(&interpreted.glyphs, from: textSource) }
        let paragraphs = keepingFigureLabels(
            PDFLayoutAnalyzer.paragraphs(glyphs: interpreted.glyphs, graphics: interpreted.graphics, pageBox: cropBox),
            in: interpreted)
        return PageWork(index: index, mediaBox: mediaBox, cropBox: cropBox, page: interpreted,
                        paragraphs: paragraphs,
                        formStreamKeys: reading.formStreams.mapValues {
                            UInt(bitPattern: unsafeBitCast($0, to: UnsafeRawPointer.self))
                        })
    }

    /// Reads page snapshots serially from CoreGraphics, then runs content
    /// interpretation and layout analysis concurrently across CPU cores.
    static func analyzePages(
        in document: CGPDFDocument,
        input: URL,
        selected: Set<Int>?,
        progress: @Sendable (Int, Int) -> Void
    ) async throws -> [PageWork] {
        var snapshots: [PDFPageSnapshot] = []
        let totalPages = document.numberOfPages
        snapshots.reserveCapacity(selected?.count ?? totalPages)
        for index in 0..<totalPages where selected?.contains(index) ?? true {
            try Task.checkCancellation()
            guard let page = document.page(at: index + 1) else { continue }
            snapshots.append(PDFPageReader.snapshot(page, index: index))
        }
        guard !snapshots.isEmpty else { return [] }

        let workerLimit = min(snapshots.count, max(2, ProcessInfo.processInfo.activeProcessorCount))

        // 1. Interpret all content streams and decode fonts in parallel.
        var contents = [PDFPageContent?](repeating: nil, count: snapshots.count)
        try await withThrowingTaskGroup(of: (Int, PDFPageContent).self) { group in
            var next = 0
            func enqueue() {
                guard next < snapshots.count else { return }
                let offset = next
                let snapshot = snapshots[offset]
                group.addTask {
                    try Task.checkCancellation()
                    return (offset, PDFPageReader.interpret(snapshot))
                }
                next += 1
            }
            for _ in 0..<workerLimit { enqueue() }
            while let (offset, content) = try await group.next() {
                contents[offset] = content
                enqueue()
            }
        }

        // 2. Lazily open PDFKit only if at least one page has unmapped glyphs.
        let needsRecovery = contents.indices.filter { offset in
            guard let content = contents[offset] else { return false }
            return content.glyphs.contains { $0.unicode.isEmpty && $0.renderMode != 3 && $0.renderMode != 7 }
        }
        if !needsRecovery.isEmpty, let textSource = PDFDocument(url: input) {
            for offset in needsRecovery {
                try Task.checkCancellation()
                guard var content = contents[offset],
                      let pdfPage = textSource.page(at: snapshots[offset].index) else { continue }
                PDFTextRecovery.fill(&content.glyphs, from: pdfPage)
                contents[offset] = content
            }
        }

        // 3. Run layout analysis in parallel, preserving original page order.
        var works = [PageWork?](repeating: nil, count: snapshots.count)
        try await withThrowingTaskGroup(of: (Int, PageWork).self) { group in
            var next = 0
            var finished = 0
            func enqueue() {
                while next < snapshots.count {
                    let offset = next
                    next += 1
                    let snapshot = snapshots[offset]
                    guard let interpreted = contents[offset] else { continue }
                    group.addTask {
                        try Task.checkCancellation()
                        let paragraphs = keepingFigureLabels(
                            PDFLayoutAnalyzer.paragraphs(glyphs: interpreted.glyphs,
                                                         graphics: interpreted.graphics,
                                                         pageBox: snapshot.cropBox),
                            in: interpreted
                        )
                        let work = PageWork(
                            index: snapshot.index,
                            mediaBox: snapshot.mediaBox,
                            cropBox: snapshot.cropBox,
                            page: interpreted,
                            paragraphs: paragraphs,
                            formStreamKeys: snapshot.formStreamKeys
                        )
                        return (offset, work)
                    }
                    return
                }
            }
            for _ in 0..<workerLimit { enqueue() }
            while let (offset, work) = try await group.next() {
                works[offset] = work
                finished += 1
                progress(finished, snapshots.count)
                enqueue()
            }
        }
        return works.compactMap { $0 }
    }

    /// A figure drawn as a form XObject carries its labels inside the form, in
    /// type well below the body size. Those labels stay as they are, like the
    /// text the layout finds inside a figure drawn directly on the page. A page
    /// that is itself wrapped in a form keeps body-sized text, so it is translated.
    static func keepingFigureLabels(_ paragraphs: [PDFParagraph], in page: PDFPageContent) -> [PDFParagraph] {
        let sizes = page.glyphs.filter { $0.isUpright && !$0.unicode.isEmpty }.map(\.fontSize).sorted()
        guard !sizes.isEmpty else { return paragraphs }
        let bodySize = sizes[sizes.count / 2]
        func insideForm(_ glyph: Int) -> Bool {
            let op = page.glyphs[glyph].opIndex
            return page.showOps.indices.contains(op) && page.showOps[op].stream != 0
        }
        return paragraphs.map { paragraph in
            guard paragraph.translate, paragraph.fontSize < bodySize * 0.75,
                  !paragraph.glyphIndices.isEmpty, paragraph.glyphIndices.allSatisfy(insideForm) else { return paragraph }
            var label = paragraph
            label.translate = false
            label.role = .other
            return label
        }
    }

    static func inheritedDictionary(_ key: String, of page: CGPDFPage) -> CGPDFDictionaryRef? {
        var current = page.dictionary
        while let dictionary = current {
            var found: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dictionary, key, &found) { return found }
            var parent: CGPDFDictionaryRef?
            current = CGPDFDictionaryGetDictionary(dictionary, "Parent", &parent) ? parent : nil
        }
        return nil
    }

    static func xobjectKinds(in resources: CGPDFDictionaryRef) -> [String: PDFGraphic.Kind] {
        var xobjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return [:] }
        final class Box: @unchecked Sendable { var kinds: [String: PDFGraphic.Kind] = [:] }
        let box = Box()
        CGPDFDictionaryApplyBlock(xobjects, { key, value, info in
            let box = Unmanaged<Box>.fromOpaque(info!).takeUnretainedValue()
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                  let dictionary = CGPDFStreamGetDictionary(stream) else { return true }
            var subtype: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype {
                box.kinds[String(cString: key)] = String(cString: subtype) == "Form" ? .form : .image
            }
            return true
        }, Unmanaged.passUnretained(box).toOpaque())
        return box.kinds
    }

    // MARK: - Translation

    /// Key for deduplicating identical paragraph text across pages while keeping
    /// each occurrence's own formula geometry intact.
    private struct TranslationKey: Hashable, Sendable {
        let source: String
        /// Non-empty only when the paragraph contains inline formulas, so two
        /// paragraphs with the same `{v0}` skeleton but different formula text
        /// still produce distinct fallback translations if needed.
        let plainSource: String
    }

    private struct UniqueJobGroup: Sendable {
        let sampleSegments: [PDFTextSegment]
        let occurrences: [(position: Int, formulas: [PDFTextSegment])]
    }

    private struct PipelinedResult: Sendable {
        var pages: [PageWork]
        var totalParagraphs: Int
        var formulaFallbacks: Int
        var unchanged: Int
    }

    private struct QueuedParagraph: Sendable {
        let pageOffset: Int
        let paragraphIndex: Int
        let key: TranslationKey
        let segments: [PDFTextSegment]
        let formulas: [PDFTextSegment]
    }

    /// Coordinates document-wide deduplication and bounded concurrency while
    /// pages stream in from layout analysis.
    private actor PipelineCoordinator {
        private let concurrency: Int
        private var inFlight: [TranslationKey: Task<Translated?, Error>] = [:]
        private var activeSlots = 0
        private var waiters: [CheckedContinuation<Void, Error>] = []

        init(concurrency: Int) {
            self.concurrency = max(1, concurrency)
        }

        private func acquireSlot() async throws {
            try Task.checkCancellation()
            if activeSlots < concurrency {
                activeSlots += 1
                return
            }
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(continuation)
            }
        }

        private func releaseSlot() {
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            } else {
                activeSlots = max(0, activeSlots - 1)
            }
        }

        func translate(
            key: TranslationKey,
            segments: [PDFTextSegment],
            using translate: @escaping Translate
        ) async throws -> Translated? {
            if let existing = inFlight[key] {
                return try await existing.value
            }
            let task = Task<Translated?, Error> {
                try await self.acquireSlot()
                defer { Task { self.releaseSlot() } }
                return try await NativePDFTranslator.translateParagraph(segments, translate: translate)
            }
            inFlight[key] = task
            return try await task.value
        }

        func cancelAll() {
            for task in inFlight.values { task.cancel() }
            while !waiters.isEmpty {
                waiters.removeFirst().resume(throwing: CancellationError())
            }
        }
    }

    /// Serializes lazy PDFKit glyph recovery across concurrent page analyzers.
    private actor PDFKitRecoveryGate {
        private let input: URL
        private var document: PDFDocument?
        private var loaded = false

        init(input: URL) {
            self.input = input
        }

        func recover(_ glyphs: [PDFGlyph], pageIndex: Int) -> [PDFGlyph] {
            if !loaded {
                loaded = true
                document = PDFDocument(url: input)
            }
            guard let pdfPage = document?.page(at: pageIndex) else { return glyphs }
            var copy = glyphs
            PDFTextRecovery.fill(&copy, from: pdfPage)
            return copy
        }
    }

    /// Runs page interpretation + layout analysis and paragraph translation as a
    /// pipelined producer-consumer flow so page 1 starts translating immediately
    /// while subsequent pages are still being analyzed.
    private static func analyzeAndTranslatePipeline(
        in document: CGPDFDocument,
        input: URL,
        selected: Set<Int>?,
        concurrency: Int,
        translate: @escaping Translate,
        progress: @escaping Progress
    ) async throws -> PipelinedResult {
        var snapshots: [PDFPageSnapshot] = []
        let totalPages = document.numberOfPages
        snapshots.reserveCapacity(selected?.count ?? totalPages)
        for index in 0..<totalPages where selected?.contains(index) ?? true {
            try Task.checkCancellation()
            guard let page = document.page(at: index + 1) else { continue }
            snapshots.append(PDFPageReader.snapshot(page, index: index))
        }
        guard !snapshots.isEmpty else {
            return PipelinedResult(pages: [], totalParagraphs: 0, formulaFallbacks: 0, unchanged: 0)
        }

        let pageCount = snapshots.count
        let analyzerLimit = min(pageCount, max(2, ProcessInfo.processInfo.activeProcessorCount))
        let recoveryGate = PDFKitRecoveryGate(input: input)
        let coordinator = PipelineCoordinator(concurrency: concurrency)

        var works = [PageWork?](repeating: nil, count: pageCount)
        var analyzedPages = 0
        var totalParagraphs = 0
        var completedParagraphs = 0
        var formulaFallbacks = 0
        var unchanged = 0

        enum Event: Sendable {
            case pageAnalyzed(offset: Int, work: PageWork, paragraphs: [QueuedParagraph])
            case paragraphTranslated(pageOffset: Int, paragraphIndex: Int, translated: Translated?)
        }

        do {
            try await withThrowingTaskGroup(of: Event.self) { group in
                var nextPage = 0

                func enqueuePage() {
                    guard nextPage < pageCount else { return }
                    let offset = nextPage
                    let snapshot = snapshots[offset]
                    nextPage += 1
                    group.addTask {
                        try Task.checkCancellation()
                        var interpreted = PDFPageReader.interpret(snapshot)
                        let needsRecovery = interpreted.glyphs.contains {
                            $0.unicode.isEmpty && $0.renderMode != 3 && $0.renderMode != 7
                        }
                        if needsRecovery {
                            interpreted.glyphs = await recoveryGate.recover(interpreted.glyphs, pageIndex: snapshot.index)
                        }
                        try Task.checkCancellation()
                        let paragraphs = keepingFigureLabels(
                            PDFLayoutAnalyzer.paragraphs(
                                glyphs: interpreted.glyphs,
                                graphics: interpreted.graphics,
                                pageBox: snapshot.cropBox
                            ),
                            in: interpreted
                        )
                        let work = PageWork(
                            index: snapshot.index,
                            mediaBox: snapshot.mediaBox,
                            cropBox: snapshot.cropBox,
                            page: interpreted,
                            paragraphs: paragraphs,
                            formStreamKeys: snapshot.formStreamKeys
                        )
                        let queued: [QueuedParagraph] = paragraphs.indices.compactMap { pIndex in
                            guard paragraphs[pIndex].translate else { return nil }
                            let segments = paragraphs[pIndex].segments
                            let (source, formulas) = PDFFormulaPlaceholders.source(for: segments)
                            let plainSource = formulas.isEmpty ? "" : PDFFormulaPlaceholders.plainSource(for: segments)
                            let key = TranslationKey(source: source, plainSource: plainSource)
                            return QueuedParagraph(
                                pageOffset: offset,
                                paragraphIndex: pIndex,
                                key: key,
                                segments: segments,
                                formulas: formulas
                            )
                        }
                        return .pageAnalyzed(offset: offset, work: work, paragraphs: queued)
                    }
                }

                for _ in 0..<analyzerLimit { enqueuePage() }

                while let event = try await group.next() {
                    switch event {
                    case .pageAnalyzed(let offset, let work, let queued):
                        works[offset] = work
                        analyzedPages += 1
                        totalParagraphs += queued.count
                        enqueuePage()

                        for item in queued {
                            group.addTask {
                                let translated = try await coordinator.translate(
                                    key: item.key,
                                    segments: item.segments,
                                    using: translate
                                )
                                let localized: Translated? = translated.map {
                                    Translated(
                                        pieces: $0.pieces,
                                        formulas: $0.isFallback ? [] : item.formulas,
                                        isFallback: $0.isFallback
                                    )
                                }
                                return .paragraphTranslated(
                                    pageOffset: item.pageOffset,
                                    paragraphIndex: item.paragraphIndex,
                                    translated: localized
                                )
                            }
                        }

                        if completedParagraphs == 0 {
                            progress(0.1 * Double(analyzedPages) / Double(max(pageCount, 1)), PDFStage.layout)
                        }

                    case .paragraphTranslated(let pageOffset, let paragraphIndex, let translated):
                        if let translated {
                            works[pageOffset]?.pieces[paragraphIndex] = translated
                            if translated.isFallback { formulaFallbacks += 1 }
                        } else {
                            unchanged += 1
                        }
                        completedParagraphs += 1
                        // Estimate total paragraphs smoothly while later pages are still analyzing.
                        let estimatedTotal: Int
                        if analyzedPages < pageCount {
                            let avg = Double(max(totalParagraphs, 1)) / Double(max(analyzedPages, 1))
                            estimatedTotal = max(totalParagraphs, Int((avg * Double(pageCount)).rounded(.up)))
                        } else {
                            estimatedTotal = max(totalParagraphs, 1)
                        }
                        let fraction = min(0.89, 0.1 + 0.8 * Double(completedParagraphs) / Double(estimatedTotal))
                        progress(fraction, PDFStage.translating)
                    }
                }
            }
        } catch {
            await coordinator.cancelAll()
            throw error
        }

        return PipelinedResult(
            pages: works.compactMap { $0 },
            totalParagraphs: totalParagraphs,
            formulaFallbacks: formulaFallbacks,
            unchanged: unchanged
        )
    }

    static func translateAll(jobs: [(Int, Int)], pages: [PageWork], concurrency: Int,
                             translate: @escaping Translate, done: @Sendable (Int) -> Void) async throws -> [Translated?] {
        // Group identical source paragraphs in first-appearance order so repeated
        // headings, headers, footers and boilerplate are translated once.
        var keyToGroup: [TranslationKey: Int] = [:]
        var groups: [UniqueJobGroup] = []
        groups.reserveCapacity(jobs.count)
        for (position, (pageOffset, paragraphIndex)) in jobs.enumerated() {
            let segments = pages[pageOffset].paragraphs[paragraphIndex].segments
            let (source, formulas) = PDFFormulaPlaceholders.source(for: segments)
            let plainSource = formulas.isEmpty ? "" : PDFFormulaPlaceholders.plainSource(for: segments)
            let key = TranslationKey(source: source, plainSource: plainSource)
            if let existing = keyToGroup[key] {
                groups[existing] = UniqueJobGroup(
                    sampleSegments: groups[existing].sampleSegments,
                    occurrences: groups[existing].occurrences + [(position, formulas)]
                )
            } else {
                keyToGroup[key] = groups.count
                groups.append(UniqueJobGroup(sampleSegments: segments,
                                             occurrences: [(position, formulas)]))
            }
        }

        var results = [Translated?](repeating: nil, count: jobs.count)
        try await withThrowingTaskGroup(of: (Int, Translated?).self) { group in
            var next = 0
            var finished = 0
            func addNext() {
                guard next < groups.count else { return }
                let groupIndex = next
                let segments = groups[groupIndex].sampleSegments
                group.addTask { (groupIndex, try await translateParagraph(segments, translate: translate)) }
                next += 1
            }
            for _ in 0..<min(max(concurrency, 1), groups.count) { addNext() }
            while let (groupIndex, translated) = try await group.next() {
                let occurrences = groups[groupIndex].occurrences
                for (position, formulas) in occurrences {
                    if let translated {
                        results[position] = Translated(
                            pieces: translated.pieces,
                            formulas: translated.isFallback ? [] : formulas,
                            isFallback: translated.isFallback
                        )
                    } else {
                        results[position] = nil
                    }
                }
                finished += occurrences.count
                done(finished)
                addNext()
            }
        }
        return results
    }

    /// Nil when the model gave the paragraph back unchanged.
    static func translateParagraph(_ segments: [PDFTextSegment], translate: Translate) async throws -> Translated? {
        let (source, formulas) = PDFFormulaPlaceholders.source(for: segments)
        let translation = try await translate(source)
        if CodeLikeText.isUnchanged(source: source, translation: translation) { return nil }
        if let pieces = PDFFormulaPlaceholders.pieces(from: translation, formulaCount: formulas.count) {
            return Translated(pieces: pieces, formulas: formulas, isFallback: false)
        }
        // The model lost or repeated a formula token: translate the formulas as text instead.
        let plainSource = PDFFormulaPlaceholders.plainSource(for: segments)
        let plain = try await translate(plainSource)
        if CodeLikeText.isUnchanged(source: plainSource, translation: plain) { return nil }
        return Translated(pieces: [.text(plain)], formulas: [], isFallback: true)
    }

    // MARK: - Output

    static func compose(document: CGPDFDocument, background: CGPDFDocument, formulaSource: CGPDFDocument?,
                        pages: [Int: PageWork], to url: URL, dualOutput: URL?) throws {
        let info = documentInfo(of: document)
        guard let mono = CGContext(url as CFURL, mediaBox: nil, info) else { throw Failure.unreadable }
        defer { mono.closePDF() }
        let dual = try dualOutput.map { output -> CGContext in
            guard let context = CGContext(output as CFURL, mediaBox: nil, info) else { throw Failure.unreadable }
            return context
        }
        defer { dual?.closePDF() }

        // Draw each solved paragraph into both outputs, without re-opening and
        // decoding the mono PDF. Both contexts use source coordinates for text.
        let outputs = [mono, dual].compactMap { $0 }
        if let outline = document.outline {
            for context in outputs { CGPDFContextSetOutline(context, outline) }
        }
        let navigation = Navigation(document)
        for index in 0..<document.numberOfPages {
            try Task.checkCancellation()
            guard let original = document.page(at: index + 1),
                  let page = background.page(at: index + 1) else { throw Failure.unreadable }
            let view = PageView(original)
            let pane = CGRect(origin: .zero, size: view.size)
            beginPage(mono, size: view.size)
            if let dual {
                beginPage(dual, size: CGSize(width: 2 * pane.width, height: pane.height))
                dual.saveGState()
                // A drawing transform alone does not clip marks outside the crop box.
                dual.clip(to: pane)
                dual.concatenate(view.transform)
                dual.drawPDFPage(original)
                dual.restoreGState()
            }
            for context in outputs {
                context.saveGState()
                if context === dual {
                    context.translateBy(x: pane.width, y: 0)
                    context.clip(to: pane)
                }
                context.concatenate(view.transform)
                context.drawPDFPage(page)
            }
            if let work = pages[index] {
                drawTranslations(work, formulaPage: formulaSource?.page(at: index + 1), in: outputs)
            }
            for context in outputs {
                context.restoreGState()
                navigation.write(index, view: view, in: context, isSpread: context === dual)
                context.endPDFPage()
            }
        }
    }

    private static func beginPage(_ context: CGContext, size: CGSize) {
        var box = CGRect(origin: .zero, size: size)
        let info = [kCGPDFContextMediaBox as String: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
        context.beginPDFPage(info as CFDictionary)
    }

    /// Drawing a page drops annotations. Index destinations once and give the
    /// right half its own anchors so a citation stays on the reader's side.
    private struct Navigation {
        let links: [Int: [PDFLink]]
        var destinations: [Int: [(name: String, point: CGPoint)]] = [:]
        var names: [PDFLink.Target: String] = [:]

        init(_ document: CGPDFDocument) {
            links = PDFLinkReader.links(in: document)
            for link in links.values.joined() {
                guard case .page(let target, let point) = link.target, names[link.target] == nil else { continue }
                let name = "perspica-\(target)-\(destinations[target, default: []].count)"
                names[link.target] = name
                destinations[target, default: []].append((name, point))
            }
        }

        func write(_ index: Int, view: PageView, in context: CGContext, isSpread: Bool) {
            let pane = CGRect(origin: .zero, size: view.size)
            for destination in destinations[index] ?? [] {
                var point = destination.point.applying(view.transform)
                // An offset crop can put a destination outside the visible
                // page. Clamp both axes before shifting the right anchor.
                if isSpread {
                    point.x = min(max(point.x, 0), pane.width)
                    point.y = min(max(point.y, 0), pane.height)
                }
                context.addDestination(destination.name as CFString, at: point)
                if isSpread {
                    point.x += pane.width
                    context.addDestination("right-\(destination.name)" as CFString, at: point)
                }
            }
            for link in links[index] ?? [] {
                let transformed = link.rect.applying(view.transform)
                let rect = isSpread ? transformed.intersection(pane) : transformed
                guard !rect.isEmpty else { continue }
                switch link.target {
                case .url(let url):
                    context.setURL(url as CFURL, for: rect)
                    if isSpread { context.setURL(url as CFURL, for: rect.offsetBy(dx: pane.width, dy: 0)) }
                case .page:
                    guard let name = names[link.target] else { continue }
                    context.setDestination(name as CFString, for: rect)
                    if isSpread {
                        context.setDestination("right-\(name)" as CFString, for: rect.offsetBy(dx: pane.width, dy: 0))
                    }
                }
            }
        }
    }

    /// How a viewer shows a page: the crop box, rotated by /Rotate, placed at the origin.
    struct PageView {
        let size: CGSize
        let transform: CGAffineTransform

        init(_ page: CGPDFPage) {
            let crop = NativePDFTranslator.effectiveCropBox(of: page)
            let turned = page.rotationAngle % 180 != 0
            size = turned ? CGSize(width: crop.height, height: crop.width) : crop.size
            transform = page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                 rotate: 0, preserveAspectRatio: true)
        }
    }

    static func drawTranslations(_ work: PageWork, formulaPage: CGPDFPage?, in contexts: [CGContext]) {
        // Every inline formula on the page, at its place in the source.
        let formulaBoxes: [(bounds: CGRect, baseline: CGFloat)] = work.pieces.values.flatMap(\.formulas)
            .compactMap { segment in
                guard case .formula(_, let bounds, let baseline) = segment else { return nil }
                return (bounds, baseline)
            }
        let graphicBounds = work.page.graphics.map(\.bounds)
        for (index, paragraph) in work.paragraphs.enumerated() {
            guard let translated = work.pieces[index] else { continue }
            var inputPieces: [PDFTypesetInput.Piece] = []
            for piece in translated.pieces {
                switch piece {
                case .text(let text):
                    inputPieces.append(.text(text))
                case .formula(let number):
                    guard case .formula(_, let bounds, let baseline) = translated.formulas[number] else { continue }
                    inputPieces.append(.inline(id: number, size: bounds.size, descent: baseline - bounds.minY))
                }
            }
            let input = PDFTypesetInput(
                pieces: inputPieces,
                box: paragraph.bounds,
                maxBox: growthBox(for: index, in: work, graphicBounds: graphicBounds),
                fontSize: paragraph.fontSize,
                lineCount: paragraph.lineBounds.count,
                serif: paragraph.style.isSerif,
                bold: paragraph.style.isBold,
                alignment: alignment(of: paragraph, in: work.cropBox),
                color: dominantColor(of: paragraph, in: work.page),
                firstLineIndent: (paragraph.lineBounds.first?.minX ?? paragraph.bounds.minX) - paragraph.bounds.minX
            )
            let result = PDFTypesetter.draw(input, in: contexts)
            guard let formulaPage else { continue }
            for (number, placement) in result.inlinePlacements {
                guard number < translated.formulas.count,
                      case .formula(_, let bounds, let baseline) = translated.formulas[number] else { continue }
                // A tall formula's box (a ∑ with its limits) can reach over an inline
                // formula on the line above, which the formula copy still draws. That
                // part of the box is left out, or the neighbour would be drawn twice.
                // The overlap belongs to the formula whose baseline is nearer to it.
                let offset = CGPoint(x: placement.minX - bounds.minX, y: placement.minY - bounds.minY)
                let overlaps: [CGRect] = formulaBoxes.compactMap { other in
                    guard other.bounds != bounds else { return nil }
                    let overlap = other.bounds.insetBy(dx: -1, dy: -1).intersection(bounds)
                    guard !overlap.isNull, overlap.width > 0, overlap.height > 0,
                          abs(overlap.midY - other.baseline) < abs(overlap.midY - baseline) else { return nil }
                    return overlap
                }
                let neighbours = mergedRects(overlaps)
                for context in contexts {
                    context.saveGState()
                    context.addRect(placement)
                    for neighbour in neighbours {
                        context.addRect(neighbour.offsetBy(dx: offset.x, dy: offset.y))
                    }
                    context.clip(using: .evenOdd)
                    context.translateBy(x: offset.x, y: offset.y)
                    context.drawPDFPage(formulaPage)
                    context.restoreGState()
                }
            }
        }
    }

    /// Joins rectangles that overlap, so that an even-odd clip cuts each area out once.
    static func mergedRects(_ rects: [CGRect]) -> [CGRect] {
        var merged: [CGRect] = []
        for rect in rects {
            var current = rect
            var changed = true
            while changed {
                changed = false
                if let index = merged.firstIndex(where: { $0.intersects(current) }) {
                    current = current.union(merged.remove(at: index))
                    changed = true
                }
            }
            merged.append(current)
        }
        return merged
    }

    /// Title, author, subject and keywords of the source, for the output's document info.
    static func documentInfo(of document: CGPDFDocument) -> CFDictionary? {
        guard let info = document.info else { return nil }
        var result: [String: String] = [:]
        let keys: [(String, CFString)] = [("Title", kCGPDFContextTitle), ("Author", kCGPDFContextAuthor),
                                          ("Subject", kCGPDFContextSubject), ("Keywords", kCGPDFContextKeywords)]
        for (key, contextKey) in keys {
            var value: CGPDFStringRef?
            if CGPDFDictionaryGetString(info, key, &value), let value,
               let text = CGPDFStringCopyTextString(value) as String?, !text.isEmpty {
                result[contextKey as String] = text
            }
        }
        return result.isEmpty ? nil : result as CFDictionary
    }

    /// The most common glyph color, so a red notice stays red.
    static func dominantColor(of paragraph: PDFParagraph, in page: PDFPageContent) -> PDFColor {
        var counts: [PDFColor: Int] = [:]
        for index in paragraph.glyphIndices where page.glyphs.indices.contains(index) {
            counts[page.glyphs[index].color, default: 0] += 1
        }
        return counts.max { $0.value < $1.value }?.key ?? .black
    }

    /// The space a paragraph may grow into: down to the nearest thing below it
    /// that overlaps it horizontally, or to the bottom margin of the visible crop box.
    static func growthBox(for index: Int, in work: PageWork, graphicBounds: [CGRect]? = nil) -> CGRect {
        let box = work.paragraphs[index].bounds
        let margin = min(36, work.cropBox.height * 0.05)
        var floor = work.cropBox.minY + margin
        for (offset, paragraph) in work.paragraphs.enumerated() where offset != index {
            let other = paragraph.bounds
            if other.maxY <= box.minY + 0.5 && other.maxX > box.minX && other.minX < box.maxX {
                floor = max(floor, other.maxY + 1)
            }
        }
        let graphics = graphicBounds ?? work.page.graphics.map(\.bounds)
        for other in graphics where other.maxY <= box.minY + 0.5 && other.maxX > box.minX && other.minX < box.maxX {
            floor = max(floor, other.maxY + 1)
        }
        floor = min(floor, box.minY)
        return CGRect(x: box.minX, y: floor, width: box.width, height: box.maxY - floor)
    }

    static func alignment(of paragraph: PDFParagraph, in pageBox: CGRect) -> PDFTypesetInput.Alignment {
        if isCentered(paragraph, in: pageBox) { return .center }
        if isRightAligned(paragraph, in: pageBox) { return .right }
        return .natural
    }

    static func isCentered(_ paragraph: PDFParagraph, in pageBox: CGRect) -> Bool {
        guard paragraph.role == .heading || paragraph.role == .caption,
              !paragraph.lineBounds.isEmpty else { return false }
        if paragraph.lineBounds.count == 1 {
            return abs(paragraph.bounds.midX - pageBox.midX) < 6 && paragraph.bounds.width < pageBox.width * 0.7
        }
        return paragraph.bounds.width < pageBox.width * 0.85
            && paragraph.lineBounds.allSatisfy { abs($0.midX - pageBox.midX) < 6 }
    }

    static func isRightAligned(_ paragraph: PDFParagraph, in pageBox: CGRect) -> Bool {
        guard paragraph.lineBounds.count >= 2 else { return false }
        guard let minRight = paragraph.lineBounds.map(\.maxX).min(),
              let maxRight = paragraph.lineBounds.map(\.maxX).max(),
              let minLeft = paragraph.lineBounds.map(\.minX).min(),
              let maxLeft = paragraph.lineBounds.map(\.minX).max() else { return false }
        let rightAligned = (maxRight - minRight) <= 2.0
        let raggedLeft = (maxLeft - minLeft) > 1.5 * max(paragraph.fontSize, 1)
        return rightAligned && raggedLeft && paragraph.bounds.midX > pageBox.midX
    }
}
