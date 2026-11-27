import Foundation

// 文字识别的数据契约。实现（Apple Vision）在感知层：后台抽取与交互式屏幕读取共用同一个识别器。

/// 一行文字在图像中的位置。归一化到 0–1，**原点在左上角**（与界面和图像像素的方向一致；Vision 的原点在左下角，由识别器换算）。
public struct OCRBox: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct OCRLine: Codable, Sendable, Equatable {
    public let text: String
    public let confidence: Float
    /// 识别器给不出位置时为 nil（旧数据、测试替身）。
    public let box: OCRBox?

    public init(text: String, confidence: Float, box: OCRBox? = nil) {
        self.text = text
        self.confidence = confidence
        self.box = box
    }
}

public struct OCRResult: Sendable, Equatable {
    /// 从上到下、从左到右排列。
    public let lines: [OCRLine]

    public init(lines: [OCRLine]) {
        self.lines = lines
    }

    public var text: String { lines.map(\.text).joined(separator: "\n") }

    public var meanConfidence: Double {
        guard !lines.isEmpty else { return 0 }
        return lines.map { Double($0.confidence) }.reduce(0, +) / Double(lines.count)
    }
}

public protocol TextRecognizer: Sendable {
    func recognize(jpeg: Data) async throws -> OCRResult
}
