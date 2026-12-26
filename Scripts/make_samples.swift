import Foundation
import CoreGraphics
import ImageIO
import AppKit

// 生成一批样例照片（不同颜色、不同拍摄日期、含子文件夹、含一张 PNG），用于验证选片工具
let base = "samples"
try? FileManager.default.removeItem(atPath: base)
try FileManager.default.createDirectory(atPath: base + "/raw-like", withIntermediateDirectories: true)

func makePhoto(_ name: String, color: (CGFloat, CGFloat, CGFloat), date: String, subfolder: String? = nil) throws {
    let dir = subfolder.map { "\(base)/\($0)" } ?? base
    let url = URL(fileURLWithPath: "\(dir)/\(name)")
    let size = CGSize(width: 1200, height: 800)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height),
        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
    ctx.fill(CGRect(origin: .zero, size: size))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85))
    ctx.setFontSize(48)
    let text = name as NSString
    text.draw(at: CGPoint(x: 60, y: 60), withAttributes: [
        NSAttributedString.Key.font: NSFont.boldSystemFont(ofSize: 48),
        NSAttributedString.Key.foregroundColor: NSColor.white,
    ])
    let img = ctx.makeImage()!

    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
    let exif: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date],
    ]
    CGImageDestinationAddImage(dest, img, exif as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "samples", code: 1) }
}

func makePNG(_ name: String, color: (CGFloat, CGFloat, CGFloat)) throws {
    let url = URL(fileURLWithPath: "\(base)/\(name)")
    let size = CGSize(width: 800, height: 800)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height),
        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
    ctx.fill(CGRect(origin: .zero, size: size))
    let img = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "samples", code: 1) }
}

// 12 张不同日期（2026-09-28 ~ 2026-10-17）与颜色的 JPEG + 2 张子文件夹 + 1 张 PNG
try makePhoto("IMG_7001.jpg", color: (0.85, 0.25, 0.25), date: "2026:09:28 08:30:00")
try makePhoto("IMG_7002.jpg", color: (0.20, 0.60, 0.85), date: "2026:09:30 10:15:00")
try makePhoto("IMG_7003.jpg", color: (0.30, 0.70, 0.35), date: "2026:10:01 14:45:00")
try makePhoto("IMG_7004.jpg", color: (0.90, 0.72, 0.20), date: "2026:10:03 09:00:00")
try makePhoto("IMG_7005.jpg", color: (0.55, 0.35, 0.80), date: "2026:10:05 17:20:00")
try makePhoto("IMG_7006.jpg", color: (0.10, 0.45, 0.55), date: "2026:10:08 12:00:00")
try makePhoto("IMG_7007.jpg", color: (0.80, 0.45, 0.15), date: "2026:10:10 15:30:00")
try makePhoto("IMG_7008.jpg", color: (0.40, 0.20, 0.60), date: "2026:10:12 08:10:00")
try makePhoto("IMG_7009.jpg", color: (0.15, 0.55, 0.75), date: "2026:10:14 11:25:00")
try makePhoto("IMG_7010.jpg", color: (0.70, 0.30, 0.45), date: "2026:10:15 16:40:00")
try makePhoto("IMG_7011.jpg", color: (0.25, 0.65, 0.60), date: "2026:10:16 09:50:00")
try makePhoto("IMG_7012.jpg", color: (0.85, 0.55, 0.25), date: "2026:10:17 10:05:00")
try makePhoto("IMG_7013.jpg", color: (0.35, 0.40, 0.75), date: "2026:10:17 11:30:00", subfolder: "raw-like")
try makePhoto("IMG_7014.jpg", color: (0.75, 0.20, 0.55), date: "2026:10:16 14:00:00", subfolder: "raw-like")
try makePNG("IMG_7015.png", color: (0.50, 0.50, 0.50))

// 一张假 RAW（模拟旁挂 XMP 行为）
try Data("fake raw".utf8).write(to: URL(fileURLWithPath: "\(base)/raw-like/IMG_7016.CR3"))

print("样例照片已生成：\(base)/")
