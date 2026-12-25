import Foundation

/// One operation from a content stream: its operands, its operator, and where
/// it sits in the bytes.
///
/// The byte range is the point of this type. Core Graphics will walk a content
/// stream and hand back the same operands through `CGPDFScanner`, but it never
/// says *where* they were, and an edit that can't find the operators it is
/// replacing has to rewrite the entire page instead of the line that changed.
struct PDFOperation {
    var operands: [PDFValue]
    var name: String
    /// From the first operand through the end of the operator.
    var range: Range<Int>
}

enum PDFContentStream {
    /// The marker left where an inline image was, so the writer can copy those
    /// bytes across untouched rather than try to re-emit them.
    static let inlineImage = "BI…EI"

    static func parse(_ bytes: [UInt8]) -> [PDFOperation] {
        var operations: [PDFOperation] = []
        var parser = PDFObjectParser(bytes)
        var operands: [PDFValue] = []
        var operandStart: Int?

        while true {
            parser.lexer.skipWhitespace()
            let tokenStart = parser.lexer.index
            guard let token = parser.lexer.next() else { break }

            if case let .keyword(word) = token {
                switch word {
                // Keywords that are operands, not operators.
                case "true": operands.append(.bool(true)); operandStart = operandStart ?? tokenStart; continue
                case "false": operands.append(.bool(false)); operandStart = operandStart ?? tokenStart; continue
                case "null": operands.append(.null); operandStart = operandStart ?? tokenStart; continue

                case "BI":
                    // Inline image data is raw bytes that can hold anything the
                    // lexer would otherwise try to read as syntax.
                    let end = endOfInlineImage(bytes, from: parser.lexer.index)
                    operations.append(PDFOperation(
                        operands: [],
                        name: inlineImage,
                        range: (operandStart ?? tokenStart) ..< end
                    ))
                    parser.lexer.seek(to: end)
                    operands.removeAll(keepingCapacity: true)
                    operandStart = nil
                    continue

                default:
                    break
                }

                operations.append(PDFOperation(
                    operands: operands,
                    name: word,
                    range: (operandStart ?? tokenStart) ..< parser.lexer.index
                ))
                operands.removeAll(keepingCapacity: true)
                operandStart = nil
                continue
            }

            if operandStart == nil { operandStart = tokenStart }
            guard let value = parser.parseValue(startingWith: token) else {
                // Nothing an operand can be. Drop what was collecting rather
                // than attach it to whichever operator turns up next.
                operands.removeAll(keepingCapacity: true)
                operandStart = nil
                continue
            }
            operands.append(value)

            // An operator takes at most six operands; anything longer is a
            // malformed stream, and holding the whole file in `operands` is how
            // that turns into a memory problem.
            if operands.count > 32 {
                operands.removeFirst(operands.count - 32)
            }
        }
        return operations
    }

    /// Finds the end of `BI … ID <bytes> EI`.
    ///
    /// The data after `ID` is unencoded and may contain `EI` itself, so the end
    /// is the first one that stands alone as a token: whitespace before it, and
    /// nothing word-like after.
    private static func endOfInlineImage(_ bytes: [UInt8], from index: Int) -> Int {
        var lexer = PDFLexer(bytes, at: index)
        var dataStart: Int?

        while let token = lexer.next() {
            guard case let .keyword(word) = token else { continue }
            if word == "ID" {
                // Exactly one whitespace byte separates `ID` from the data.
                dataStart = min(lexer.index + 1, bytes.count)
                break
            }
            if word == "EI" { return lexer.index }
        }
        guard var probe = dataStart else { return bytes.count }

        while probe + 1 < bytes.count {
            if bytes[probe] == 0x45, bytes[probe + 1] == 0x49, // "EI"
               probe > 0, PDFLexer.isWhitespace(bytes[probe - 1]),
               probe + 2 >= bytes.count || !PDFLexer.isRegular(bytes[probe + 2]) {
                return probe + 2
            }
            probe += 1
        }
        return bytes.count
    }
}
