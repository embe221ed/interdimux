import AppKit

enum PickerGeometry {
    static let rowHeight: CGFloat = 38
    static let directoryBarHeight: CGFloat = 40
    static let maximumRows = 17
    // Search header and divider, list insets, footer divider and footer.
    private static let fixedHeight: CGFloat = 67 + 1 + 16 + 1 + 40
    static let searchSize = NSSize(width: 1020, height: fixedHeight + CGFloat(maximumRows) * rowHeight)

    // Anchor the search field. Only the bottom edge follows the result count.
    // Preview has its own wider frame so it doesn't steal the result column.
    static func panelFrame(in visible: NSRect, rows: Int = maximumRows, preview: Bool = false,
                           directory: Bool = false) -> NSRect {
        let width = max(0, min(preview ? 1352 : searchSize.width, visible.width - 48))
        let maximum = max(0, min(searchSize.height + directoryBarHeight, visible.height - 60))
        // Keep enough room for the empty-state message without growing the
        // panel when the final match disappears.
        let target = fixedHeight + rowHeight * CGFloat(min(maximumRows, max(3, rows)))
            + (directory ? directoryBarHeight : 0)
        let height = preview ? maximum : min(target, maximum)
        let top = min(visible.maxY - min(30, visible.height / 2),
                      visible.midY + maximum / 2 + min(42, visible.height * 0.045))
        return NSRect(x: visible.midX - width / 2, y: top - height, width: width, height: height)
    }

    static func contentFrames(in bounds: NSRect, preview: Bool) -> (list: NSRect, preview: NSRect) {
        let width = max(0, bounds.width)
        let height = max(0, bounds.height)
        guard preview else {
            return (NSRect(x: 0, y: 0, width: width, height: height), .zero)
        }
        let previewWidth = min(min(400, max(280, width * 0.36)), max(0, width - 321))
        let listWidth = max(0, width - previewWidth)
        return (NSRect(x: 0, y: 0, width: listWidth, height: height),
                NSRect(x: listWidth, y: 0, width: previewWidth, height: height))
    }

    struct RowFrames {
        let symbol: NSRect
        let title: NSRect
        let path: NSRect
        let kind: NSRect
    }

    static func rowFrames(width: CGFloat, depth: Int, project: Bool = false,
                          badge: Bool = false, remoteRoot: Bool = false) -> RowFrames {
        let width = max(0, width)
        let right = max(0, width - (width < 600 ? 20 : 26))
        let center = 34 + CGFloat(max(0, depth)) * 22
        let textLeft = center + 17
        // Only state changes need an accessory. Do not reserve a type or
        // keyboard column on every row. Align trailing path suffixes.
        let badgeWidth: CGFloat = badge ? 76 : 0
        let pathRight = right - badgeWidth
        let deepestTextLeft: CGFloat = project || remoteRoot ? textLeft : 95
        let gap: CGFloat = width < 600 ? 12 : 20
        var pathWidth = max(0, min(340, width * 0.36, pathRight - gap - deepestTextLeft - 164))
        if remoteRoot {
            // Even in split view the origin can't disappear behind a long title.
            pathWidth = min(210, max(pathWidth, min(90, pathRight - gap - textLeft - 64)))
        } else if pathWidth < (project ? 96 : 150) || (!project && badge && width < 600) {
            pathWidth = 0
        }
        let pathLeft = pathRight - pathWidth
        let titleRight = pathWidth > 0 ? pathLeft - gap : pathRight
        func bounded(_ rect: NSRect) -> NSRect {
            let clipped = rect.intersection(NSRect(x: 0, y: 0, width: width, height: 38))
            return clipped.isNull ? .zero : clipped
        }
        return RowFrames(
            symbol: bounded(NSRect(x: center - 9, y: 10, width: 18, height: 18)),
            title: bounded(NSRect(x: textLeft, y: 9, width: max(0, titleRight - textLeft), height: 20)),
            path: bounded(NSRect(x: max(0, pathLeft), y: 10, width: pathWidth, height: 18)),
            kind: badge ? bounded(NSRect(x: right - 68, y: 8, width: 68, height: 22)) : .zero
        )
    }
}

private final class PreviewTextView: NSTextView {
    var onCancel: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() }
        else { super.keyDown(with: event) }
    }
}

final class PickerPreviewView: NSView {
    private let title = label("Select a target", size: 15, weight: .semibold)
    private let detail = label("Terminal output and project details", size: 10.5, color: Palette.secondary)
    private let spinner = NSProgressIndicator()
    private var isLoading = false
    private let scroll = NSScrollView()
    private let text = PreviewTextView(frame: .zero)
    var onCancel: (() -> Void)? {
        didSet { text.onCancel = onCancel }
    }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Palette.insetBackground.cgColor
        for view in [title, detail, spinner, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        detail.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        detail.lineBreakMode = .byTruncatingHead
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.drawsBackground = false
        text.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        text.textColor = Palette.text
        text.textContainerInset = NSSize(width: 16, height: 12)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.heightTracksTextView = false
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.setAccessibilityLabel("Preview text")
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshTheme() {
        layer?.backgroundColor = Palette.insetBackground.cgColor
        Palette.invalidate(view: self)
    }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 32)
        spinner.frame = NSRect(x: max(0, bounds.width - 32), y: 16, width: 16, height: 16)
        title.frame = NSRect(x: 16, y: 13, width: max(0, width - (isLoading ? 22 : 0)), height: 21)
        detail.frame = NSRect(x: 16, y: 38, width: width, height: 15)
        scroll.frame = NSRect(x: 1, y: 66, width: max(0, bounds.width - 1), height: max(0, bounds.height - 66))
        let contentWidth = max(0, scroll.contentSize.width)
        text.setFrameSize(NSSize(width: contentWidth, height: max(text.frame.height, scroll.contentSize.height)))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Palette.line.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
        NSRect(x: 16, y: 65, width: max(0, bounds.width - 32), height: 1).fill()
    }

    func show(title: String, detail: String, text value: String, loading: Bool) {
        if self.title.stringValue != title {
            self.title.stringValue = title
            self.title.toolTip = title
            text.setAccessibilityLabel("Preview of \(title)")
        }
        if self.detail.stringValue != detail {
            self.detail.stringValue = detail
            self.detail.toolTip = detail
        }
        let output = loading && value.isEmpty ? "Loading preview…" : value
        if text.string != output {
            text.string = output
            text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        if isLoading != loading {
            isLoading = loading
            text.textColor = loading ? Palette.secondary : Palette.text
            needsLayout = true
            if loading { spinner.startAnimation(nil) }
            else { spinner.stopAnimation(nil) }
        }
    }
}
