import AppKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Image thumbnails via ImageIO: uses the embedded EXIF thumbnail when one
/// exists, else a subsampled decode (PLAN §4 thumbs; moves into the Rust
/// core with a disk cache later). Never reads iCloud placeholders.
final class ThumbnailLoader {
    static let shared = ThumbnailLoader()

    private let cache = NSCache<NSString, NSImage>()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 6
        q.qualityOfService = .userInitiated
        return q
    }()

    init() {
        cache.countLimit = 3000
    }

    func cached(_ path: String, pixels: Int) -> NSImage? {
        cache.object(forKey: key(path, pixels))
    }

    /// Loads off the main thread; `done` runs on the main thread.
    /// Cancel the returned operation when the cell is reused.
    @discardableResult
    func load(_ path: String, pixels: Int, done: @escaping (NSImage?) -> Void) -> Operation? {
        let k = key(path, pixels)
        if let hit = cache.object(forKey: k) {
            done(hit)
            return nil
        }
        let op = BlockOperation()
        op.addExecutionBlock { [weak op, cache] in
            guard let op, !op.isCancelled else { return }
            let image = Self.makeThumbnail(path, pixels: pixels)
            if let image { cache.setObject(image, forKey: k) }
            OperationQueue.main.addOperation {
                if !op.isCancelled { done(image) }
            }
        }
        queue.addOperation(op)
        return op
    }

    /// Thumbnails for everything that isn't a plain image (PDF, video,
    /// documents, apps…) from the system Quick Look generator — the same
    /// previews Finder shows. Returns the request so it can be cancelled.
    @discardableResult
    func loadQuickLook(_ path: String, side: CGFloat, scale: CGFloat,
                       done: @escaping (NSImage?) -> Void) -> QLThumbnailGenerator.Request? {
        let k = "ql|\(Int(side * scale))|\(path)" as NSString
        if let hit = cache.object(forKey: k) {
            done(hit)
            return nil
        }
        // Quick Look draws text files as a white page using the current
        // appearance's text colour. In Dark Mode the glyphs go light and the
        // page stays white, so the thumbnail is illegible. Draw those
        // ourselves with fixed dark text on a white page.
        if Self.isTextDocument(path) {
            queue.addOperation { [cache] in
                let image = Self.makeTextThumbnail(path, side: side, scale: scale)
                if let image { cache.setObject(image, forKey: k) }
                OperationQueue.main.addOperation { done(image) }
            }
            return nil
        }
        let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: side, height: side),
                                                   scale: scale, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [cache] rep, _ in
            let image = rep?.nsImage
            if let image { cache.setObject(image, forKey: k) }
            DispatchQueue.main.async { done(image) }
        }
        return request
    }

    func cancel(_ request: QLThumbnailGenerator.Request?) {
        if let request { QLThumbnailGenerator.shared.cancel(request) }
    }

    func image(_ path: String, maxPixels: Int, done: @escaping (NSImage?) -> Void) {
        queue.addOperation {
            let image = Self.makeThumbnail(path, pixels: maxPixels)
            OperationQueue.main.addOperation { done(image) }
        }
    }

    private func key(_ path: String, _ pixels: Int) -> NSString {
        "\(pixels)|\(path)" as NSString
    }

    /// Markdown and other text types whose Quick Look thumbnail is a white
    /// page. The short extension list covers types that sometimes have no
    /// public.text UTI; everything else that conforms to public.text is
    /// included, except RTF, which would show raw markup if read as plain
    /// text.
    private static let textExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "mdx", "txt", "text",
    ]

    private static func isTextDocument(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if textExtensions.contains(ext) { return true }
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        if type.conforms(to: .rtf) || type.conforms(to: .rtfd) { return false }
        return type.conforms(to: .text)
    }

    /// First few kilobytes as text, or nil if the file looks binary.
    private static func previewText(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 8192)) ?? Data()
        if data.contains(0) { return nil }
        guard var text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
        else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    /// A portrait white page with fixed dark text, baked into a bitmap so
    /// the colours cannot flip with the appearance.
    private static func makeTextThumbnail(_ path: String, side: CGFloat, scale: CGFloat) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        // Reading a cloud placeholder would download the whole file.
        if let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
           status != .current {
            return nil
        }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        let text = previewText(from: url) ?? ""

        let px = max(Int((side * scale).rounded()), 1)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: side, height: side)
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        if !ctx.isFlipped {
            let flip = NSAffineTransform()
            flip.translateX(by: 0, y: side)
            flip.scaleX(by: 1, y: -1)
            flip.concat()
        }

        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()

        let pageW = side * 0.72
        let pageH = side * 0.90
        let page = NSRect(x: (side - pageW) / 2, y: (side - pageH) / 2, width: pageW, height: pageH)
        let outline = NSBezierPath(roundedRect: page, xRadius: 3, yRadius: 3)
        NSColor.white.setFill()
        outline.fill()
        NSColor(calibratedWhite: 0.75, alpha: 1).setStroke()
        outline.lineWidth = max(1 / max(scale, 1), 0.5)
        outline.stroke()

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        let fontSize = max(8, (side * 0.11).rounded())
        // Fixed dark grey, never labelColor / textColor (those go light in Dark Mode).
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor(calibratedWhite: 0.15, alpha: 1),
            .paragraphStyle: paragraph,
        ]
        NSGraphicsContext.current?.saveGraphicsState()
        outline.addClip()
        (text as NSString).draw(in: page.insetBy(dx: 6, dy: 6), withAttributes: attrs)
        NSGraphicsContext.current?.restoreGraphicsState()

        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: side, height: side))
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    /// SF_DATALESS from <sys/stat.h>.
    private static let datalessFlag: UInt32 = 0x4000_0000

    private static func makeThumbnail(_ path: String, pixels: Int) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        // Reading a cloud placeholder would download the whole file.
        if let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
           status != .current {
            return nil
        }
        // Same for other cloud drives (Dropbox, OneDrive, Google Drive…):
        // a file whose contents are not on this Mac is marked "dataless".
        var info = stat()
        if lstat(path, &info) == 0, info.st_flags & Self.datalessFlag != 0 { return nil }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

/// Icons as Finder shows them.
enum Icons {
    /// Posted on the main thread when icons asked for with
    /// `icon(for:path:pixels:)` have been read. `object` is the
    /// `Set<String>` of their paths.
    static let loaded = Notification.Name("FilofinderIconsLoaded")

    // Main thread only.
    private static var byType: [String: NSImage] = [:]
    private static let byPath: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 4000
        return c
    }()
    private static var requested = Set<String>()
    private static var arrived = Set<String>()
    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    /// Folders and packages (apps, bundles) get their *own* icon — app logos,
    /// Desktop/Documents/Downloads symbols, custom folder icons. Plain files
    /// share one icon per type, which is far cheaper.
    ///
    /// Never reads the disk on the calling (main) thread. Reading and first
    /// drawing an app's icon takes around 15 ms, so a folder of apps used to
    /// stall the window for a few hundred milliseconds. The type's generic
    /// icon is returned at once; the real one is read in the background at
    /// `pixels` size and announced with `loaded`.
    static func icon(for entry: EntryRow, path: String, pixels: Int) -> NSImage {
        switch entry.kind {
        case .folder, .package, .symlink:
            if let hit = byPath.object(forKey: path as NSString) { return hit }
            request(path, pixels: pixels)
            return icon(for: entry)
        default:
            return icon(for: entry)
        }
    }

    /// The item's own icon if it has been read already.
    static func loadedIcon(_ path: String) -> NSImage? {
        byPath.object(forKey: path as NSString)
    }

    private static func request(_ path: String, pixels: Int) {
        // During a fast scroll through a huge folder, rows that are long
        // gone are not worth reading; they ask again when they come back.
        guard queue.operationCount < 400, requested.insert(path).inserted else { return }
        queue.addOperation {
            let image = NSWorkspace.shared.icon(forFile: path)
            warm(image, pixels: pixels)
            DispatchQueue.main.async {
                requested.remove(path)
                byPath.setObject(image, forKey: path as NSString)
                // One notification for everything that arrived in this turn of the run loop.
                if arrived.isEmpty {
                    DispatchQueue.main.async {
                        let paths = arrived
                        arrived = []
                        NotificationCenter.default.post(name: loaded, object: paths)
                    }
                }
                arrived.insert(path)
            }
        }
    }

    /// Draws the icon once, off screen. The first draw is the slow part (the
    /// system decodes and caches the icon), so it happens here and not when
    /// the row is painted.
    private static func warm(_ image: NSImage, pixels: Int) {
        let side = max(16, min(pixels, 512))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
    }

    static func icon(for entry: EntryRow) -> NSImage {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let key = (entry.kind == .package ? "pkg." : "") + ext
        if entry.kind == .folder { return NSWorkspace.shared.icon(for: .folder) }
        if let hit = byType[key] { return hit }
        let image = NSWorkspace.shared.icon(for: .init(filenameExtension: ext) ?? .data)
        byType[key] = image
        return image
    }
}
