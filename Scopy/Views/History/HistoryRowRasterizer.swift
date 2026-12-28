import AppKit
import CoreText
import IOSurface
import ScopyKit
import SwiftUI

/// Everything that affects one passive row's pixels. The selection highlight is a separate
/// layer, so moving the selection never redraws text.
struct HistoryRowContent: Equatable, Sendable {
    let title: String
    let metadata: String
    /// The relative time, or the quick slot while ⌘ is held.
    let trailing: String
    let isPinned: Bool
    let iconBundleID: String?
    /// Replaces the metadata line of a search result.
    let evidence: Evidence?
    /// What an image or file row shows between the app icon and its text.
    let media: Media?

    enum Media: Equatable, Sendable {
        /// `nil` until the thumbnail is loaded.
        case image(Thumbnail?, height: CGFloat)
        case fileThumbnail(Thumbnail?, kind: FilePreviewKind, height: CGFloat)
        case file(height: CGFloat)
    }

    /// The image is shared with SwiftUI and the thumbnail cache, so only the main thread may ask
    /// it anything. Rows are laid out on the background queue with the size read here.
    struct Thumbnail: Equatable, Sendable {
        @MainActor let image: NSImage
        let size: CGSize
        private let id: ObjectIdentifier

        @MainActor init(_ image: NSImage) {
            self.image = image
            size = image.size
            id = ObjectIdentifier(image)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    /// The inputs of `SearchMatchPresentation`, which is consulted when the row is drawn.
    struct Evidence: Equatable, Sendable {
        let context: SearchMatchContext
        let itemType: ClipboardItemType
        let metadataPrefix: String?

        @MainActor var text: AttributedString {
            SearchMatchPresentation.attributedText(context: context, itemType: itemType, metadataPrefix: metadataPrefix)
        }
    }

    /// - Parameter thumbnail: The loaded thumbnail of an image or file row, if there is one yet.
    @MainActor init(
        item: ClipboardItemDTO, descriptor: HistoryItemRowDescriptor, trailing: String,
        evidence: SearchMatchContext? = nil, thumbnail: NSImage? = nil
    ) {
        title = descriptor.titleText
        metadata = descriptor.metadataText
        self.trailing = trailing
        isPinned = item.isPinned
        iconBundleID = descriptor.appIconBundleID
        self.evidence = evidence.map {
            Evidence(context: $0, itemType: item.type, metadataPrefix: descriptor.searchMetadataPrefix)
        }
        let thumbnail = thumbnail.map(Thumbnail.init)
        media = switch item.type {
        case .image where descriptor.showThumbnails: .image(thumbnail, height: descriptor.thumbnailHeight)
        case .file where descriptor.canShowFileThumbnail:
            .fileThumbnail(thumbnail, kind: descriptor.filePreviewKind ?? .other, height: descriptor.thumbnailHeight)
        case .file: .file(height: descriptor.thumbnailHeight)
        default: nil
        }
    }

    /// Whether the canvas has a drawing for this kind of row. The others keep their SwiftUI row.
    @MainActor static func draws(_ item: ClipboardItemDTO, descriptor: HistoryItemRowDescriptor, thumbnail: NSImage?) -> Bool {
        switch item.type {
        case .image:
            // A thumbnail this narrow never competes with the text for space.
            return descriptor.showThumbnails && (thumbnail.map { $0.size.width <= 3 * $0.size.height } ?? true)
        case .file:
            // A loaded video thumbnail carries a play badge with a shadow.
            return !(descriptor.canShowFileThumbnail && descriptor.filePreviewKind == .video && thumbnail != nil)
        default:
            return true
        }
    }

    @MainActor var secondLine: AttributedString { evidence?.text ?? AttributedString(metadata) }

    /// `String` equality ignores normalization, but composed and decomposed text can draw differently.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isPinned == rhs.isPinned && lhs.iconBundleID == rhs.iconBundleID && lhs.trailing == rhs.trailing &&
            lhs.title.utf8.elementsEqual(rhs.title.utf8) && lhs.metadata.utf8.elementsEqual(rhs.metadata.utf8) &&
            lhs.evidence == rhs.evidence && lhs.media == rhs.media
    }
}

/// Resolved for one appearance, size and display. Immutable, so any thread may read it.
struct HistoryRowStyle: @unchecked Sendable {
    let rowSize: CGSize
    let scale: CGFloat
    let colorSpace: CGColorSpace
    let text = NSColor.labelColor.cgColor
    let secondary = NSColor.secondaryLabelColor.cgColor
    let selection = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.25).cgColor
    let border = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.4).cgColor
    let match = NSColor.findHighlightColor.cgColor
    let pin = NSColor.systemOrange.cgColor
    let accent = NSColor.controlAccentColor.cgColor
    let pinSize: CGSize
    let title = HistoryRowTextLine(font: .systemFont(ofSize: ScopyTypography.Size.body))
    let caption = HistoryRowTextLine(font: .systemFont(ofSize: ScopyTypography.Size.caption))
    let mono = HistoryRowTextLine(
        font: .monospacedSystemFont(ofSize: ScopyTypography.Size.caption, weight: .regular)
    )

    init(rowSize: CGSize, scale: CGFloat, colorSpace: CGColorSpace) {
        self.rowSize = rowSize
        self.scale = scale
        self.colorSpace = colorSpace
        let symbol = NSImage.symbol(ScopyIcons.pin, size: ScopySize.Icon.pin)
        pinSize = CGSize(width: ceil((symbol?.alignmentRect.width ?? 0) * scale) / scale, height: symbol?.size.height ?? 0)
    }

    /// `HistoryItemView`'s floating padding plus the list's outer inset and trailing gutter.
    var card: CGRect {
        let inset = 2 * ScopySpacing.md
        return CGRect(x: inset, y: 0, width: rowSize.width - 2 * inset - ScopySize.Stroke.normal, height: rowSize.height)
    }
    /// The label's box, which is also the extent of a row's surface.
    var content: CGRect { card.insetBy(dx: ScopySpacing.md, dy: 0) }

    /// SwiftUI places every layer on a device pixel.
    func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
    func snapUp(_ value: CGFloat) -> CGFloat { ceil(value * scale - 0.001) / scale }

    struct Layout {
        /// An image row has no title.
        var title: CGRect?
        var second: CGRect
        var icon: CGFloat
        var pin: CGFloat
        var media: CGRect?
    }

    /// Positions relative to `content`, given the trailing text's width.
    func layout(_ row: HistoryRowContent, trailingWidth: CGFloat) -> Layout {
        let icon = row.isPinned ? ScopySize.Width.pinIndicator + ScopySpacing.sm : 0
        let x = icon + ScopySize.Icon.listApp + ScopySpacing.sm
        let trailingX = content.width - trailingWidth
        let pin = row.isPinned ? trailingX - ScopySpacing.sm - pinSize.width : trailingX
        let end = pin - ScopySpacing.md - 2 * ScopySpacing.sm
        var result = Layout(second: .zero, icon: icon, pin: pin)
        var textX = x, secondInset = ScopySpacing.md
        switch row.media {
        case .image(let image, let height):
            let width = image.map { $0.size.height > 0 ? height * $0.size.width / $0.size.height : height } ?? height
            let box = CGRect(x: x + ScopySpacing.xs, y: snap((rowSize.height - height) / 2), width: width, height: height)
            result.media = box
            let left = snap(box.maxX + ScopySpacing.md)
            result.second = CGRect(x: left, y: snap((rowSize.height - caption.height) / 2), width: max(0, end - left), height: caption.height)
            return result
        case .fileThumbnail(_, _, let height), .file(let height):
            var box = CGRect(x: x, y: snap((rowSize.height - height) / 2), width: height, height: height)
            if case .fileThumbnail = row.media { box.origin.x += ScopySpacing.xs }
            result.media = box
            textX = box.maxX + ScopySpacing.sm
            secondInset = 0
        case nil:
            break
        }
        let top = snap((rowSize.height - title.height - ScopySpacing.xxs - caption.height) / 2)
        let titleBox = CGRect(x: textX, y: top, width: max(0, end - textX), height: title.height)
        result.title = titleBox
        result.second = CGRect(x: textX + secondInset, y: titleBox.maxY + ScopySpacing.xxs,
                               width: max(0, titleBox.width - secondInset), height: caption.height)
        return result
    }

    func makeContext(_ size: CGSize) -> CGContext? {
        let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
        guard width > 0, height > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        return context
    }
}

extension HistoryRowStyle {
    /// The selected row's fill and border, clipped to the row like its cell was.
    @MainActor func highlightBitmap() -> (context: CGContext, bounds: CGRect)? {
        // Room for the half of the border that lies outside the card.
        let bounds = card.insetBy(dx: -ScopySize.Stroke.normal, dy: 0)
        guard card.width > 0, let context = makeContext(bounds.size) else { return nil }
        let path = RoundedRectangle(cornerRadius: ScopySize.Corner.lg, style: .continuous)
            .path(in: card.offsetBy(dx: -bounds.minX, dy: 0)).cgPath
        context.addPath(path)
        context.setFillColor(selection)
        context.fillPath()
        context.addPath(path)
        context.setStrokeColor(border)
        context.setLineWidth(ScopySize.Stroke.medium)
        context.strokePath()
        return (context, bounds)
    }
}

/// Draws rows with CoreText exactly as the SwiftUI row label did. Each instance owns one scratch
/// bitmap and is confined to one thread.
final class HistoryRowRasterizer {
    struct Input: @unchecked Sendable {
        let content: HistoryRowContent
        /// The styled second line of a search result. Any other row shows its plain metadata.
        let evidence: AttributedString?
        let icon: CGImage?
        let pin: CGImage?
        /// The thumbnail, or the symbol that stands in for it at the display's resolution.
        let media: CGImage?
    }

    /// The boxes, in the bitmap, of the lines whose cut only SwiftUI knows.
    struct Undrawn {
        var title: CGRect?
        var second: CGRect?
    }

    private let style: HistoryRowStyle
    private let context: CGContext

    init?(style: HistoryRowStyle) {
        guard let context = style.makeContext(style.content.size) else { return nil }
        self.style = style
        self.context = context
        // The same glyph rendering as a layer-backed SwiftUI Text.
        context.setAllowsFontSmoothing(true)
        context.setShouldSmoothFonts(true)
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)
        context.setAllowsFontSubpixelQuantization(true)
        context.setShouldSubpixelQuantizeFonts(true)
    }

    /// Draws the row, except for the lines it returns.
    func draw(_ input: Input, into surface: IOSurface) -> Undrawn {
        defer { context.copy(CGRect(origin: .zero, size: style.content.size), scale: style.scale, to: surface) }
        let content = input.content
        let size = style.content.size
        context.clear(CGRect(origin: .zero, size: size))
        if content.isPinned {
            let bar = box(x: 0, width: ScopySize.Width.pinIndicator, height: ScopySize.Height.pinIndicator)
            context.setFillColor(style.border)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: bar.width / 2, cornerHeight: bar.width / 2, transform: nil))
            context.fillPath()
        }
        let trailing = style.mono.make(content.trailing)
        let trailingWidth = style.snapUp(CTLineGetTypographicBounds(trailing, nil, nil, nil))
        draw(trailing, style.mono, at: CGPoint(x: size.width - trailingWidth, y: style.snap((size.height - style.mono.height) / 2)),
             color: style.secondary)
        let layout = style.layout(content, trailingWidth: trailingWidth)
        let side = ScopySize.Icon.listApp
        if let icon = input.icon { context.draw(icon, in: box(x: layout.icon, width: side, height: side)) }
        if content.isPinned, let pin = input.pin {
            context.draw(pin, in: box(x: layout.pin, width: style.pinSize.width, height: style.pinSize.height))
        }
        if let media = input.media, let box = layout.media { draw(media, in: box, of: content.media) }
        let secondLine = input.evidence.map(HistoryRowTextLine.segments) ?? [.init(text: content.metadata)]
        return Undrawn(
            title: layout.title.flatMap { draw([.init(text: content.title)], style.title, in: $0, color: style.text) },
            second: draw(secondLine, style.caption, in: layout.second, color: style.secondary)
        )
    }

    private func draw(_ image: CGImage, in box: CGRect, of media: HistoryRowContent.Media?) {
        let frame = CGRect(x: box.minX, y: style.content.height - box.maxY, width: box.width, height: box.height)
        var target = frame
        switch media {
        case .fileThumbnail(.some, _, _):
            let fit = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * fit, height: CGFloat(image.height) * fit)
            target = CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        case .image(.some, _):
            break
        default:
            return context.draw(image, in: frame)
        }
        // Halves round towards the bottom of the screen, so the edges are snapped top-down.
        let height = style.content.height
        let left = style.snap(target.minX), top = style.snap(height - target.maxY), bottom = style.snap(height - target.minY)
        target = CGRect(x: left, y: height - bottom, width: style.snap(target.maxX) - left, height: bottom - top)
        // Core Animation blends neighboring pixels before it converts them to the display's colors.
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? style.colorSpace
        guard let scaled = image.resampled(width: Int((target.width * style.scale).rounded()),
                                           height: Int((target.height * style.scale).rounded()), in: space) else { return }
        // A layer, and so its rounded corners, also ends on a device pixel.
        let right = style.snap(frame.maxX), clip = CGRect(x: frame.minX, y: frame.minY, width: right - frame.minX, height: frame.height)
        context.saveGState()
        context.addPath(RoundedRectangle(cornerRadius: ScopySize.Corner.sm).path(in: clip).cgPath)
        context.clip()
        context.draw(scaled, in: target)
        context.restoreGState()
    }

    /// Has SwiftUI itself draw a line that was left out.
    @MainActor func draw(_ label: HistoryRowTextLabel, in box: CGRect, into surface: IOSurface) {
        // Glyphs may reach past the line box, but not into the other line.
        let area = box.insetBy(dx: -ScopySpacing.xs, dy: -ScopySpacing.xxs / 2)
        context.clear(area)
        let renderer = ImageRenderer(content: label)
        renderer.scale = style.scale
        renderer.proposedSize = ProposedViewSize(width: box.width, height: nil)
        renderer.render(rasterizationScale: style.scale) { [context] _, draw in
            context.saveGState()
            // SwiftUI draws translucent text through a layer of the size of the clip.
            context.clip(to: area)
            context.translateBy(x: box.minX, y: box.minY)
            draw(context)
            context.restoreGState()
        }
        context.copy(area, scale: style.scale, to: surface)
    }

    /// Returns the line's box in the bitmap if it was left out.
    private func draw(_ text: [HistoryRowTextLine.Segment], _ metrics: HistoryRowTextLine, in box: CGRect, color: CGColor) -> CGRect? {
        guard box.width > 0 else { return nil }
        guard metrics.cutsLikeSwiftUI(text, fitting: box.width) else {
            return CGRect(x: box.minX, y: style.content.height - box.maxY, width: box.width, height: box.height)
        }
        if let line = metrics.make(text, fitting: box.width) { draw(line, metrics, at: box.origin, color: color) }
        return nil
    }

    /// A box centered in the row, in the bitmap's bottom-up coordinates.
    private func box(x: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        let rowHeight = style.content.height
        return CGRect(x: x, y: rowHeight - style.snap((rowHeight - height) / 2) - height, width: width, height: height)
    }

    private func draw(_ line: CTLine, _ metrics: HistoryRowTextLine, at origin: CGPoint, color: CGColor) {
        metrics.draw(line, at: CGPoint(x: origin.x, y: style.content.height - origin.y - metrics.baseline), scale: style.scale,
                     color: color, highlight: style.match, in: context)
    }
}

extension NSImage {
    static func symbol(_ name: String, size: CGFloat) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    }
}

/// One line of a row label, for text whose cut cannot be predicted. A plain view instead of
/// modifiers on `Text` takes SwiftUI half the time.
struct HistoryRowTextLabel: View {
    let text: AttributedString
    let size: CGFloat
    let color: Color

    var body: some View { Text(text).font(.system(size: size)).foregroundStyle(color).lineLimit(1) }
}

extension CGContext {
    /// Copies a part of the bitmap, given bottom-up in points, to the same place in the surface.
    func copy(_ area: CGRect, scale: CGFloat, to surface: IOSurface) {
        let pixels = CGRect(x: area.minX * scale, y: CGFloat(height) - area.maxY * scale, width: area.width * scale, height: area.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard let data, !pixels.isEmpty else { return }
        let x = Int(pixels.minX), y = Int(pixels.minY)
        let source = data + y * bytesPerRow + x * 4
        surface.lock(options: [], seed: nil)
        let start = surface.baseAddress + y * surface.bytesPerRow + x * 4
        for line in 0..<Int(pixels.height) {
            memcpy(start + line * surface.bytesPerRow, source + line * bytesPerRow, Int(pixels.width) * 4)
        }
        surface.unlock(options: [], seed: nil)
    }
}

extension CGImage {
    /// Bilinear sampling, which is how Core Animation scales a layer's contents.
    func resampled(width: Int, height: Int, in space: CGColorSpace) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        func context(_ width: Int, _ height: Int) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        let sourceWidth = self.width, sourceHeight = self.height
        guard let input = context(sourceWidth, sourceHeight), let output = context(width, height),
              let from = input.data?.assumingMemoryBound(to: UInt8.self),
              let to = output.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        input.draw(self, in: CGRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight))
        /// The two nearest source pixels, and how far the sample lies towards the second.
        func taps(_ count: Int, from sourceCount: Int) -> [(first: Int, second: Int, weight: Float)] {
            (0..<count).map { index in
                let position = (Float(index) + 0.5) * Float(sourceCount) / Float(count) - 0.5
                let base = Int(floor(position))
                return (min(sourceCount - 1, max(0, base)), min(sourceCount - 1, max(0, base + 1)), position - floor(position))
            }
        }
        let columns = taps(width, from: sourceWidth)
        for (y, row) in taps(height, from: sourceHeight).enumerated() {
            let top = from + row.first * sourceWidth * 4, bottom = from + row.second * sourceWidth * 4
            var target = to + y * width * 4
            for column in columns {
                let left = column.first * 4, right = column.second * 4
                for channel in 0..<4 {
                    let upper = Float(top[left + channel]) * (1 - column.weight) + Float(top[right + channel]) * column.weight
                    let lower = Float(bottom[left + channel]) * (1 - column.weight) + Float(bottom[right + channel]) * column.weight
                    // Never negative, so this rounds to the nearest value.
                    target[channel] = UInt8(upper * (1 - row.weight) + lower * row.weight + 0.5)
                }
                target += 4
            }
        }
        return output.makeImage()
    }
}
