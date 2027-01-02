import CoreGraphics
import Foundation
import ImageIO
import Vision
import CPMDiveCore
import CPMDiveRuntime

/// 基于 macOS 原生 Vision 框架（零第三方依赖）对截屏执行中英文精确文字定位，
/// 返回屏幕全局左上原点坐标系下的像素级文字边界框，覆盖系统设置、桌面图标、自绘 UI 与图片文字。
public enum ScreenTextOCR: Sendable {
    public static func recognize(in frame: ScreenFrame, maxObservations: Int = 160) -> [ScreenTextObservation] {
        guard let source = CGImageSourceCreateWithData(frame.image.data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return [] }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.minimumTextHeight = 0.008

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        let results = request.results ?? []
        let display = frame.frameInPoints
        var items: [ScreenTextObservation] = []
        items.reserveCapacity(min(results.count, maxObservations))

        for observation in results {
            guard let top = observation.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let rect = screenRect(fromVisionBoundingBox: observation.boundingBox, in: display)
            guard rect.size.width >= 6, rect.size.height >= 6 else { continue }
            let id = "ocr\(items.count + 1)"
            items.append(ScreenTextObservation(id: id, text: text, frame: rect))
            if items.count >= maxObservations { break }
        }
        return items
    }

    /// Vision 的 `boundingBox` 原点在图像左下角（0...1），换算为屏幕全局左上原点逻辑坐标。
    public static func screenRect(fromVisionBoundingBox box: CGRect, in displayFrame: Rect) -> Rect {
        let x = displayFrame.minX + Double(box.minX) * displayFrame.size.width
        let y = displayFrame.minY + (1.0 - Double(box.maxY)) * displayFrame.size.height
        let width = Double(box.width) * displayFrame.size.width
        let height = Double(box.height) * displayFrame.size.height
        return Rect(x: x, y: y, width: max(8, width), height: max(8, height))
    }
}
