import Foundation
import AppKit
import ImageIO
import QuickLookThumbnailing

/// 缩略图（QuickLook + ImageIO 兜底）与大图预览（ImageIO 降采样）缓存。
/// 解码全部在后台线程，且并发受限，避免几十张 RAW 同时解码把主线程/磁盘打满。
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    private let thumbs = NSCache<NSString, NSImage>()
    private let previews = NSCache<NSString, CGBox>()
    /// path → 最近一次清晰档缓存 key（NSCache 线程安全，当索引用）
    private let qualityIndex = NSCache<NSString, NSString>()
    private let gate = LoadGate(limit: 4)
    /// 屏幕倍率会话内不变：缓存，避免每个缩略图请求跳主线程
    private let screenScale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2

    init() {
        // 481 张缩略图约 290MB；96MB 会淘汰导致回网格重新加载
        thumbs.totalCostLimit = 512 * 1024 * 1024
        thumbs.countLimit = 4000
        previews.totalCostLimit = 768 * 1024 * 1024
    }

    func thumbnail(for url: URL, size: CGFloat) async -> NSImage? {
        let key = "t:\(url.path):\(Int(size))" as NSString
        if let img = thumbs.object(forKey: key) { return img }
        await gate.acquire()
        // 滚过的 cell 任务已取消：不再占用解码闸门做无用功
        if Task.isCancelled {
            await gate.release()
            return nil
        }
        var img: NSImage?
        if let ql = await quickLookThumb(url: url, size: NSSize(width: size, height: size), scale: screenScale) {
            img = ql
        } else if let cg = await decode(url: url, maxPixel: Int(size * 2), always: false) {
            img = NSImage(cgImage: cg, size: .zero)
        }
        await gate.release()
        if Task.isCancelled { return nil }
        if let img {
            let cost = (img.representations.first as? NSBitmapImageRep).map { $0.bytesPerRow * $0.pixelsHigh } ?? 0
            thumbs.setObject(img, forKey: key, cost: cost)
        }
        return img
    }

    /// 秒开档：内嵌预览（Sony ARW 仅 1616px，先看着糊但 87ms 就到）
    func previewFast(for url: URL) async -> CGImage? {
        let key = "f:\(url.path)" as NSString
        if let box = previews.object(forKey: key) { return box.cg }
        await gate.acquire()
        let cg = await decode(url: url, maxPixel: 2600, always: false)
        await gate.release()
        if let cg { previews.setObject(CGBox(cg), forKey: key, cost: Self.cost(of: cg)) }
        return cg
    }

    /// 清晰档：完整解码 RAW 降采样到所需像素（后台，约 1.3s@2600 / 1.8s@全尺寸）
    func preview(for url: URL, maxPixel: Int = 2600) async -> CGImage? {
        let key = "p:\(url.path):\(maxPixel)" as NSString
        if let box = previews.object(forKey: key) { return box.cg }
        await gate.acquire()
        let cg = await decode(url: url, maxPixel: maxPixel, always: true)
        await gate.release()
        if let cg {
            previews.setObject(CGBox(cg), forKey: key, cost: Self.cost(of: cg))
            qualityIndex.setObject(key, forKey: url.path as NSString)
        }
        return cg
    }

    /// 已缓存的最佳画质（清晰档优先，否则秒开档）；不触发解码，供 ⌘C 立即复制
    func cachedPreview(for url: URL) -> CGImage? {
        if let k = qualityIndex.object(forKey: url.path as NSString),
           let box = previews.object(forKey: k) { return box.cg }
        return previews.object(forKey: "f:\(url.path)" as NSString)?.cg
    }

    private static func cost(of cg: CGImage) -> Int {
        cg.bytesPerRow * cg.height
    }

    /// 解码移到后台线程，主线程只等结果
    private func decode(url: URL, maxPixel: Int, always: Bool) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            Self.imageIOLoad(url: url, maxPixel: maxPixel, always: always)
        }.value
    }

    private func quickLookThumb(url: URL, size: NSSize, scale: CGFloat) async -> NSImage? {
        let req = QLThumbnailGenerator.Request(
            fileAt: url, size: size, scale: scale, representationTypes: .thumbnail
        )
        return await withCheckedContinuation { cont in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
                cont.resume(returning: rep?.nsImage)
            }
        }
    }

    nonisolated private static func imageIOLoad(url: URL, maxPixel: Int, always: Bool) -> CGImage? {
        let opts: [CFString: Any] = [
            // always=false：内嵌预览秒开；always=true：完整解码保证清晰
            (always ? kCGImageSourceCreateThumbnailFromImageAlways : kCGImageSourceCreateThumbnailFromImageIfAbsent): true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        else { return nil }
        return cg
    }
}

/// NSCache 需要 NSObject 值；CGImage 是 CF 类型，包一层
private final class CGBox: NSObject {
    let cg: CGImage
    init(_ cg: CGImage) { self.cg = cg }
}

/// 并发闸门：同时最多 limit 个解码/缩略图任务，其余排队
private actor LoadGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            // LIFO：优先放行最新请求（当前可见 cell），滚过的旧请求靠取消检查淘汰
            waiters.removeLast().resume()
        }
    }
}