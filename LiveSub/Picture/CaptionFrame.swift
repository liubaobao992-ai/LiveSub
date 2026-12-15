import UIKit
import CoreVideo
import CoreText

extension CaptionStyle {
    var background: UIColor {
        switch self {
        case .gray: return UIColor(white: 0.84, alpha: 1)
        case .outline: return .clear
        case .translucent: return UIColor(white: 0.16, alpha: 0.6)
        case .dark: return UIColor(white: 0.065, alpha: 1)
        case .light: return UIColor(white: 0.95, alpha: 1)
        }
    }
}

/// A fixed-size video frame with premultiplied alpha. Coordinates and fonts here are video pixels, not UI points.
/// The image always originates from generated text, never a captured screen.
@MainActor
struct CaptionFrame: Equatable {
    static let width = 960
    let ratio: CaptionRatio
    var height: Int { ratio.height }
    static let gap: CGFloat = 6
    private static let textWidth: CGFloat = 904
    private let renderFactor: CGFloat

    let primary: String
    let secondary: String?
    let scale: CGFloat
    let style: CaptionStyle

    init(primary: String, secondary: String?, scale: Double, style: CaptionStyle,
         ratio: CaptionRatio = .compact, renderWidth: CGFloat = 0) {
        self.ratio = ratio
        // A small window needs larger glyphs. Keep the encoded canvas fixed.
        renderFactor = renderWidth > 0 ? min(1.25, max(0.88, sqrt(640 / renderWidth))) : 1
        func clean(_ value: String) -> String {
            let suffix = value.suffix(256)
            let text = suffix.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return suffix.startIndex == value.startIndex ? text : "…" + text
        }
        self.primary = clean(primary)
        let sub = clean(secondary ?? "")
        self.secondary = sub.isEmpty ? nil : sub
        self.scale = scale.isFinite ? min(1.4, max(0.8, scale)) : 1
        self.style = style
    }

    private var foreground: UIColor { UIColor(white: style == .light ? 0.06 : 1, alpha: 1) }
    private var translationSource: UIColor { UIColor(white: style == .light ? 0.27 : (style.outlined ? 1 : 0.8), alpha: 1) }

    struct Block {
        let text: NSAttributedString
        let height: CGFloat
        let size: CGFloat
    }

    /// Prefer a natural word break. If even the minimum readable size cannot fit, keep the
    /// newest phrase instead of letting a growing hypothesis push the live text offscreen.
    private func block(_ input: String, size: CGFloat, emphasis: Bool, maxHeight: CGFloat) -> Block {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineBreakStrategy = [.pushOut]
        let font = UIFont.systemFont(ofSize: size, weight: emphasis ? .semibold : (self.style.outlined ? .medium : .regular))
        let style: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: paragraph,
            .foregroundColor: emphasis ? foreground : translationSource
        ]
        func measure(_ text: String) -> Block {
            let value = NSAttributedString(string: text, attributes: style)
            let rect = value.boundingRect(
                with: CGSize(width: Self.textWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
            )
            return Block(text: value, height: ceil(rect.height), size: size)
        }
        let full = measure(input)
        guard full.height > maxHeight else { return full }
        var low = 0
        var high = input.count
        while low + 1 < high {
            let mid = (low + high) / 2
            if measure("…" + input.suffix(mid)).height <= maxHeight { low = mid }
            else { high = mid }
        }
        var tail = input.suffix(low)
        if let space = tail.prefix(12).firstIndex(of: " "), tail.count > 15 {
            tail = tail[tail.index(after: space)...]
        }
        return measure("…" + tail)
    }

    func layout() -> [Block] {
        let gap = Self.gap
        let maxHeight = CGFloat(height) - 24
        let minimum: CGFloat = 34
        var size = max(minimum, (secondary == nil ? 66 : 62) * scale * renderFactor)
        while true {
            let atMinimum = size <= minimum
            let subSize = max(24, (size * 0.72).rounded(.down))
            // Reserve just one shaped source row at the floor. The Chinese
            // block can then use all remaining rows, or lend them back.
            let reserve = secondary == nil || !atMinimum ? 0 :
                gap + block("…国Ag", size: subSize, emphasis: false, maxHeight: .infinity).height
            let main = block(primary, size: size, emphasis: true,
                             maxHeight: atMinimum ? maxHeight - reserve : .infinity)
            var lines = [main]
            if let secondary {
                lines.append(block(secondary, size: subSize, emphasis: false,
                                   maxHeight: atMinimum ? maxHeight - gap - main.height : .infinity))
            }
            if atMinimum || lines.reduce(0, { $0 + $1.height }) + (secondary == nil ? 0 : gap) <= maxHeight {
                if secondary == nil, main.height > 2.8 * size, main.height < 4.1 * size {
                    let balanced = balancingThreeLines(main)
                    if !atMinimum && !balanced.text.string.contains("\n") {
                        size = max(minimum, size - 4)
                        continue
                    }
                    return [balanced]
                }
                return lines.map(balancingTwoLines)
            }
            size = max(minimum, size - 4)
        }
    }

    /// Find two breaks using the shaped advances of one Core Text line. Prefer a sentence
    /// boundary when it fits, without leaving an isolated word on the last line.
    private func balancingThreeLines(_ block: Block) -> Block {
        let text = block.text.string
        let line = CTLineCreateWithAttributedString(block.text)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let target = width / 3
        guard target > 0 else { return block }
        func offset(_ index: String.Index) -> CGFloat {
            CTLineGetOffsetForStringIndex(line, index.utf16Offset(in: text), nil)
        }
        // Keep space-delimited words intact, including Korean. For unspaced CJK, use
        // Foundation's local word boundaries instead of estimating a character count.
        let spaced = text.contains(" ")
        var breaks: [(index: String.Index, end: CGFloat, start: CGFloat, bonus: CGFloat)] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, range, _, _ in
            let start = range.lowerBound
            guard start > text.startIndex else { return }
            let previous = text.index(before: start)
            let end = text[previous].isWhitespace ? previous : start
            guard !spaced || end != start, end > text.startIndex else { return }
            let last = text[text.index(before: end)]
            guard !("おご".contains(last) || "がはをにへもの".contains(text[start])) else { return }
            let pause = "。！？.!?；;，、,".contains(last)
            breaks.append((start, offset(end), offset(start), pause ? 0.28 : 0))
        }
        var best: (String.Index, String.Index)?
        var lowest = CGFloat.infinity
        for a in breaks where a.end <= Self.textWidth {
            for b in breaks where b.index > a.index {
                let middle = b.end - a.start
                let tail = width - b.start
                guard max(middle, tail) <= Self.textWidth,
                      min(a.end, middle, tail) >= 0.5 * target else { continue }
                let score = [a.end, middle, tail].reduce(CGFloat.zero) { sum, length in
                    let deviation = (length - target) / target
                    return sum + deviation * deviation
                } - a.bonus - b.bonus
                if score < lowest {
                    lowest = score
                    best = (a.index, b.index)
                }
            }
        }
        guard let (a, b) = best else { return block }
        let value = [text[..<a], text[a..<b], text[b...]]
            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        let result = NSAttributedString(string: value, attributes: block.text.attributes(at: 0, effectiveRange: nil))
        let rect = result.boundingRect(with: CGSize(width: Self.textWidth, height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        guard ceil(rect.height) <= block.height else { return block }
        return Block(text: result, height: ceil(rect.height), size: block.size)
    }

    /// Prefer a nearby pause or word boundary over leaving a short tail on the second line.
    /// Keep the system layout whenever rebalancing would force a third line.
    private func balancingTwoLines(_ block: Block) -> Block {
        guard block.height > 1.7 * block.size, block.height < 2.8 * block.size else { return block }
        let text = block.text.string
        let characters = Array(text)
        let middle = characters.count / 2
        let positions = characters.indices.filter { abs($0 - middle) <= middle / 2 }
            .sorted { abs($0 - middle) < abs($1 - middle) }
        let pauses = positions.filter { i in
            "，。！？；".contains(characters[i]) ||
                (".?!;".contains(characters[i]) && i + 1 < characters.count && characters[i + 1] == " ")
        }
        let spaces = positions.filter { characters[$0] == " " && abs($0 - middle) <= middle / 3 }
        for index in (pauses + spaces).prefix(4) {
            let point = index + 1
            let left = text.prefix(point).trimmingCharacters(in: .whitespaces)
            let right = text.dropFirst(point).trimmingCharacters(in: .whitespaces)
            let balanced = NSAttributedString(string: left + "\n" + right,
                                               attributes: block.text.attributes(at: 0, effectiveRange: nil))
            let rect = balanced.boundingRect(with: CGSize(width: Self.textWidth, height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            if ceil(rect.height) <= block.height {
                return Block(text: balanced, height: ceil(rect.height), size: block.size)
            }
        }
        return block
    }

    func pixels() -> CVPixelBuffer? {
        let options: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        var output: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, Self.width, height, kCVPixelFormatType_32BGRA,
                                  options as CFDictionary, &output) == kCVReturnSuccess,
              let output, CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let address = CVPixelBufferGetBaseAddress(output),
              let context = CGContext(
                data: address, width: Self.width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(output), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: Self.width, height: height)
        if style == .outline || style == .translucent {
            context.clear(bounds)
            context.setLineJoin(.round)
            CVBufferSetAttachment(output, kCVImageBufferAlphaChannelModeKey,
                                  kCVImageBufferAlphaChannelMode_PremultipliedAlpha, .shouldPropagate)
        }
        if style != .outline {
            context.setFillColor(style.background.cgColor)
            context.fill(bounds)
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        let blocks = layout()
        let gap = Self.gap
        let total = blocks.reduce(0) { $0 + $1.height } + CGFloat(blocks.count - 1) * gap
        var y = floor((CGFloat(height) - total) / 2)
        for line in blocks {
            let rect = CGRect(x: (CGFloat(Self.width) - Self.textWidth) / 2, y: y,
                              width: Self.textWidth, height: line.height + 1)
            // Stroke behind the complete white face so fine glyphs keep their full weight.
            if style.outlined {
                let edge = NSMutableAttributedString(attributedString: line.text)
                edge.addAttributes([.strokeWidth: 10.0, .strokeColor: UIColor.black],
                                   range: NSRange(location: 0, length: edge.length))
                edge.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            }
            line.text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            y += line.height + gap
        }
        return output
    }
}
