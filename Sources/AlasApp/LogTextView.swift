import AppKit
import SwiftUI
import AlasCore

struct LogTerminalStats: Equatable, Sendable {
    var displayed: Int = 0
    var ring: Int = 0
    var dropped: Int = 0
}

/// `NSTextView` subclass that reports clicks as character indices so the
/// coordinator can detect clicks on `log/error/<ts>` paths.
final class AlasTextView: NSTextView {
    var onClick: (@MainActor (Int) -> Bool)?

    override func mouseDown(with event: NSEvent) {
        if let onClick,
           let layoutManager,
           let textContainer,
           let storage = textStorage,
           storage.length > 0 {
            let point = convert(event.locationInWindow, from: nil)
            let origin = textContainerOrigin
            let containerPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
            var fraction: CGFloat = 0
            let glyphIndex = layoutManager.glyphIndex(
                for: containerPoint,
                in: textContainer,
                fractionOfDistanceThroughGlyph: &fraction
            )
            if glyphIndex < layoutManager.numberOfGlyphs {
                let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
                if charIndex < storage.length, onClick(charIndex) {
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }
}

/// Incremental `NSTextView` log terminal:
/// - 50ms timer drains `LogStore.pending` and appends attributed ANSI text
/// - bounded by the ring buffer capacity (10,000 lines) with prefix trimming
/// - temporary-attribute search highlights in UTF-16 ranges
/// - click on an error path reveals the `log/error/<ts>` directory
struct LogTextView: NSViewRepresentable {
    let store: LogStore
    let filter: LogLevelFilter
    let paused: Bool
    let stickToBottom: Bool
    let searchQuery: String
    let activeMatchIndex: Int
    let clearToken: Int
    var isDarkSurface: Bool = false
    @Binding var matchCount: Int
    @Binding var stats: LogTerminalStats
    let onRevealErrorDir: @MainActor (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 800, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        container.lineFragmentPadding = 4
        layoutManager.addTextContainer(container)

        let textView = AlasTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 100), textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.font = context.coordinator.baseFont
        textView.textColor = isDarkSurface ? NSColor.white.withAlphaComponent(0.92) : .labelColor

        scrollView.documentView = textView
        context.coordinator.attach(textView: textView)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.prepareForStoreSwitch(to: store)
        coordinator.matchCountBinding = $matchCount
        coordinator.statsBinding = $stats
        coordinator.config = TerminalConfig(
            filter: filter,
            paused: paused,
            stickToBottom: stickToBottom,
            searchQuery: searchQuery,
            activeMatchIndex: activeMatchIndex,
            clearToken: clearToken,
            isDarkSurface: isDarkSurface,
            onRevealErrorDir: onRevealErrorDir
        )
        coordinator.applyConfig()
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        private(set) var store: LogStore
        var config = TerminalConfig()
        var matchCountBinding: Binding<Int>?
        var statsBinding: Binding<LogTerminalStats>?

        private weak var textView: AlasTextView?
        private var timer: Timer?
        private var didInitialRebuild = false
        private var displayedLines: [LogLine] = []
        private var lineRanges: [NSRange] = []
        private var matches: [LogSearchMatch] = []

        let baseFont: NSFont
        private let boldFont: NSFont
        private let italicFont: NSFont
        private let boldItalicFont: NSFont

        init(store: LogStore) {
            self.store = store
            let base = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            let manager = NSFontManager.shared
            self.baseFont = base
            self.boldFont = manager.convert(base, toHaveTrait: .boldFontMask)
            self.italicFont = manager.convert(base, toHaveTrait: .italicFontMask)
            self.boldItalicFont = manager.convert(manager.convert(base, toHaveTrait: .boldFontMask), toHaveTrait: .italicFontMask)
            super.init()
        }

        // MARK: Lifecycle

        func prepareForStoreSwitch(to newStore: LogStore) {
            guard newStore !== store else { return }
            store = newStore
            _ = newStore.drainPending()
            didInitialRebuild = false
            matches = []
        }

        func attach(textView: AlasTextView) {
            self.textView = textView
            textView.onClick = { [weak self] index in
                self?.handleClick(at: index) ?? false
            }
            let newTimer = Timer(
                timeInterval: 0.05,
                target: self,
                selector: #selector(timerFired(_:)),
                userInfo: nil,
                repeats: true
            )
            RunLoop.main.add(newTimer, forMode: .common)
            timer = newTimer
            applyConfig()
        }

        func detach() {
            timer?.invalidate()
            timer = nil
            textView?.onClick = nil
        }

        @objc private func timerFired(_ timer: Timer) {
            flush()
        }

        // MARK: Config transitions

        func applyConfig() {
            guard textView != nil else { return }
            let previous = appliedConfig
            appliedConfig = config
            if !didInitialRebuild || config.filter != previous.filter || config.clearToken != previous.clearToken
                || config.isDarkSurface != previous.isDarkSurface
                || (previous.paused && !config.paused) {
                didInitialRebuild = true
                textView?.textColor = defaultForegroundColor
                rebuild()
                return
            }
            if config.searchQuery != previous.searchQuery {
                recomputeMatches(scrollToActive: true)
            } else if config.activeMatchIndex != previous.activeMatchIndex {
                applyHighlights(scrollToActive: true)
            }
            if config.stickToBottom && !previous.stickToBottom {
                scrollToBottom()
            }
            if config.paused != previous.paused {
                publishStats()
            }
        }

        private var appliedConfig = TerminalConfig()

        // MARK: Flush (50ms batching)

        private func flush() {
            guard let textView, let storage = textView.textStorage else { return }
            if config.paused {
                _ = store.drainPending()
                publishStats()
                return
            }
            let lines = store.drainPending()
            guard !lines.isEmpty else { return }

            let capacity = store.ring.capacity
            let overflow = max(0, displayedLines.count + lines.count - capacity)

            storage.beginEditing()
            for line in lines {
                let attributed = rendered(line)
                let start = storage.length
                storage.append(attributed)
                lineRanges.append(NSRange(location: start, length: attributed.length))
                displayedLines.append(line)
            }
            if overflow > 0, overflow <= lineRanges.count {
                let lastRemoved = lineRanges[overflow - 1]
                let cutLength = lastRemoved.location + lastRemoved.length
                storage.deleteCharacters(in: NSRange(location: 0, length: cutLength))
                lineRanges.removeFirst(overflow)
                displayedLines.removeFirst(overflow)
                for index in lineRanges.indices {
                    lineRanges[index].location -= cutLength
                }
            }
            storage.endEditing()

            if !config.searchQuery.isEmpty {
                recomputeMatches(scrollToActive: false)
            }
            if config.stickToBottom {
                scrollToBottom()
            }
            publishStats()
        }

        private func rebuild() {
            guard let textView, let storage = textView.textStorage else { return }
            let snapshot = store.snapshot(config.filter)
            // Drop queued lines already represented in the snapshot.
            _ = store.drainPending()

            displayedLines = snapshot
            lineRanges.removeAll(keepingCapacity: true)

            storage.beginEditing()
            storage.setAttributedString(NSAttributedString())
            var offset = 0
            for line in snapshot {
                let attributed = rendered(line)
                storage.append(attributed)
                lineRanges.append(NSRange(location: offset, length: attributed.length))
                offset += attributed.length
            }
            storage.endEditing()

            recomputeMatches(scrollToActive: false)
            if config.stickToBottom {
                scrollToBottom()
            }
            publishStats()
        }

        // MARK: Rendering

        private func font(bold: Bool, italic: Bool) -> NSFont {
            switch (bold, italic) {
            case (false, false): return baseFont
            case (true, false): return boldFont
            case (false, true): return italicFont
            case (true, true): return boldItalicFont
            }
        }

        private func nsColor(_ color: ANSIColor) -> NSColor {
            NSColor(
                srgbRed: CGFloat(color.red) / 255.0,
                green: CGFloat(color.green) / 255.0,
                blue: CGFloat(color.blue) / 255.0,
                alpha: 1.0
            )
        }

        private var defaultForegroundColor: NSColor {
            config.isDarkSurface
                ? NSColor(srgbRed: 0.92, green: 0.94, blue: 0.97, alpha: 1.0)
                : NSColor(srgbRed: 0.11, green: 0.13, blue: 0.17, alpha: 1.0)
        }

        private var defaultBackgroundColor: NSColor {
            config.isDarkSurface
                ? NSColor(srgbRed: 0.085, green: 0.095, blue: 0.115, alpha: 1.0)
                : NSColor(srgbRed: 0.985, green: 0.988, blue: 0.995, alpha: 1.0)
        }

        private func attributes(for style: ANSIStyle) -> [NSAttributedString.Key: Any] {
            var attrs: [NSAttributedString.Key: Any] = [:]
            attrs[.font] = font(bold: style.bold, italic: style.italic)
            var foreground = style.foreground.map { nsColor($0) } ?? defaultForegroundColor
            var background = style.background.map { nsColor($0) }
            if style.inverse {
                let swappedForeground = background ?? defaultBackgroundColor
                let swappedBackground = foreground
                foreground = swappedForeground
                background = swappedBackground
            }
            if style.dim {
                foreground = foreground.withAlphaComponent(0.6)
            }
            attrs[.foregroundColor] = foreground
            if let background {
                attrs[.backgroundColor] = background
            }
            if style.underline {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if style.strikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            return attrs
        }

        private func rendered(_ line: LogLine) -> NSAttributedString {
            let result = NSMutableAttributedString()
            for span in line.spans {
                guard !span.text.isEmpty else { continue }
                result.append(NSAttributedString(
                    string: span.text,
                    attributes: attributes(for: span.style)
                ))
            }
            result.append(NSAttributedString(
                string: "\n",
                attributes: [.font: baseFont, .foregroundColor: defaultForegroundColor]
            ))
            return result
        }

        // MARK: Scrolling

        private func scrollToBottom() {
            guard let textView, let storage = textView.textStorage, storage.length > 0 else { return }
            textView.scrollRangeToVisible(NSRange(location: storage.length - 1, length: 0))
        }

        // MARK: Search

        private func recomputeMatches(scrollToActive: Bool) {
            let query = config.searchQuery
            if query.isEmpty {
                matches = []
            } else {
                matches = LogSearch.matches(in: displayedLines, query: query, limit: 2000)
            }
            publishMatchCount()
            applyHighlights(scrollToActive: scrollToActive)
        }

        private func applyHighlights(scrollToActive: Bool) {
            guard let textView, let layoutManager = textView.layoutManager, let storage = textView.textStorage else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
            guard !config.searchQuery.isEmpty, !matches.isEmpty else { return }

            let clampedActive = min(max(0, config.activeMatchIndex), matches.count - 1)
            for (index, match) in matches.enumerated() {
                guard let lineRange = range(forLineAt: match.lineIndex) else { continue }
                let absolute = NSRange(
                    location: lineRange.location + match.range.location,
                    length: match.range.length
                )
                guard absolute.location >= 0, NSMaxRange(absolute) <= storage.length, absolute.length > 0 else { continue }
                let color: NSColor = index == clampedActive
                    ? NSColor.systemOrange.withAlphaComponent(0.65)
                    : NSColor.systemYellow.withAlphaComponent(0.35)
                layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: absolute)
            }

            if scrollToActive, let match = matches[safe: clampedActive], let lineRange = range(forLineAt: match.lineIndex) {
                let absolute = NSRange(location: lineRange.location + match.range.location, length: match.range.length)
                if absolute.location >= 0, NSMaxRange(absolute) <= storage.length {
                    textView.scrollRangeToVisible(absolute)
                }
            }
        }

        // MARK: Click handling

        private func handleClick(at characterIndex: Int) -> Bool {
            guard let ordinal = lineOrdinal(forCharacterIndex: characterIndex),
                  let line = displayedLines[safe: ordinal],
                  let lineRange = lineRanges[safe: ordinal],
                  let errorDir = line.errorDir else {
                return false
            }
            let plain = line.plainText as NSString
            let offsetInLine = characterIndex - lineRange.location
            if let tokenRange = Self.errorTokenRange(in: plain, errorDir: errorDir) {
                if offsetInLine >= tokenRange.location, offsetInLine < NSMaxRange(tokenRange) {
                    config.onRevealErrorDir?(errorDir)
                    return true
                }
                return false
            }
            config.onRevealErrorDir?(errorDir)
            return true
        }

        private static func errorTokenRange(in plain: NSString, errorDir: String) -> NSRange? {
            let candidates = [errorDir, "log/error/"]
            for candidate in candidates where !candidate.isEmpty {
                let found = plain.range(of: candidate)
                if found.location != NSNotFound {
                    let allowed = CharacterSet(charactersIn: "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
                    var start = found.location
                    var end = NSMaxRange(found)
                    while start > 0,
                          let scalar = UnicodeScalar(plain.character(at: start - 1)),
                          allowed.contains(scalar) {
                        start -= 1
                    }
                    while end < plain.length,
                          let scalar = UnicodeScalar(plain.character(at: end)),
                          allowed.contains(scalar) {
                        end += 1
                    }
                    return NSRange(location: start, length: end - start)
                }
            }
            return nil
        }

        private func lineOrdinal(forCharacterIndex characterIndex: Int) -> Int? {
            guard !lineRanges.isEmpty else { return nil }
            var low = 0
            var high = lineRanges.count - 1
            var answer = 0
            while low <= high {
                let mid = (low + high) / 2
                if lineRanges[mid].location <= characterIndex {
                    answer = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            return answer
        }

        private func range(forLineAt index: Int) -> NSRange? {
            guard index >= 0, index < lineRanges.count else { return nil }
            return lineRanges[index]
        }

        // MARK: Publishing

        private func publishMatchCount() {
            let count = matches.count
            guard let binding = matchCountBinding else { return }
            Task { @MainActor in
                if binding.wrappedValue != count {
                    binding.wrappedValue = count
                }
            }
        }

        private func publishStats() {
            guard let binding = statsBinding else { return }
            let value = LogTerminalStats(
                displayed: displayedLines.count,
                ring: store.count,
                dropped: store.droppedCount
            )
            Task { @MainActor in
                if binding.wrappedValue != value {
                    binding.wrappedValue = value
                }
            }
        }
    }
}

struct TerminalConfig: Equatable {
    var filter: LogLevelFilter = .all
    var paused: Bool = false
    var stickToBottom: Bool = true
    var searchQuery: String = ""
    var activeMatchIndex: Int = 0
    var clearToken: Int = 0
    var isDarkSurface: Bool = false
    var onRevealErrorDir: (@MainActor (String) -> Void)?

    static func == (lhs: TerminalConfig, rhs: TerminalConfig) -> Bool {
        lhs.filter == rhs.filter
            && lhs.paused == rhs.paused
            && lhs.stickToBottom == rhs.stickToBottom
            && lhs.searchQuery == rhs.searchQuery
            && lhs.activeMatchIndex == rhs.activeMatchIndex
            && lhs.clearToken == rhs.clearToken
            && lhs.isDarkSurface == rhs.isDarkSurface
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard index >= 0, index < count else { return nil }
        return self[index]
    }
}
