import Foundation
import ImageIO

/// 从文件读取到的 XMP 状态
public struct XmpData {
    /// 星级：1...5；-1 = 拒绝（Lightroom 标准）；nil = 未写入
    public var rating: Int?
    /// 色标英文名："Red" 等；nil = 未写入
    public var label: String?
    public var hasXmp: Bool = false

    public init(rating: Int? = nil, label: String? = nil, hasXmp: Bool = false) {
        self.rating = rating
        self.label = label
        self.hasXmp = hasXmp
    }
}

public enum XMPError: LocalizedError {
    case cannotReadJpeg
    case malformedSidecar
    case jpegVerifyFailed
    case noRdfRoot

    public var errorDescription: String? {
        switch self {
        case .cannotReadJpeg: return "无法读取 JPEG 文件"
        case .malformedSidecar: return "已有 XMP 文件无法解析，已跳过写入以保护原文件"
        case .jpegVerifyFailed: return "JPEG 写入校验失败，已回退为旁挂 XMP"
        case .noRdfRoot: return "XMP 缺少 RDF 根节点"
        }
    }
}

/// Lightroom 兼容的 XMP 读写：
/// - RAW / HEIC / TIFF / PNG 等 → 旁挂 `<文件名>.xmp`（Lightroom 对 RAW 的标准做法）
/// - JPEG → 无损内嵌 XMP APP1 段（Lightroom 对 JPEG 的标准做法），失败自动回退旁挂
public enum XMP {
    public static let xmpNamespace = "http://ns.adobe.com/xap/1.0/"
    private static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xmpApp1Signature = "http://ns.adobe.com/xap/1.0/\u{0}"

    public static func isJpeg(_ url: URL) -> Bool {
        ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
    }

    // MARK: - 总入口

    /// 根据格式与设置写入星级与色标（拒绝 → rating -1）
    public static func writeMetadata(to url: URL, rating: Int?, label: String?, embedJpeg: Bool) throws {
        if isJpeg(url) && embedJpeg {
            do {
                try writeEmbeddedXmp(intoJpeg: url, rating: rating, label: label)
            } catch {
                try writeSidecarXmp(for: url, rating: rating, label: label)
            }
        } else {
            try writeSidecarXmp(for: url, rating: rating, label: label)
        }
    }

    /// 读取已有状态（JPEG 先读内嵌，其次旁挂；RAW 读旁挂）
    public static func readMetadata(from url: URL) -> XmpData {
        if isJpeg(url) {
            let embedded = readEmbeddedXmp(fromJpeg: url)
            if embedded.hasXmp { return embedded }
            return readSidecarXmp(for: url)
        }
        return readSidecarXmp(for: url)
    }

    // MARK: - 旁挂 XMP（RAW 等）

    /// 基础标准命名（Bridge/ACR 同款）：`IMG_001.CR3` → `IMG_001.xmp`。
    /// Lightroom 导入时扫描的是这个命名；扩展标准只在"从文件读取元数据"时才认。
    public static func sidecarURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("xmp")
    }

    /// 扩展标准命名（Lightroom 写出时用）：`IMG_001.CR3.xmp`
    public static func legacySidecarURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".xmp")
    }

    /// 实际存在的旁挂文件；两种命名都在时取修改时间较新者
    public static func existingSidecarURL(for url: URL) -> URL? {
        let fm = FileManager.default
        let basic = sidecarURL(for: url)
        let legacy = legacySidecarURL(for: url)
        let bExists = fm.fileExists(atPath: basic.path)
        let lExists = fm.fileExists(atPath: legacy.path)
        if bExists && lExists {
            let bm = (try? fm.attributesOfItem(atPath: basic.path)[.modificationDate] as? Date) ?? .distantPast
            let lm = (try? fm.attributesOfItem(atPath: legacy.path)[.modificationDate] as? Date) ?? .distantPast
            return lm > bm ? legacy : basic
        }
        if bExists { return basic }
        if lExists { return legacy }
        return nil
    }

    public static func readSidecarXmp(for url: URL) -> XmpData {
        guard let su = existingSidecarURL(for: url),
              let data = try? Data(contentsOf: su) else { return XmpData() }
        return parseXmp(String(decoding: data, as: UTF8.self))
    }

    public static func writeSidecarXmp(for url: URL, rating: Int?, label: String?) throws {
        let su = sidecarURL(for: url)
        var existing: String?
        if let old = existingSidecarURL(for: url), let data = try? Data(contentsOf: old) {
            existing = String(decoding: data, as: UTF8.self)
        }
        let xml = try buildMergedXmp(existingXML: existing, rating: rating, label: label)
        guard let d = xml.data(using: .utf8) else { throw XMPError.malformedSidecar }
        try d.write(to: su, options: .atomic)
        // 迁移：本应用旧版写出的扩展标准旁挂，合并进基础标准后删除（不动其他应用的）
        let legacy = legacySidecarURL(for: url)
        if legacy != su, FileManager.default.fileExists(atPath: legacy.path),
           let ld = try? Data(contentsOf: legacy),
           String(decoding: ld, as: UTF8.self).contains("PhotoCull") {
            try? FileManager.default.removeItem(at: legacy)
        }
    }

    // MARK: - JPEG 内嵌 XMP

    public static func readEmbeddedXmp(fromJpeg url: URL) -> XmpData {
        guard let data = try? Data(contentsOf: url),
              let (_, payload) = findXmpApp1(in: data)
        else { return XmpData() }
        var result = parseXmp(String(decoding: payload, as: UTF8.self))
        result.hasXmp = true
        return result
    }

    public static func writeEmbeddedXmp(intoJpeg url: URL, rating: Int?, label: String?) throws {
        let original = try Data(contentsOf: url)
        guard original.count > 4, original[0] == 0xFF, original[1] == 0xD8 else {
            throw XMPError.cannotReadJpeg
        }
        let xmpString = buildXmpString(rating: rating, label: label)
        let payload = Data(xmpApp1Signature.utf8) + Data(xmpString.utf8)
        var segment = Data([0xFF, 0xE1])
        segment.append(contentsOf: UInt16(payload.count + 2).bigEndianBytes)
        segment.append(payload)

        let newData = replaceOrInsertXmpApp1(in: original, segment: segment)
        try newData.write(to: url, options: .atomic)

        // 校验写出的 JPEG 仍可被系统解码；失败则恢复原文件
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0
        else {
            try? original.write(to: url, options: .atomic)
            throw XMPError.jpegVerifyFailed
        }
    }

    // MARK: - JPEG 段解析

    /// 返回 XMP APP1 段在数据中的 (起始偏移, 载荷)
    private static func findXmpApp1(in data: Data) -> (start: Int, payload: Data)? {
        var i = 2
        let sig = Data(xmpApp1Signature.utf8)
        while i + 4 <= data.count {
            guard data[i] == 0xFF else { return nil }
            let marker = data[i + 1]
            if marker == 0xDA || marker == 0xD9 { return nil } // SOS / EOI
            if (marker & 0xF0) == 0xE0 {
                let len = Int(UInt16(data[i + 2]) << 8 | UInt16(data[i + 3]))
                let payloadStart = i + 4
                let payloadEnd = payloadStart + (len - 2)
                guard payloadEnd <= data.count else { return nil }
                if marker == 0xE1 {
                    let end = min(payloadStart + sig.count, data.count)
                    if data.subdata(in: payloadStart..<end).starts(with: sig) {
                        let xmpData = data.subdata(in: (payloadStart + sig.count)..<payloadEnd)
                        return (i, xmpData)
                    }
                }
                i = payloadEnd
            } else {
                return nil
            }
        }
        return nil
    }

    private static func findXmpApp1Segment(in data: Data) -> (start: Int, end: Int)? {
        var i = 2
        let sig = Data(xmpApp1Signature.utf8)
        while i + 4 <= data.count {
            guard data[i] == 0xFF else { return nil }
            let marker = data[i + 1]
            if marker == 0xDA || marker == 0xD9 { return nil }
            if (marker & 0xF0) == 0xE0 {
                let len = Int(UInt16(data[i + 2]) << 8 | UInt16(data[i + 3]))
                let payloadStart = i + 4
                let payloadEnd = payloadStart + (len - 2)
                guard payloadEnd <= data.count else { return nil }
                if marker == 0xE1 {
                    let end = min(payloadStart + sig.count, data.count)
                    if data.subdata(in: payloadStart..<end).starts(with: sig) {
                        return (i, payloadEnd)
                    }
                }
                i = payloadEnd
            } else {
                return nil
            }
        }
        return nil
    }

    private static func insertionOffset(in data: Data) -> Int {
        var i = 2
        while i + 4 <= data.count {
            guard data[i] == 0xFF else { break }
            let marker = data[i + 1]
            if (marker & 0xF0) == 0xE0 {
                let len = Int(UInt16(data[i + 2]) << 8 | UInt16(data[i + 3]))
                i += 2 + len
            } else {
                break
            }
        }
        return i
    }

    private static func replaceOrInsertXmpApp1(in data: Data, segment: Data) -> Data {
        if let (start, end) = findXmpApp1Segment(in: data) {
            var out = Data()
            out.append(data[0..<start])
            out.append(segment)
            out.append(data[end...])
            return out
        }
        let at = insertionOffset(in: data)
        var out = Data()
        out.append(data[0..<at])
        out.append(segment)
        out.append(data[at...])
        return out
    }

    // MARK: - XMP XML 解析与合并

    public static func parseXmp(_ xml: String) -> XmpData {
        var d = XmpData()
        guard let doc = try? XMLDocument(xmlString: xml) else { return d }
        d.hasXmp = true
        for el in allElements(doc) where el.uri == xmpNamespace {
            if el.localName == "Rating" {
                d.rating = Int(el.stringValue ?? "")
            } else if el.localName == "Label" {
                d.label = el.stringValue
            }
        }
        return d
    }

    /// 新建或合并到已有 XMP 文本，只改 Rating/Label，其余原样保留
    public static func buildMergedXmp(existingXML: String?, rating: Int?, label: String?) throws -> String {
        guard let existing = existingXML else {
            return buildXmpString(rating: rating, label: label)
        }
        guard let doc = try? XMLDocument(xmlString: existing) else {
            throw XMPError.malformedSidecar
        }
        let desc: XMLElement
        if let found = findDescription(in: doc) {
            desc = found
        } else {
            desc = try createDescription(in: doc)
        }
        ensureXmpNamespace(desc)
        setOrRemove(desc, localName: "Rating", value: rating.map(String.init))
        setOrRemove(desc, localName: "Label", value: label)
        return doc.xmlString(options: [.nodePrettyPrint])
    }

    /// 生成全新的标准 XMP 文本（Lightroom 同款结构）
    public static func buildXmpString(rating: Int?, label: String?) -> String {
        var inner = ""
        if let rating {
            inner += "   <xmp:Rating>\(rating)</xmp:Rating>\n"
        }
        if let label {
            inner += "   <xmp:Label>\(escape(label))</xmp:Label>\n"
        }
        return """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="PhotoCull 1.0">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/">
        \(inner)  </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }

    public static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - XML 辅助

    private static func allElements(_ node: XMLNode) -> [XMLElement] {
        var out: [XMLElement] = []
        if let el = node as? XMLElement { out.append(el) }
        for child in node.children ?? [] {
            out.append(contentsOf: allElements(child))
        }
        return out
    }

    private static func findDescription(in doc: XMLDocument) -> XMLElement? {
        allElements(doc).first { $0.localName == "Description" && $0.uri == rdfNamespace }
    }

    private static func createDescription(in doc: XMLDocument) throws -> XMLElement {
        guard let rdf = allElements(doc).first(where: { $0.localName == "RDF" && $0.uri == rdfNamespace })
        else { throw XMPError.noRdfRoot }
        let desc = XMLElement(name: "Description", uri: rdfNamespace)
        desc.addAttribute(XMLNode.attribute(withName: "rdf:about", stringValue: "") as! XMLNode)
        desc.addNamespace(XMLNode.namespace(withName: "xmp", stringValue: xmpNamespace) as! XMLNode)
        rdf.addChild(desc)
        return desc
    }

    private static func ensureXmpNamespace(_ desc: XMLElement) {
        if desc.namespace(forPrefix: "xmp") == nil {
            desc.addNamespace(XMLNode.namespace(withName: "xmp", stringValue: xmpNamespace) as! XMLNode)
        }
    }

    private static func setOrRemove(_ desc: XMLElement, localName: String, value: String?) {
        let existing = (desc.children ?? [])
            .compactMap { $0 as? XMLElement }
            .filter { $0.localName == localName && $0.uri == xmpNamespace }
        if let first = existing.first {
            if let value {
                first.stringValue = value
                for extra in existing.dropFirst() { extra.detach() }
            } else {
                for e in existing { e.detach() }
            }
        } else if let value {
            let el = XMLElement(name: "xmp:" + localName, uri: xmpNamespace)
            el.stringValue = value
            desc.addChild(el)
        }
    }
}

private extension UInt16 {
    var bigEndianBytes: [UInt8] { [UInt8(self >> 8), UInt8(self & 0xFF)] }
}
