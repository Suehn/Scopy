import AppKit
import QuartzCore
import ScopyUISupport

/// The selected row's fill and border as layers of their own, so that moving the selection never
/// draws a row again and the window server plays the fade.
@MainActor
final class HistorySelectionLayers {
    private final class Entry {
        let layer: CALayer
        var isSelected = false
        /// Updated since the last `removeOthers`.
        var isCurrent = true
        var frame: CGRect = .null
        init(layer: CALayer) { self.layer = layer }
    }

    private static let fadeDuration: CFTimeInterval = 0.15
    private var entries: [UUID: Entry] = [:]
    private var bitmaps: [CGFloat: (surface: IOSurface, bounds: CGRect)] = [:]

    /// - Parameter animated: False for a row that just came into view, which shows its state at once.
    func update(_ id: UUID, frame: CGRect, isSelected: Bool, animated: Bool, in document: CALayer, style: HistoryRowStyle) {
        guard isSelected || entries[id] != nil else { return }
        let entry: Entry
        if let current = entries[id] { entry = current } else {
            entry = Entry(layer: .historyLayer(z: -2))
            document.insertSublayer(entry.layer, at: 0)
            entries[id] = entry
        }
        entry.isCurrent = true
        if entry.frame != frame || entry.layer.contents == nil, let bitmap = bitmap(style) {
            entry.frame = frame
            entry.layer.show(bitmap.surface, scale: style.scale)
            entry.layer.position = CGPoint(x: style.snap(frame.minX + bitmap.bounds.minX), y: style.snap(frame.minY))
        }
        guard entry.isSelected != isSelected else { return }
        entry.isSelected = isSelected
        entry.layer.opacity = isSelected ? 1 : 0
        guard animated else { return isSelected ? () : remove(id) }
        // Matches the SwiftUI row's 0.15 s ease-in-out. Like SwiftUI's animations, a change does
        // not restart the previous ones; the running ones add up.
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.isAdditive = true
        animation.fromValue = isSelected ? -1 : 1
        animation.toValue = 0
        animation.duration = Self.fadeDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        entry.layer.add(animation, forKey: nil)
        guard !isSelected else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fadeDuration + 0.05) { [weak self, weak entry] in
            guard let self, let entry, entries[id] === entry, !entry.isSelected else { return }
            remove(id)
        }
    }

    /// Drops the highlights of rows that were not updated since the last call.
    func removeOthers() {
        for (id, entry) in entries {
            if !entry.isCurrent { remove(id) }
            entry.isCurrent = false
        }
    }

    func remove(_ id: UUID) { entries.removeValue(forKey: id)?.layer.removeFromSuperlayer() }

    func removeAll() {
        entries.values.forEach { $0.layer.removeFromSuperlayer() }
        entries.removeAll()
        bitmaps.removeAll()
    }

    /// Colors or the display changed. The next update sets new pixels.
    func invalidate() {
        bitmaps.removeAll()
        for entry in entries.values { entry.frame = .null }
    }

    private func bitmap(_ style: HistoryRowStyle) -> (surface: IOSurface, bounds: CGRect)? {
        if let bitmap = bitmaps[style.rowSize.height], bitmap.surface.width == Int((bitmap.bounds.width * style.scale).rounded()),
           bitmap.bounds.width == style.card.width + 2 * ScopySize.Stroke.normal { return bitmap }
        guard let (context, bounds) = style.highlightBitmap(),
              let surface = IOSurface.history(width: context.width, height: context.height, colorSpace: style.colorSpace) else { return nil }
        context.copy(CGRect(origin: .zero, size: bounds.size), scale: style.scale, to: surface)
        bitmaps[style.rowSize.height] = (surface, bounds)
        return (surface, bounds)
    }
}

extension CALayer {
    /// A plain layer whose changes never animate on their own.
    static func historyLayer(z: CGFloat) -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        layer.zPosition = z
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "contentsScale": NSNull(),
                         "hidden": NSNull(), "opacity": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull()]
        return layer
    }

    func show(_ surface: IOSurface, scale: CGFloat) {
        contents = surface
        contentsScale = scale
        bounds = CGRect(x: 0, y: 0, width: CGFloat(surface.width) / scale, height: CGFloat(surface.height) / scale)
    }
}

extension IOSurface {
    static func history(width: Int, height: Int, colorSpace: CGColorSpace) -> IOSurface? {
        guard width > 0, height > 0, let surface = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4,
            .bytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4), .pixelFormat: kCVPixelFormatType_32BGRA
        ]) else { return nil }
        if let space = colorSpace.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space) }
        return surface
    }
}
