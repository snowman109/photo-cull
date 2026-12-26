import Foundation
import SwiftUI

/// 旗标：选 / 拒绝 / 无（与 Lightroom 语义一致）
public enum Flag: Int, Codable, Equatable, Sendable {
    case none = 0
    case pick = 1
    case reject = 2

    public var symbol: String {
        switch self {
        case .pick: return "✓"
        case .reject: return "✗"
        case .none: return ""
        }
    }

    public var tint: Color {
        switch self {
        case .pick: return .white
        case .reject: return .red
        case .none: return .clear
        }
    }
}

/// 色标（Lightroom 兼容：xmp:Label 取值为 Red/Yellow/Green/Blue/Purple）
public enum LabelColor: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case none, red, yellow, green, blue, purple

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "无色标"
        case .red: return "红"
        case .yellow: return "黄"
        case .green: return "绿"
        case .blue: return "蓝"
        case .purple: return "紫"
        }
    }

    public var color: Color {
        switch self {
        case .none: return .clear
        case .red: return .red
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        }
    }

    /// 写入 XMP 的英文值
    public var xmpValue: String? {
        switch self {
        case .none: return nil
        case .red: return "Red"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        }
    }

    public static func fromXMP(_ s: String?) -> LabelColor {
        guard let s = s else { return .none }
        switch s.lowercased() {
        case "red": return .red
        case "yellow": return .yellow
        case "green": return .green
        case "blue": return .blue
        case "purple": return .purple
        default: return .none
        }
    }
}

/// 一张照片的完整状态
public struct PhotoItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String { path }
    public var path: String
    public var fileName: String
    public var folder: String
    public var date: Date
    public var width: Int
    public var height: Int
    public var fileSize: Int64
    public var mtime: Date
    public var flag: Flag = .none
    public var stars: Int = 0
    public var label: LabelColor = .none

    public init(
        path: String, fileName: String, folder: String, date: Date,
        width: Int, height: Int, fileSize: Int64, mtime: Date,
        flag: Flag = .none, stars: Int = 0, label: LabelColor = .none
    ) {
        self.path = path
        self.fileName = fileName
        self.folder = folder
        self.date = date
        self.width = width
        self.height = height
        self.fileSize = fileSize
        self.mtime = mtime
        self.flag = flag
        self.stars = stars
        self.label = label
    }
}
