import Foundation
import CoreGraphics
import ImageIO
import PhotoCullCore

// 选片工具 XMP 模块自测 CLI
// 运行：swift run xmptest

var failures = 0

func check(_ name: String, _ cond: Bool) {
    print((cond ? "PASS" : "FAIL") + " - " + name)
    if !cond { failures += 1 }
}

func makeJPEG(at url: URL, color: (CGFloat, CGFloat, CGFloat)) throws {
    let size = CGSize(width: 160, height: 120)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height),
        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
    ctx.fill(CGRect(origin: .zero, size: size))
    let img = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "test", code: 1, userInfo: nil) }
}

func decodable(_ url: URL) -> Bool {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return false }
    return CGImageSourceGetCount(src) > 0
}

func main() throws {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("xmptest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // ---------- JPEG 内嵌 ----------
    let j1 = tmp.appendingPathComponent("sample.jpg")
    try makeJPEG(at: j1, color: (0.9, 0.3, 0.3))

    try XMP.writeEmbeddedXmp(intoJpeg: j1, rating: 3, label: "Green")
    var d = XMP.readEmbeddedXmp(fromJpeg: j1)
    check("JPEG 写入并读回 (3, Green)", d.rating == 3 && d.label == "Green" && d.hasXmp)

    try XMP.writeEmbeddedXmp(intoJpeg: j1, rating: 5, label: nil)
    d = XMP.readEmbeddedXmp(fromJpeg: j1)
    check("JPEG 覆盖为 (5, 无色标)", d.rating == 5 && d.label == nil)

    try XMP.writeEmbeddedXmp(intoJpeg: j1, rating: -1, label: "Red")
    d = XMP.readEmbeddedXmp(fromJpeg: j1)
    check("JPEG 拒绝标记 (rating=-1, Red)", d.rating == -1 && d.label == "Red")

    check("JPEG 写入后仍可解码", decodable(j1))

    // 多张 JPEG 各自独立
    let j2 = tmp.appendingPathComponent("sample2.jpg")
    try makeJPEG(at: j2, color: (0.2, 0.5, 0.9))
    try XMP.writeEmbeddedXmp(intoJpeg: j2, rating: 2, label: "Blue")
    d = XMP.readEmbeddedXmp(fromJpeg: j1)
    check("JPEG 相互独立（j1 仍为 -1/Red）", d.rating == -1 && d.label == "Red")
    d = XMP.readEmbeddedXmp(fromJpeg: j2)
    check("JPEG 相互独立（j2 为 2/Blue）", d.rating == 2 && d.label == "Blue")

    // ---------- 旁挂 XMP（RAW） ----------
    let raw = tmp.appendingPathComponent("IMG_001.CR3")
    try Data("fake raw bytes".utf8).write(to: raw)

    try XMP.writeSidecarXmp(for: raw, rating: 4, label: "Blue")
    var rd = XMP.readSidecarXmp(for: raw)
    check("RAW 旁挂写入并读回 (4, Blue)", rd.rating == 4 && rd.label == "Blue")

    let sidecar = XMP.sidecarURL(for: raw)
    check("旁挂基础标准命名（IMG_001.xmp，LR 导入即读）", sidecar.lastPathComponent == "IMG_001.xmp")
    check("扩展标准命名辅助函数（IMG_001.CR3.xmp）", XMP.legacySidecarURL(for: raw).lastPathComponent == "IMG_001.CR3.xmp")

    // 合并保护：已有 sidecar 中的其他字段必须保留
    let withExtra = """
    <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
     <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
        xmlns:xmp="http://ns.adobe.com/xap/1.0/"
        xmlns:dc="http://purl.org/dc/elements/1.1/">
       <xmp:Rating>1</xmp:Rating>
       <dc:title><rdf:Alt><rdf:li xml:lang="x-default">保留我</rdf:li></rdf:Alt></dc:title>
      </rdf:Description>
     </rdf:RDF>
    </x:xmpmeta>
    <?xpacket end="w"?>
    """
    try withExtra.data(using: .utf8)!.write(to: sidecar)
    try XMP.writeSidecarXmp(for: raw, rating: 5, label: "Purple")
    let mergedText = try String(contentsOf: sidecar, encoding: .utf8)
    check("合并保留其他字段（dc:title）", mergedText.contains("保留我"))
    rd = XMP.readSidecarXmp(for: raw)
    check("合并后读回 (5, Purple)", rd.rating == 5 && rd.label == "Purple")

    try XMP.writeSidecarXmp(for: raw, rating: -1, label: nil)
    rd = XMP.readSidecarXmp(for: raw)
    check("旁挂拒绝标记 (rating=-1)", rd.rating == -1 && rd.label == nil)

    // ---------- 总入口分发 ----------
    let j3 = tmp.appendingPathComponent("sample3.jpg")
    try makeJPEG(at: j3, color: (0.1, 0.8, 0.4))
    try XMP.writeMetadata(to: j3, rating: 3, label: "Yellow", embedJpeg: true)
    check("总入口 JPEG→内嵌（无旁挂文件）", !FileManager.default.fileExists(atPath: j3.path + ".xmp"))
    d = XMP.readMetadata(from: j3)
    check("总入口 JPEG 读回 (3, Yellow)", d.rating == 3 && d.label == "Yellow")

    let raw2 = tmp.appendingPathComponent("IMG_002.NEF")
    try Data("fake".utf8).write(to: raw2)
    try XMP.writeMetadata(to: raw2, rating: 2, label: nil, embedJpeg: true)
    check("总入口 RAW→旁挂（生成 .xmp）", FileManager.default.fileExists(atPath: XMP.sidecarURL(for: raw2).path))
    rd = XMP.readMetadata(from: raw2)
    check("总入口 RAW 读回 (2, nil)", rd.rating == 2 && rd.label == nil)

    // ---------- 双命名兼容与旧旁挂迁移 ----------
    let raw3 = tmp.appendingPathComponent("IMG_003.ARW")
    try Data("fake".utf8).write(to: raw3)
    let legacy3 = XMP.legacySidecarURL(for: raw3)
    // 只有扩展标准（Lightroom 写出 / 本应用旧版）时也要能读
    try XMP.buildXmpString(rating: 4, label: "Green").data(using: .utf8)!.write(to: legacy3)
    rd = XMP.readSidecarXmp(for: raw3)
    check("读扩展标准旁挂 (4, Green)", rd.rating == 4 && rd.label == "Green")
    check("existingSidecarURL 命中扩展标准", XMP.existingSidecarURL(for: raw3) == legacy3)
    // 写入后迁移到基础标准；本应用旧旁挂删除、字段保留
    try XMP.writeSidecarXmp(for: raw3, rating: 5, label: nil)
    check("写入落到基础标准", FileManager.default.fileExists(atPath: XMP.sidecarURL(for: raw3).path))
    check("本应用旧扩展旁挂已迁移删除", !FileManager.default.fileExists(atPath: legacy3.path))
    rd = XMP.readSidecarXmp(for: raw3)
    check("迁移后读回 (5, nil)", rd.rating == 5 && rd.label == nil)
    // 其他应用（Adobe）的扩展旁挂不动
    let raw4 = tmp.appendingPathComponent("IMG_004.ARW")
    try Data("fake".utf8).write(to: raw4)
    let legacy4 = XMP.legacySidecarURL(for: raw4)
    try XMP.buildXmpString(rating: 3, label: nil)
        .replacingOccurrences(of: "PhotoCull 1.0", with: "Adobe XMP Core 7.0")
        .data(using: .utf8)!.write(to: legacy4)
    try XMP.writeSidecarXmp(for: raw4, rating: 1, label: nil)
    check("Adobe 扩展旁挂保留不删", FileManager.default.fileExists(atPath: legacy4.path))
    check("双命名并存时读较新者 (1)", XMP.readSidecarXmp(for: raw4).rating == 1)

    // 色标映射
    check("xmpValue 映射", LabelColor.red.xmpValue == "Red" && LabelColor.purple.xmpValue == "Purple")
    check("fromXMP 映射", LabelColor.fromXMP("green") == .green && LabelColor.fromXMP("GREEN") == .green)

    print("")
    if failures == 0 {
        print("全部 \(failures) 项失败 —— XMP 模块测试通过")
    } else {
        print("有 \(failures) 项失败")
    }
    exit(failures == 0 ? 0 : 1)
}

try main()
