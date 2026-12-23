import SwiftUI
import UIKit

/// Renders a single paginated page using a zero-inset UITextView whose attributed layout mirrors
/// CoreText pagination 1-to-1, applying live sentence + word highlights and gesture hit-testing.
struct HighlightedPageView: UIViewRepresentable {
    let page: BookPage
    let settings: ReaderSettings
    let palette: ThemePalette
    let activeSentenceRange: TextRange?
    let activeWordRange: TextRange?

    let onTapPreviousPage: () -> Void
    let onTapNextPage: () -> Void
    let onTapToggleChrome: () -> Void
    let onSelectSentence: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    /// Critical: without this, SwiftUI sizes the UITextView by its intrinsic
    /// content size. With scrolling disabled that is the longest unwrapped
    /// paragraph, so the view becomes far wider than the screen, gets
    /// centered by the TabView, and text is clipped off both edges with no
    /// line wrapping at all. Always accept the proposed page size so
    /// TextKit wraps text to the paginated width.
    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UITextView,
        context: Context
    ) -> CGSize? {
        CGSize(
            width: proposal.width ?? uiView.bounds.width,
            height: proposal.height ?? uiView.bounds.height
        )
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.clipsToBounds = true

        // Double-tap any sentence to jump audiobook playback directly to it
        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        textView.addGestureRecognizer(doubleTap)

        // Single-tap left/right edges to turn pages, center to toggle Liquid Glass chrome
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        textView.addGestureRecognizer(singleTap)

        // Long-press any sentence as an alternate gentle jump-to-sentence gesture
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.42
        textView.addGestureRecognizer(longPress)

        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self

        let attributed = BookPaginator.makeAttributedString(
            text: page.text,
            paragraphSpans: page.paragraphSpans,
            settings: settings,
            palette: palette
        )

        let totalLength = attributed.length

        if let sentenceRange = activeSentenceRange {
            let clamped = clampRange(sentenceRange.nsRange, maxLength: totalLength)
            if clamped.length > 0 {
                attributed.addAttribute(
                    .backgroundColor,
                    value: palette.sentenceHighlight,
                    range: clamped
                )
            }
        }

        if settings.highlightGranularity == .wordAndSentence,
           let wordRange = activeWordRange {
            let clamped = clampRange(wordRange.nsRange, maxLength: totalLength)
            if clamped.length > 0 {
                attributed.addAttributes([
                    .backgroundColor: palette.wordHighlight,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: palette.wordUnderline
                ], range: clamped)
            }
        }

        textView.attributedText = attributed
    }

    private func clampRange(_ range: NSRange, maxLength: Int) -> NSRange {
        guard maxLength > 0, range.location >= 0, range.location < maxLength else {
            return NSRange(location: 0, length: 0)
        }
        let len = min(range.length, maxLength - range.location)
        return NSRange(location: range.location, length: max(0, len))
    }

    // MARK: - Gesture Coordinator

    final class Coordinator: NSObject {
        var parent: HighlightedPageView

        init(parent: HighlightedPageView) {
            self.parent = parent
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let location = gesture.location(in: view)
            let width = max(1, view.bounds.width)
            let normalizedX = location.x / width

            if normalizedX < 0.20 {
                parent.onTapPreviousPage()
            } else if normalizedX > 0.80 {
                parent.onTapNextPage()
            } else {
                parent.onTapToggleChrome()
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView = gesture.view as? UITextView else { return }
            triggerSentenceSeek(at: gesture.location(in: textView), in: textView)
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began,
                  let textView = gesture.view as? UITextView else { return }
            triggerSentenceSeek(at: gesture.location(in: textView), in: textView)
        }

        private func triggerSentenceSeek(at point: CGPoint, in textView: UITextView) {
            guard let charOffset = characterOffset(at: point, in: textView) else { return }
            let sentences = parent.page.sentences
            guard !sentences.isEmpty else { return }

            if let exactIndex = sentences.firstIndex(where: { $0.range.contains(charOffset) }) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onSelectSentence(exactIndex)
                return
            }

            // Nearest sentence fallback if tap lands on inter-sentence whitespace
            if let nearest = sentences.enumerated().min(by: { lhs, rhs in
                distance(from: charOffset, to: lhs.element.range) < distance(from: charOffset, to: rhs.element.range)
            }) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onSelectSentence(nearest.offset)
            }
        }

        private func characterOffset(at point: CGPoint, in textView: UITextView) -> Int? {
            guard let position = textView.closestPosition(to: point) else { return nil }
            let offset = textView.offset(from: textView.beginningOfDocument, to: position)
            return offset >= 0 ? offset : nil
        }

        private func distance(from offset: Int, to range: TextRange) -> Int {
            if offset < range.location { return range.location - offset }
            if offset >= range.endLocation { return offset - range.endLocation }
            return 0
        }
    }
}
