import CoreGraphics
import Foundation

/// A colour space, read far enough to say what a colour in it looks like.
///
/// The numbers in an `scn` mean nothing by themselves. `1 scn` is white in a
/// grey space and solid ink in a spot-colour one, and a reader that goes by how
/// many numbers there are takes black type set in a spot colour for white. The
/// file's own space is never replaced by what is worked out here: it is for the
/// colour well, and for text that has to be drawn somewhere the space's name
/// can't follow.
indirect enum PDFColorSpace {
    case gray
    case rgb
    case cmyk
    case lab(white: [CGFloat])
    /// A palette: bytes, `components` of them to an entry, in another space.
    case indexed(PDFColorSpace, components: Int, palette: [UInt8])
    /// Spot colours, turned into another space by a function.
    case tint(PDFColorSpace, PDFFunction?)
    case pattern

    static func read(_ value: PDFValue, in file: PDFFile, depth: Int = 0) -> PDFColorSpace? {
        guard depth < 6 else { return nil }
        let resolved = file.resolve(value)
        if let name = resolved.nameValue { return named(name) }

        let parts = resolved.asArray
        guard let kind = parts.first.flatMap({ file.resolve($0).nameValue }) else { return nil }
        func part(_ index: Int) -> PDFValue {
            index < parts.count ? file.resolve(parts[index]) : .null
        }

        switch kind {
        case "ICCBased":
            switch file.resolve(part(1).streamValue?.dictionary["N"]).intValue {
            case 1: return .gray
            case 4: return .cmyk
            default: return .rgb
            }
        case "Lab":
            let white = file.resolve(part(1).dictionaryValue?["WhitePoint"]).asArray
                .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            return .lab(white: white.count == 3 ? white : [0.9505, 1, 1.089])
        case "Indexed", "I":
            guard let base = read(part(1), in: file, depth: depth + 1) else { return nil }
            let palette = part(3).stringBytes ?? part(3).streamValue.flatMap { file.decode($0) }
            return .indexed(base, components: base.componentCount, palette: [UInt8](palette ?? Data()))
        case "Separation", "DeviceN":
            guard let base = read(part(2), in: file, depth: depth + 1) else { return nil }
            return .tint(base, PDFFunction.read(part(3), in: file))
        case "Pattern":
            return .pattern
        default:
            return named(kind)
        }
    }

    static func named(_ name: String) -> PDFColorSpace? {
        switch name {
        case "DeviceGray", "CalGray", "G": .gray
        case "DeviceRGB", "CalRGB", "RGB": .rgb
        case "DeviceCMYK", "CMYK": .cmyk
        case "Pattern": .pattern
        default: nil
        }
    }

    private var componentCount: Int {
        switch self {
        case .gray, .indexed: 1
        case .rgb, .lab: 3
        case .cmyk: 4
        case .tint, .pattern: 1
        }
    }

    /// What some components look like. Nil for a pattern, which is not a colour.
    func color(_ values: [CGFloat]) -> PDFColor? {
        switch self {
        case .gray:
            return values.first.map { .gray($0) }
        case .rgb:
            return values.count >= 3 ? PDFColor(red: values[0], green: values[1], blue: values[2]) : nil
        case .cmyk:
            return values.count >= 4 ? .cmyk(values[0], values[1], values[2], values[3]) : nil
        case let .lab(white):
            return values.count >= 3 ? Self.lab(values, white: white) : nil
        case let .indexed(base, components, palette):
            guard let index = values.first.map({ Int($0) }), index >= 0,
                  (index + 1) * components <= palette.count
            else { return nil }
            return base.color(palette[index * components ..< (index + 1) * components].map { CGFloat($0) / 255 })
        case let .tint(base, function):
            if let out = function?.evaluate(values), let color = base.color(out) { return color }
            // A function this doesn't run. More ink is darker, whatever the ink.
            return .gray(1 - min(1, max(0, values.max() ?? 1)))
        case .pattern:
            return nil
        }
    }

    /// The colour a space starts out in, before any `sc`.
    var initial: PDFColor {
        switch self {
        case .tint: color([1]) ?? .black
        case .indexed: color([0]) ?? .black
        default: .black
        }
    }

    private static func lab(_ values: [CGFloat], white: [CGFloat]) -> PDFColor {
        let m = (values[0] + 16) / 116
        func g(_ x: CGFloat) -> CGFloat { x >= 6.0 / 29 ? x * x * x : 108.0 / 841 * (x - 4.0 / 29) }
        let x = white[0] * g(m + values[1] / 500), y = white[1] * g(m), z = white[2] * g(m - values[2] / 200)
        func channel(_ linear: CGFloat) -> CGFloat {
            let v = min(1, max(0, linear))
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        }
        return PDFColor(
            red: channel(3.2406 * x - 1.5372 * y - 0.4986 * z),
            green: channel(-0.9689 * x + 1.8758 * y + 0.0415 * z),
            blue: channel(0.0557 * x - 0.2040 * y + 1.0570 * z)
        )
    }
}

/// The function types a spot colour is defined with, except the PostScript one.
indirect enum PDFFunction {
    case exponential(c0: [CGFloat], c1: [CGFloat], power: CGFloat)
    case stitched([PDFFunction], bounds: [CGFloat], encode: [CGFloat], domain: [CGFloat])
    /// One input, evenly spaced samples, already decoded.
    case sampled([[CGFloat]], domain: [CGFloat])

    static func read(_ value: PDFValue, in file: PDFFile, depth: Int = 0) -> PDFFunction? {
        guard depth < 4 else { return nil }
        let resolved = file.resolve(value)
        guard let dictionary = resolved.streamValue?.dictionary ?? resolved.dictionaryValue else { return nil }
        func numbers(_ key: String) -> [CGFloat] {
            file.resolve(dictionary[key]).asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        }
        let domain = numbers("Domain").count >= 2 ? numbers("Domain") : [0, 1]

        switch file.resolve(dictionary["FunctionType"]).intValue {
        case 2:
            let c0 = numbers("C0"), c1 = numbers("C1")
            return .exponential(
                c0: c0.isEmpty ? [0] : c0, c1: c1.isEmpty ? [1] : c1,
                power: file.resolve(dictionary["N"]).doubleValue.map { CGFloat($0) } ?? 1
            )
        case 3:
            let parts = file.resolve(dictionary["Functions"]).asArray
                .compactMap { read($0, in: file, depth: depth + 1) }
            let bounds = numbers("Bounds"), encode = numbers("Encode")
            guard !parts.isEmpty, bounds.count == parts.count - 1, encode.count >= parts.count * 2 else { return nil }
            return .stitched(parts, bounds: bounds, encode: encode, domain: domain)
        case 0:
            guard domain.count == 2, let stream = resolved.streamValue, let data = file.decode(stream),
                  let count = numbers("Size").first.map({ Int($0) }), count > 0,
                  file.resolve(dictionary["BitsPerSample"]).intValue == 8
            else { return nil }
            let range = numbers("Range")
            let decode = numbers("Decode").count == range.count ? numbers("Decode") : range
            let outputs = range.count / 2
            let bytes = [UInt8](data)
            guard outputs > 0, bytes.count >= count * outputs else { return nil }
            return .sampled((0 ..< count).map { sample in
                (0 ..< outputs).map { output in
                    let low = decode[output * 2], high = decode[output * 2 + 1]
                    return low + CGFloat(bytes[sample * outputs + output]) / 255 * (high - low)
                }
            }, domain: domain)
        default:
            return nil
        }
    }

    func evaluate(_ inputs: [CGFloat]) -> [CGFloat]? {
        // Several inks at once need a table with several dimensions, or a
        // program. One ink is what text is set in.
        guard inputs.count == 1, let input = inputs.first else { return nil }
        switch self {
        case let .exponential(c0, c1, power):
            let t = pow(min(1, max(0, input)), power)
            return zip(c0, c1).map { $0 + t * ($1 - $0) }
        case let .stitched(parts, bounds, encode, domain):
            let x = min(domain[1], max(domain[0], input))
            let index = bounds.firstIndex { x < $0 } ?? parts.count - 1
            let low = index == 0 ? domain[0] : bounds[index - 1]
            let high = index == bounds.count ? domain[1] : bounds[index]
            let from = encode[index * 2], to = encode[index * 2 + 1]
            return parts[index].evaluate([high > low ? from + (x - low) / (high - low) * (to - from) : from])
        case let .sampled(samples, domain):
            guard domain[1] > domain[0] else { return samples.last }
            let x = (min(domain[1], max(domain[0], input)) - domain[0]) / (domain[1] - domain[0])
                * CGFloat(samples.count - 1)
            let low = Int(x), high = min(low + 1, samples.count - 1)
            return zip(samples[low], samples[high]).map { $0 + (x - CGFloat(low)) * ($1 - $0) }
        }
    }
}
