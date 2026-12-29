import Foundation

/// A 24-bit RGB color produced by ANSI SGR sequences (16/256/truecolor).
public struct ANSIColor: Hashable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Standard xterm 16-color palette (normal 0-7, bright 8-15).
    public static let palette16: [ANSIColor] = [
        ANSIColor(red: 0, green: 0, blue: 0),
        ANSIColor(red: 205, green: 49, blue: 49),
        ANSIColor(red: 13, green: 188, blue: 121),
        ANSIColor(red: 229, green: 229, blue: 16),
        ANSIColor(red: 36, green: 114, blue: 200),
        ANSIColor(red: 188, green: 63, blue: 188),
        ANSIColor(red: 17, green: 168, blue: 205),
        ANSIColor(red: 229, green: 229, blue: 229),
        ANSIColor(red: 102, green: 102, blue: 102),
        ANSIColor(red: 241, green: 76, blue: 76),
        ANSIColor(red: 35, green: 209, blue: 139),
        ANSIColor(red: 245, green: 245, blue: 67),
        ANSIColor(red: 59, green: 142, blue: 234),
        ANSIColor(red: 214, green: 112, blue: 214),
        ANSIColor(red: 41, green: 184, blue: 219),
        ANSIColor(red: 255, green: 255, blue: 255),
    ]

    /// Full xterm 256-color palette: 16 base + 6x6x6 cube + 24 grayscale.
    public static let palette256: [ANSIColor] = {
        var colors = palette16
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        for red in levels {
            for green in levels {
                for blue in levels {
                    colors.append(ANSIColor(red: red, green: green, blue: blue))
                }
            }
        }
        for index in 0..<24 {
            let value = UInt8(8 + index * 10)
            colors.append(ANSIColor(red: value, green: value, blue: value))
        }
        return colors
    }()

    public static func indexed(_ index: Int) -> ANSIColor? {
        guard index >= 0, index < palette256.count else { return nil }
        return palette256[index]
    }
}

/// Complete SGR text style. `nil` foreground/background means the terminal
/// default (label color).
public struct ANSIStyle: Hashable, Sendable {
    public var foreground: ANSIColor?
    public var background: ANSIColor?
    public var bold: Bool = false
    public var dim: Bool = false
    public var italic: Bool = false
    public var underline: Bool = false
    public var strikethrough: Bool = false
    public var inverse: Bool = false

    public init() {}

    public static let plain = ANSIStyle()

    public var isPlain: Bool { self == ANSIStyle.plain }
}

/// A run of text sharing one style.
public struct ANSISpan: Equatable, Sendable {
    public let text: String
    public let style: ANSIStyle

    public init(text: String, style: ANSIStyle) {
        self.text = text
        self.style = style
    }
}

/// ANSI escape sequence parser.
///
/// Supports SGR (16-color, 256-color `38;5;n`, truecolor `38;2;r;g;b`, plus
/// colon-separated variants), resets and all text attributes. Non-SGR CSI,
/// OSC and other two-byte escapes are stripped from the output. Adjacent runs
/// with identical styles are merged so a plain line yields a single span.
public enum ANSIParser {
    public static func parse(_ text: String) -> [ANSISpan] {
        guard !text.isEmpty else { return [] }
        let bytes = Array(text.utf8)
        var spans: [ANSISpan] = []
        var style = ANSIStyle()
        var chunk: [UInt8] = []
        chunk.reserveCapacity(64)

        func flushChunk() {
            guard !chunk.isEmpty else { return }
            let piece = String(decoding: chunk, as: UTF8.self)
            chunk.removeAll(keepingCapacity: true)
            if let last = spans.last, last.style == style {
                spans[spans.count - 1] = ANSISpan(text: last.text + piece, style: style)
            } else {
                spans.append(ANSISpan(text: piece, style: style))
            }
        }

        var index = 0
        let count = bytes.count
        while index < count {
            let byte = bytes[index]
            if byte == 0x1B {
                flushChunk()
                index += 1
                guard index < count else { break }
                let next = bytes[index]
                if next == UInt8(ascii: "[") {
                    index += 1
                    var paramBytes: [UInt8] = []
                    var finalByte: UInt8 = 0
                    while index < count {
                        let current = bytes[index]
                        index += 1
                        if current >= 0x40 && current <= 0x7E {
                            finalByte = current
                            break
                        }
                        paramBytes.append(current)
                    }
                    if finalByte == UInt8(ascii: "m") {
                        let params = String(decoding: paramBytes, as: UTF8.self)
                        applySGR(params, to: &style)
                    }
                } else if next == UInt8(ascii: "]") {
                    // OSC: terminate on BEL or ST (ESC \).
                    index += 1
                    while index < count {
                        let current = bytes[index]
                        if current == 0x07 {
                            index += 1
                            break
                        }
                        if current == 0x1B, index + 1 < count, bytes[index + 1] == UInt8(ascii: "\\") {
                            index += 2
                            break
                        }
                        index += 1
                    }
                } else if next >= 0x20 && next <= 0x2F {
                    // Escape with intermediate bytes (e.g. charset `ESC ( B`):
                    // skip intermediates plus the final byte.
                    index += 1
                    while index < count, bytes[index] >= 0x20 && bytes[index] <= 0x2F {
                        index += 1
                    }
                    if index < count { index += 1 }
                } else {
                    // Two-byte escape: skip the final byte.
                    index += 1
                }
            } else {
                chunk.append(byte)
                index += 1
            }
        }
        flushChunk()
        return spans
    }

    /// Plain text with all ANSI escapes removed.
    public static func strip(_ text: String) -> String {
        parse(text).map(\.text).joined()
    }

    // MARK: SGR

    private static func applySGR(_ params: String, to style: inout ANSIStyle) {
        if params.isEmpty {
            style = ANSIStyle()
            return
        }
        let tokens = params.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token.contains(":") {
                applyColonToken(token, to: &style)
                index += 1
                continue
            }
            let value = token.isEmpty ? 0 : (Int(token) ?? 0)
            switch value {
            case 0:
                style = ANSIStyle()
            case 1:
                style.bold = true
            case 2:
                style.dim = true
            case 3:
                style.italic = true
            case 4:
                style.underline = true
            case 7:
                style.inverse = true
            case 9:
                style.strikethrough = true
            case 22:
                style.bold = false
                style.dim = false
            case 23:
                style.italic = false
            case 24:
                style.underline = false
            case 27:
                style.inverse = false
            case 29:
                style.strikethrough = false
            case 30...37:
                style.foreground = ANSIColor.indexed(value - 30)
            case 39:
                style.foreground = nil
            case 40...47:
                style.background = ANSIColor.indexed(value - 40)
            case 49:
                style.background = nil
            case 90...97:
                style.foreground = ANSIColor.indexed(value - 90 + 8)
            case 100...107:
                style.background = ANSIColor.indexed(value - 100 + 8)
            case 38, 48:
                let isForeground = value == 38
                if index + 1 < tokens.count {
                    let mode = Int(tokens[index + 1]) ?? 0
                    if mode == 5, index + 2 < tokens.count {
                        let colorIndex = Int(tokens[index + 2]) ?? -1
                        if let color = ANSIColor.indexed(colorIndex) {
                            if isForeground {
                                style.foreground = color
                            } else {
                                style.background = color
                            }
                        }
                        index += 3
                        continue
                    } else if mode == 2, index + 4 < tokens.count {
                        let red = UInt8(clamping: Int(tokens[index + 2]) ?? 0)
                        let green = UInt8(clamping: Int(tokens[index + 3]) ?? 0)
                        let blue = UInt8(clamping: Int(tokens[index + 4]) ?? 0)
                        let color = ANSIColor(red: red, green: green, blue: blue)
                        if isForeground {
                            style.foreground = color
                        } else {
                            style.background = color
                        }
                        index += 5
                        continue
                    }
                }
            default:
                break
            }
            index += 1
        }
    }

    /// Handles colon sub-parameter forms such as `38:5:208`, `38:2:r:g:b`
    /// and `38:2::r:g:b` (with an empty colorspace field).
    private static func applyColonToken(_ token: String, to style: inout ANSIStyle) {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        guard let first = parts.first, first == 38 || first == 48 else { return }
        let isForeground = first == 38
        guard parts.count >= 3 else { return }
        let mode = parts[1]
        if mode == 5 {
            if let color = ANSIColor.indexed(parts[2]) {
                if isForeground {
                    style.foreground = color
                } else {
                    style.background = color
                }
            }
        } else if mode == 2 {
            let rgb: [Int]
            if parts.count >= 6 {
                rgb = Array(parts.suffix(3))
            } else if parts.count == 5 {
                rgb = Array(parts[2...4])
            } else {
                return
            }
            guard rgb.count == 3 else { return }
            let color = ANSIColor(
                red: UInt8(clamping: rgb[0]),
                green: UInt8(clamping: rgb[1]),
                blue: UInt8(clamping: rgb[2])
            )
            if isForeground {
                style.foreground = color
            } else {
                style.background = color
            }
        }
    }
}
