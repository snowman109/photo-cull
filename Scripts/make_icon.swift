import Foundation
import CoreGraphics
import ImageIO
import AppKit

// 生成选片工具应用图标（深色渐变 + 白色五角星 + 五色标点）
let iconSize: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(
    data: nil, width: Int(iconSize), height: Int(iconSize),
    bitsPerComponent: 8, bytesPerRow: 0, space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
)!

// 圆角矩形路径
let rect = CGRect(x: 0, y: 0, width: iconSize, height: iconSize)
let r = CGFloat(iconSize) * 0.22
let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
ctx.addPath(path)
ctx.clip()

// 渐变背景
let colors = [
    CGColor(srgbRed: 0.08, green: 0.10, blue: 0.28, alpha: 1),
    CGColor(srgbRed: 0.36, green: 0.16, blue: 0.58, alpha: 1),
    CGColor(srgbRed: 0.85, green: 0.35, blue: 0.55, alpha: 1),
] as CFArray
let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: iconSize, y: iconSize), options: [])

// 五角星
func starPoints(center: CGPoint, radius: CGFloat, innerRadius: CGFloat) -> [CGPoint] {
    var pts: [CGPoint] = []
    for i in 0..<10 {
        let angle = -Double.pi / 2 + Double(i) * Double.pi / 5
        let rad = (i % 2 == 0) ? radius : innerRadius
        pts.append(CGPoint(x: center.x + CGFloat(cos(angle)) * rad,
                           y: center.y + CGFloat(sin(angle)) * rad))
    }
    return pts
}

let starCenter = CGPoint(x: iconSize / 2, y: iconSize * 0.56)
let star = starPoints(center: starCenter, radius: iconSize * 0.30, innerRadius: iconSize * 0.13)
ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
ctx.beginPath()
ctx.move(to: star[0])
for p in star.dropFirst() { ctx.addLine(to: p) }
ctx.closePath()
ctx.fillPath()

// 底部五色标点（红黄绿蓝紫，Lightroom 色标）
let colors5: [(CGFloat, CGFloat, CGFloat)] = [
    (0.96, 0.26, 0.21), (0.98, 0.82, 0.17), (0.16, 0.76, 0.35),
    (0.17, 0.48, 0.96), (0.58, 0.29, 0.89),
]
let dotR = iconSize * 0.042
let spacing = iconSize * 0.085
let total = spacing * 4
let startX = (CGFloat(iconSize) - total) / 2
let dotY = iconSize * 0.16
for (i, c) in colors5.enumerated() {
    let cx = startX + CGFloat(i) * spacing
    ctx.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: cx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))
}

let img = ctx.makeImage()!

// 输出 iconset
let outRoot = "Resources/AppIcon.iconset"
try? FileManager.default.removeItem(atPath: outRoot)
try FileManager.default.createDirectory(atPath: outRoot, withIntermediateDirectories: true)

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (name, size) in sizes {
    let dest = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: "\(outRoot)/\(name)") as CFURL, "public.png" as CFString, 1, nil
    )!
    let props: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 1.0,
        kCGImagePropertyPixelWidth: size,
        kCGImagePropertyPixelHeight: size,
    ]
    CGImageDestinationAddImage(dest, img, props as CFDictionary)
    _ = CGImageDestinationFinalize(dest)
}

// 生成 icns
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", outRoot, "-o", "Resources/AppIcon.icns"]
try proc.run()
proc.waitUntilExit()
try? FileManager.default.removeItem(atPath: outRoot)
print("图标已生成：Resources/AppIcon.icns")
