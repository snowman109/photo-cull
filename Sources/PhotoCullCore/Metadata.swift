import Foundation
import ImageIO

/// 用系统 ImageIO 读取照片的拍摄日期与像素尺寸（原生支持 CR3/NEF/ARW/RAF/DNG 等 RAW 与 JPEG/HEIC）
public enum PhotoMetadata {
    public static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.timeZone = .current
        return f
    }()

    public static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "tif", "tiff", "png", "heic", "heif", "bmp", "gif",
        "cr3", "cr2", "nef", "nrw", "arw", "raf", "dng", "orf", "rw2",
        "pef", "srw", "x3f", "3fr", "iiq", "erf", "mef", "mrw", "rwk",
        "srf", "kdc", "dcr", "raw", "gpr",
    ]

    public static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// 一次 ImageIO 调用同时取拍摄日期与像素尺寸（扫描时每张文件只打开一次）
    /// 拍摄日期：EXIF DateTimeOriginal → DateTimeDigitized → nil（调用方用 mtime 兜底）
    public static func readInfo(for url: URL) -> (date: Date?, width: Int, height: Int) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return (nil, 0, 0) }
        var date: Date?
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            if let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                date = exifDateFormatter.date(from: s)
            }
            if date == nil, let s = exif[kCGImagePropertyExifDateTimeDigitized] as? String {
                date = exifDateFormatter.date(from: s)
            }
        }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        return (date, w, h)
    }

    /// 拍摄日期：EXIF DateTimeOriginal → DateTimeDigitized → 文件修改时间
    public static func captureDate(for url: URL) -> Date? {
        readInfo(for: url).date
    }

    /// 像素尺寸
    public static func pixelSize(for url: URL) -> (Int, Int)? {
        let info = readInfo(for: url)
        guard info.width > 0, info.height > 0 else { return nil }
        return (info.width, info.height)
    }
}
