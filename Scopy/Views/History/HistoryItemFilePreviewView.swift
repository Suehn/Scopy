import AppKit
import ScopyKit
import ScopyUISupport
import SwiftUI
import UniformTypeIdentifiers

struct HistoryItemFilePreviewView: View {
    @Environment(\.hoverPreviewSizeBudget) private var sizeBudget
    @Environment(\.previewWindowActions) private var windowActions

    let model: HoverPreviewModel
    let thumbnailPath: String?
    let kind: FilePreviewKind
    let filePath: String?
    let markdownWebViewController: MarkdownPreviewWebViewController?
    let isContentCurrent: @MainActor () -> Bool
    let isExportContentCurrent: @MainActor () -> Bool
    let retainExplicitExport: @MainActor () -> Bool
    let onInteractionLifecycleChange: @MainActor () -> Void

    init(
        model: HoverPreviewModel,
        thumbnailPath: String?,
        kind: FilePreviewKind,
        filePath: String?,
        markdownWebViewController: MarkdownPreviewWebViewController?,
        isContentCurrent: @escaping @MainActor () -> Bool = { true },
        isExportContentCurrent: @escaping @MainActor () -> Bool = { true },
        retainExplicitExport: @escaping @MainActor () -> Bool = { true },
        onInteractionLifecycleChange: @escaping @MainActor () -> Void = {}
    ) {
        self.model = model
        self.thumbnailPath = thumbnailPath
        self.kind = kind
        self.filePath = filePath
        self.markdownWebViewController = markdownWebViewController
        self.isContentCurrent = isContentCurrent
        self.isExportContentCurrent = isExportContentCurrent
        self.retainExplicitExport = retainExplicitExport
        self.onInteractionLifecycleChange = onInteractionLifecycleChange
    }

    @State private var loadedThumbnail: NSImage?
    @State private var lastLoadedPath: String?
    @State private var unreadableThumbnailPath: String?
    @State private var videoNaturalSize: CGSize?

    var body: some View {
        if isMarkdownPreview {
            HistoryItemTextPreviewView(
                model: model,
                markdownWebViewController: markdownWebViewController,
                showMarkdownPlaceholder: true,
                isContentCurrent: isContentCurrent,
                isExportContentCurrent: isExportContentCurrent,
                retainExplicitExport: retainExplicitExport,
                onInteractionLifecycleChange: onInteractionLifecycleChange
            )
                .accessibilityIdentifier("History.Preview.File")
                .accessibilityElement(children: .contain)
        } else {
            let maxWidth: CGFloat = max(1, sizeBudget.maxWidth)
            let maxHeight: CGFloat = sizeBudget.maxHeight
            let width = previewWidth(maxWidth: maxWidth, maxHeight: maxHeight)

            let content = previewContent()
            let naturalHeight = previewHeight(width: width)
            let desiredHeight = min(maxHeight, max(1, naturalHeight))

            Group {
                if naturalHeight > maxHeight {
                    ScrollView(.vertical) {
                        content
                            // Avoid forcing an extremely tall fixed frame: SwiftUI/AppKit can blank out
                            // ultra-tall image previews when the content view height grows too large.
                            .frame(width: width)
                    }
                    .scrollIndicators(.visible)
                    .frame(width: width, height: desiredHeight)
                } else {
                    content
                        .frame(width: width, height: desiredHeight)
                }
            }
            .accessibilityIdentifier("History.Preview.File")
            .accessibilityElement(children: .contain)
            .previewControls { EmptyView() }
            .task(id: filePath) {
                await loadVideoNaturalSizeIfNeeded(path: filePath)
            }
        }
    }

    @ViewBuilder
    private func previewContent() -> some View {
        if kind == .video, let filePath, isFileAvailable {
            VideoPlayerPreviewView(url: URL(fileURLWithPath: filePath, isDirectory: false))
        } else if usesQuickLookPreview, windowActions.isPinned, let filePath, isFileAvailable {
            // The live QuickLook view is built only in a pinned window; hover shows the still.
            QuickLookPreviewView(url: URL(fileURLWithPath: filePath))
        } else if let cgImage = model.previewCGImage {
            Image(decorative: cgImage, scale: 1.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .overlay(videoPreviewOverlay)
        } else if let thumbnailPath, thumbnailPath != unreadableThumbnailPath {
            let loaded = lastLoadedPath == thumbnailPath ? loadedThumbnail : nil
            let cached = ThumbnailCache.shared.cachedImage(path: thumbnailPath) ?? loaded

            if let nsImage = cached {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay(videoPreviewOverlay)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: thumbnailPath) {
                        await loadThumbnailIfNeeded(path: thumbnailPath)
                    }
            }
        } else if let fileIcon = model.fileIcon {
            Image(decorative: fileIcon, scale: 1.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else if let filePath {
            // By name only: reading the file's own icon here would block the main thread for as
            // long as its volume takes to answer.
            Image(nsImage: NSWorkspace.shared.icon(for: Self.contentType(ofPath: filePath)))
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static func contentType(ofPath path: String) -> UTType {
        UTType(filenameExtension: (path as NSString).pathExtension) ?? .data
    }

    private var isMarkdownPreview: Bool {
        guard model.isMarkdown else { return false }
        guard let filePath else { return false }
        guard kind == .other else { return false }
        return FilePreviewSupport.isMarkdownFile(URL(fileURLWithPath: filePath, isDirectory: false))
    }

    private var usesQuickLookPreview: Bool {
        FilePreviewSupport.shouldUseQuickLookPreview(for: kind)
    }

    @ViewBuilder
    private var videoPreviewOverlay: some View {
        if kind == .video {
            Image(systemName: "play.circle.fill")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(.white)
                .shadow(radius: 3)
                .padding(8)
        }
    }

    private var isFileAvailable: Bool {
        filePath != nil && model.fileIsAvailable == true
    }

    private var videoReferenceSize: CGSize? {
        guard kind == .video else { return nil }
        if let videoNaturalSize {
            return videoNaturalSize
        }
        if let cgImage = model.previewCGImage {
            return CGSize(width: cgImage.width, height: cgImage.height)
        }
        if let thumbnailPath {
            let loaded = lastLoadedPath == thumbnailPath ? loadedThumbnail : nil
            let cached = ThumbnailCache.shared.cachedImage(path: thumbnailPath) ?? loaded
            return cached?.size
        }
        return nil
    }

    private func previewWidth(maxWidth: CGFloat, maxHeight: CGFloat) -> CGFloat {
        guard kind == .video, let size = videoReferenceSize else { return maxWidth }
        let width = max(size.width, 1)
        let height = max(size.height, 1)
        let scale = min(maxWidth / width, maxHeight / height)
        return ceil(width * scale)
    }

    private func previewHeight(width: CGFloat) -> CGFloat {
        if kind == .video {
            if let size = videoReferenceSize {
                let naturalWidth = max(size.width, 1)
                let naturalHeight = max(size.height, 1)
                return ceil(width * (naturalHeight / naturalWidth))
            }
            return min(HoverPreviewScreenMetrics.maxPopoverHeightPoints(), ceil(width * 9 / 16))
        }

        if kind != .image, isFileAvailable {
            return HoverPreviewScreenMetrics.maxPopoverHeightPoints()
        }

        let size: CGSize?
        if let pixelSize = model.previewPixelSize {
            size = pixelSize
        } else if let cgImage = model.previewCGImage {
            size = CGSize(width: cgImage.width, height: cgImage.height)
        } else if let thumbnailPath, thumbnailPath != unreadableThumbnailPath {
            let loaded = lastLoadedPath == thumbnailPath ? loadedThumbnail : nil
            let cached = ThumbnailCache.shared.cachedImage(path: thumbnailPath) ?? loaded
            size = cached?.size
        } else if filePath != nil {
            // Icons are square.
            size = CGSize(width: 1, height: 1)
        } else {
            size = nil
        }

        guard let size else { return min(HoverPreviewScreenMetrics.maxPopoverHeightPoints(), 120) }

        let originalWidth = max(size.width, 1)
        let originalHeight = max(size.height, 1)
        let scaledHeight = width * (originalHeight / originalWidth)
        return ceil(scaledHeight)
    }

    @MainActor
    private func loadVideoNaturalSizeIfNeeded(path: String?) async {
        guard kind == .video else {
            videoNaturalSize = nil
            return
        }
        guard let path else {
            videoNaturalSize = nil
            return
        }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let size = await FilePreviewSupport.loadVideoNaturalSize(from: url)
        guard !Task.isCancelled else { return }
        videoNaturalSize = size
    }

    @MainActor
    private func loadThumbnailIfNeeded(path: String) async {
        if lastLoadedPath != path {
            loadedThumbnail = nil
            lastLoadedPath = path
        }

        if let cached = ThumbnailCache.shared.cachedImage(path: path) {
            loadedThumbnail = cached
            return
        }

        let image = await ThumbnailCache.shared.loadImage(path: path, priority: .userInitiated)
        guard !Task.isCancelled else { return }
        guard let image else {
            unreadableThumbnailPath = path
            return
        }
        loadedThumbnail = image
    }
}
