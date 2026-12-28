import AppKit
import ScopyKit
import ScopyUISupport
import SwiftUI

/// The images a row shows next to its text, resolved once per list width and appearance.
@MainActor
final class HistoryRowArt {
    private let style: HistoryRowStyle
    private var icons: [String: CGImage] = [:]
    private lazy var pinSymbol = symbol(ScopyIcons.pin, size: ScopySize.Icon.pin, color: style.pin, in: style.pinSize)

    init(style: HistoryRowStyle) { self.style = style }

    func input(for content: HistoryRowContent) -> HistoryRowRasterizer.Input {
        .init(content: content, evidence: content.evidence?.text,
              icon: icon(content.iconBundleID), pin: content.isPinned ? pinSymbol : nil, media: media(content.media))
    }

    func icon(_ bundleID: String?) -> CGImage? {
        let key = bundleID ?? ""
        if let icon = icons[key] { return icon }
        let image = bundleID.flatMap { IconService.shared.icon(bundleID: $0) }.flatMap(appIcon)
            ?? symbol(ScopyIcons.app, size: ScopySize.Icon.sm, color: style.secondary,
                      in: CGSize(width: ScopySize.Icon.listApp, height: ScopySize.Icon.listApp))
        if icons.count >= 128 { icons.removeAll(keepingCapacity: true) }
        icons[key] = image
        return image
    }

    func media(_ media: HistoryRowContent.Media?) -> CGImage? {
        switch media {
        case .image(let image, _):
            return image.flatMap { Self.bitmap($0.image) }
        case .fileThumbnail(let thumbnail?, _, _):
            return Self.bitmap(thumbnail.image)
        case .fileThumbnail(nil, let kind, let height):
            let name = switch kind {
            case .image: ScopyIcons.image
            case .video: "film"
            case .other: ScopyIcons.file
            }
            return fileSymbol(name, size: max(12, height * 0.44), side: height)
        case .file(let height):
            return fileSymbol(ScopyIcons.file, size: NSFont.systemFontSize, side: height)
        case nil:
            return nil
        }
    }

    private func fileSymbol(_ name: String, size: CGFloat, side: CGFloat) -> CGImage? {
        let key = "\(name) \(size) \(side)"
        if let symbol = icons[key] { return symbol }
        let image = symbol(name, size: size, color: style.accent, in: CGSize(width: side, height: side))
        icons[key] = image
        return image
    }

    private static func bitmap(_ image: NSImage) -> CGImage? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Core Animation showed the icon by sampling one of its representations bilinearly.
    private func appIcon(_ source: NSImage) -> CGImage? {
        let size = CGSize(width: ScopySize.Icon.listApp, height: ScopySize.Icon.listApp)
        let bounds = CGRect(origin: .zero, size: size)
        guard let target = style.makeContext(size) else { return nil }
        var rect = bounds
        guard let image = source.cgImage(
            forProposedRect: &rect, context: NSGraphicsContext(cgContext: target, flipped: false), hints: nil
        ), let scaled = image.resampled(width: target.width, height: target.height, in: style.colorSpace) else { return nil }
        target.addPath(CGPath(roundedRect: bounds, cornerWidth: ScopySize.Corner.sm,
                              cornerHeight: ScopySize.Corner.sm, transform: nil))
        target.clip()
        target.draw(scaled, in: bounds)
        return target.makeImage()
    }

    private func symbol(_ name: String, size: CGFloat, color: CGColor, in bounds: CGSize) -> CGImage? {
        guard let image = NSImage.symbol(name, size: size) else { return nil }
        // SwiftUI sizes a symbol by its aligned width and its full height.
        let size = CGSize(width: image.alignmentRect.width, height: image.size.height)
        return render(bounds) { context in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(x: style.snap((bounds.width - size.width) / 2), y: style.snap((bounds.height - size.height) / 2),
                                  width: image.size.width, height: image.size.height))
            NSGraphicsContext.restoreGraphicsState()
            context.setBlendMode(.sourceIn)
            context.setFillColor(color)
            context.fill(CGRect(origin: .zero, size: bounds))
        }
    }

    private func render(_ size: CGSize, _ body: (CGContext) -> Void) -> CGImage? {
        guard let context = style.makeContext(size) else { return nil }
        body(context)
        return context.makeImage()
    }
}
