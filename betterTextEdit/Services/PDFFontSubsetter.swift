import CoreGraphics
import Foundation

/// Cuts a font program down to the glyphs a document draws with, so a
/// one-word edit does not carry the whole face along.
///
/// The fonts already in a PDF are subsets, and the ones this app writes should
/// be too. Helvetica is 0.4 MB, Hiragino Sans 7 MB, PingFang 56 MB, and a save
/// that substitutes one of them would otherwise embed the lot — a 19 KB file
/// became 227 KB for one retyped paragraph. Acrobat subsets on every edit, and
/// its font panel tells the reader which fonts are subsets by the six-letter
/// tag in front of their names.
///
/// Glyph ids are never renumbered. The text strings already written are glyph
/// ids under Identity-H, `/W` is keyed by them, and a composite glyph names
/// its components by them. So an unused glyph is *emptied* rather than removed:
/// the font keeps its glyph count, every id still resolves, and the ones the
/// page never draws resolve to nothing.
enum PDFFontSubsetter {
    /// A cut-down font program and the tag that marks it as one.
    struct Subset {
        var data: Data
        /// Six uppercase letters, to go in front of the font's name as
        /// `TAG+Name` wherever the name is written.
        var tag: String
    }

    /// Subsets an `sfnt` font — TrueType outlines or an `OTTO` wrapping CFF —
    /// to the glyphs given, plus glyph 0 and whatever those glyphs are built
    /// from.
    ///
    /// Nil means the program is not one this can cut safely, and the caller
    /// should embed it whole. A bigger file is a lesser wrong than a glyph
    /// that points past the end of a table, so every parse failure along the
    /// way is a refusal rather than a best effort.
    static func subset(_ program: Data, name: String, glyphs: Set<CGGlyph>) -> Subset? {
        guard let font = SFNT(data: program) else { return nil }
        let kept = Set(glyphs.map(Int.init)).union([0])
        let tables = font.isCFF
            ? CFFSubset.tables(of: font, keeping: kept)
            : TrueTypeSubset.tables(of: font, keeping: kept)
        guard let tables else { return nil }
        return Subset(data: assemble(tables, isCFF: font.isCFF), tag: tag(for: name, glyphs: glyphs))
    }

    /// The glyphs a TrueType composite is drawn from, for a caller that wants
    /// to know what a subset must carry along. Empty for a simple glyph, an
    /// empty one, or a font whose outlines are not TrueType.
    static func componentGlyphs(of glyph: CGGlyph, in program: Data) -> [CGGlyph] {
        guard let font = SFNT(data: program), !font.isCFF,
              let outlines = TrueTypeSubset.Outlines(font)
        else { return [] }
        return TrueTypeSubset.components(of: outlines.outline(Int(glyph))).map { CGGlyph(truncatingIfNeeded: $0) }
    }

    // MARK: - The subset tag

    /// Six uppercase letters that make `ABCDEF+Helvetica` a different font
    /// from `GHIJKL+Helvetica`.
    ///
    /// A reader that merges fonts of one name — Acrobat does, when it
    /// combines pages — must not treat two subsets holding different glyphs
    /// as the same font, and the tag is what keeps them apart. It is derived
    /// from the name and the glyph set rather than drawn at random so that
    /// saving the same edit twice writes the same bytes.
    static func tag(for name: String, glyphs: Set<CGGlyph>) -> String {
        // FNV-1a, then a final stir so that six successive remainders read
        // different parts of the hash rather than its lowest bits six times.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        for byte in name.utf8 { mix(byte) }
        for glyph in glyphs.sorted() {
            mix(UInt8(truncatingIfNeeded: glyph >> 8))
            mix(UInt8(truncatingIfNeeded: glyph))
        }
        hash ^= hash >> 33
        hash = hash &* 0xFF51_AFD7_ED55_8CCD
        hash ^= hash >> 33

        var letters = ""
        for _ in 0 ..< 6 {
            letters.append(Character(UnicodeScalar(UInt8(65 + hash % 26))))
            hash /= 26
        }
        return letters
    }

    // MARK: - sfnt files

    /// Table tags, as the four bytes read big-endian.
    enum Tag {
        static let cff: UInt32 = 0x4346_4620 // 'CFF '
        static let cvt: UInt32 = 0x6376_7420 // 'cvt '
        static let fpgm: UInt32 = 0x6670_676D // 'fpgm'
        static let glyf: UInt32 = 0x676C_7966 // 'glyf'
        static let head: UInt32 = 0x6865_6164 // 'head'
        static let hhea: UInt32 = 0x6868_6561 // 'hhea'
        static let hmtx: UInt32 = 0x686D_7478 // 'hmtx'
        static let loca: UInt32 = 0x6C6F_6361 // 'loca'
        static let maxp: UInt32 = 0x6D61_7870 // 'maxp'
        static let prep: UInt32 = 0x7072_6570 // 'prep'
    }

    /// A font file taken apart into its tables.
    struct SFNT {
        var tables: [UInt32: Data]
        var isCFF: Bool

        init?(data: Data) {
            let bytes = Bytes(data)
            guard let version = bytes.u32(0), let count = bytes.u16(4) else { return nil }
            // 0x00010000 and 'true' are TrueType; 'OTTO' is CFF in an OpenType wrapper.
            guard version == 0x0001_0000 || version == 0x7472_7565 || version == 0x4F54_544F else { return nil }

            var tables: [UInt32: Data] = [:]
            for index in 0 ..< Int(count) {
                let entry = 12 + 16 * index
                guard let tag = bytes.u32(entry),
                      let offset = bytes.u32(entry + 8).map(Int.init),
                      let length = bytes.u32(entry + 12).map(Int.init),
                      let table = bytes.slice(offset ..< offset + length)
                else { return nil }
                tables[tag] = Data(table)
            }
            let hasGlyf = tables[Tag.glyf] != nil
            let hasCFF = tables[Tag.cff] != nil
            guard hasGlyf || hasCFF else { return nil }
            self.tables = tables
            isCFF = hasCFF && !hasGlyf
        }
    }

    /// Puts tables back together as a font file, with the checksums a
    /// validator will look at.
    ///
    /// This is the one place an `sfnt` is written, for the full program and
    /// the subset alike, so the two cannot drift apart in how they pad or sum.
    static func assemble(_ tables: [(tag: UInt32, data: Data)], isCFF: Bool) -> Data {
        // The directory has to be sorted by tag for binary search to work, and
        // the `head` table's own checksum is taken with its adjustment field
        // zeroed, because that field is about to be overwritten with a value
        // that depends on every other byte.
        let sorted = tables
            .map { entry -> (tag: UInt32, data: Data) in
                guard entry.tag == Tag.head, entry.data.count >= 12 else { return entry }
                var head = entry.data
                head.replaceSubrange(head.startIndex + 8 ..< head.startIndex + 12, with: [0, 0, 0, 0])
                return (entry.tag, head)
            }
            .sorted { $0.tag < $1.tag }

        var out = [UInt8]()
        let numTables = UInt16(truncatingIfNeeded: sorted.count)
        var entrySelector: UInt16 = 0
        while (1 << (entrySelector + 1)) <= numTables { entrySelector += 1 }
        let searchRange = UInt16(truncatingIfNeeded: (1 << Int(entrySelector)) * 16)

        out.append32(isCFF ? 0x4F54_544F : 0x0001_0000)
        out.append16(numTables)
        out.append16(searchRange)
        out.append16(entrySelector)
        out.append16(numTables &* 16 &- searchRange)

        var offset = 12 + 16 * sorted.count
        var directory = [UInt8]()
        var body = [UInt8]()
        var headOffset: Int?

        for entry in sorted {
            if entry.tag == Tag.head { headOffset = offset }
            directory.append32(entry.tag)
            directory.append32(checksum(entry.data))
            directory.append32(UInt32(truncatingIfNeeded: offset))
            directory.append32(UInt32(truncatingIfNeeded: entry.data.count))

            body.append(contentsOf: entry.data)
            // Every table starts on a four-byte boundary, and the file ends on
            // one, so the padding is never more than three bytes.
            let padding = (4 - entry.data.count % 4) % 4
            body.append(contentsOf: [UInt8](repeating: 0, count: padding))
            offset += entry.data.count + padding
        }

        out.append(contentsOf: directory)
        out.append(contentsOf: body)

        // `head.checkSumAdjustment` makes the whole file sum to a constant.
        if let headOffset, headOffset + 12 <= out.count {
            let adjustment = 0xB1B0_AFBA &- checksum(out)
            out[headOffset + 8] = UInt8(truncatingIfNeeded: adjustment >> 24)
            out[headOffset + 9] = UInt8(truncatingIfNeeded: adjustment >> 16)
            out[headOffset + 10] = UInt8(truncatingIfNeeded: adjustment >> 8)
            out[headOffset + 11] = UInt8(truncatingIfNeeded: adjustment)
        }
        return Data(out)
    }

    /// The `sfnt` checksum: the sum of the bytes read as big-endian words,
    /// with the tail padded out to a whole word.
    static func checksum(_ data: some Collection<UInt8>) -> UInt32 {
        var sum: UInt32 = 0
        var word: UInt32 = 0
        var filled = 0
        for byte in data {
            word = word << 8 | UInt32(byte)
            filled += 1
            if filled == 4 {
                sum = sum &+ word
                word = 0
                filled = 0
            }
        }
        if filled > 0 { sum = sum &+ word << (8 * UInt32(4 - filled)) }
        return sum
    }

    // MARK: - TrueType

    /// Rebuilds `glyf` and `loca` around the glyphs in use.
    ///
    /// What stays is what the PDF specification lists for an embedded
    /// TrueType program — `head hhea hmtx maxp glyf loca`, with `cvt fpgm
    /// prep` when the font has them, because the hinting programs refer to
    /// each other and a glyph's instructions would fault without them. What
    /// goes is everything a CIDFontType2 with an identity `CIDToGIDMap` never
    /// consults: `cmap` and `post` (the code *is* the glyph id), `name` and
    /// `OS/2` (the descriptor says all of that), the layout tables (`GSUB
    /// GPOS GDEF kern morx`, since the text is already positioned), and the
    /// device metrics (`hdmx LTSH VDMX`), which only speed up screen rendering
    /// at sizes the font was hinted for.
    enum TrueTypeSubset {
        /// `glyf` read through `loca`.
        struct Outlines {
            let glyf: Bytes
            let offsets: [Int]
            let isLong: Bool
            var count: Int { offsets.count - 1 }

            init?(_ font: SFNT) {
                guard let headData = font.tables[Tag.head], let maxpData = font.tables[Tag.maxp],
                      let locaData = font.tables[Tag.loca], let glyfData = font.tables[Tag.glyf]
                else { return nil }
                let head = Bytes(headData)
                let maxp = Bytes(maxpData)
                guard headData.count >= 54, let format = head.i16(50), format == 0 || format == 1,
                      let glyphCount = maxp.u16(4)
                else { return nil }

                let loca = Bytes(locaData)
                var offsets: [Int] = []
                offsets.reserveCapacity(Int(glyphCount) + 1)
                for index in 0 ... Int(glyphCount) {
                    if format == 1 {
                        guard let offset = loca.u32(index * 4) else { return nil }
                        offsets.append(Int(offset))
                    } else {
                        guard let offset = loca.u16(index * 2) else { return nil }
                        offsets.append(Int(offset) * 2)
                    }
                }
                glyf = Bytes(glyfData)
                self.offsets = offsets
                isLong = format == 1
            }

            /// A glyph's bytes, or nothing for an empty glyph — and nothing
            /// for one whose `loca` entries point outside `glyf`, which is a
            /// glyph no renderer could draw either.
            func outline(_ glyph: Int) -> ArraySlice<UInt8> {
                guard glyph >= 0, glyph + 1 < offsets.count else { return [] }
                let start = offsets[glyph], end = offsets[glyph + 1]
                guard end > start, end <= glyf.count else { return [] }
                return glyf.raw[start ..< end]
            }
        }

        static func tables(of font: SFNT, keeping glyphs: Set<Int>) -> [(tag: UInt32, data: Data)]? {
            guard let outlines = Outlines(font),
                  let head = font.tables[Tag.head], let hhea = font.tables[Tag.hhea],
                  let hmtx = font.tables[Tag.hmtx], let maxp = font.tables[Tag.maxp]
            else { return nil }

            // A composite is drawn from other glyphs, which are then in use
            // too, however deep the nesting goes. The set stops the walk on a
            // font whose composites refer to each other in a circle.
            var kept = Set<Int>()
            var pending = glyphs.filter { $0 < outlines.count }
            pending.insert(0)
            while let glyph = pending.popFirst() {
                guard kept.insert(glyph).inserted else { continue }
                for component in components(of: outlines.outline(glyph)) where component < outlines.count {
                    pending.insert(component)
                }
            }

            var glyf = [UInt8]()
            var offsets = [Int]()
            offsets.reserveCapacity(outlines.count + 1)
            for glyph in 0 ..< outlines.count {
                offsets.append(glyf.count)
                guard kept.contains(glyph) else { continue }
                glyf.append(contentsOf: outlines.outline(glyph))
                // Aligned to four rather than the two the short format needs,
                // so the same bytes are right for either `loca`.
                glyf.append(contentsOf: [UInt8](repeating: 0, count: (4 - glyf.count % 4) % 4))
            }
            offsets.append(glyf.count)

            // The short format stores half-offsets in sixteen bits and so
            // reaches 128 KB of `glyf`; past that the long format is the only
            // one that can say where the glyphs are.
            let long = outlines.isLong || glyf.count > 0x1_FFFE
            var loca = [UInt8]()
            for offset in offsets {
                if long {
                    loca.append32(UInt32(truncatingIfNeeded: offset))
                } else {
                    loca.append16(UInt16(truncatingIfNeeded: offset / 2))
                }
            }
            var newHead = head
            if long != outlines.isLong {
                newHead.replaceSubrange(newHead.startIndex + 50 ..< newHead.startIndex + 52, with: [0, 1])
            }

            var out: [(tag: UInt32, data: Data)] = [
                (Tag.head, newHead), (Tag.hhea, hhea), (Tag.hmtx, hmtx), (Tag.maxp, maxp),
                (Tag.glyf, Data(glyf)), (Tag.loca, Data(loca)),
            ]
            for tag in [Tag.cvt, Tag.fpgm, Tag.prep] {
                if let table = font.tables[tag] { out.append((tag, table)) }
            }
            return out
        }

        /// The glyphs a composite refers to. A simple glyph, or an empty one,
        /// refers to none.
        static func components(of outline: ArraySlice<UInt8>) -> [Int] {
            let bytes = Bytes(Array(outline))
            guard let contours = bytes.i16(0), contours < 0 else { return [] }

            var out: [Int] = []
            var position = 10
            while let flags = bytes.u16(position), let index = bytes.u16(position + 2) {
                out.append(Int(index))
                position += 4
                position += flags & 0x0001 != 0 ? 4 : 2 // ARG_1_AND_2_ARE_WORDS
                if flags & 0x0008 != 0 { // WE_HAVE_A_SCALE
                    position += 2
                } else if flags & 0x0040 != 0 { // WE_HAVE_AN_X_AND_Y_SCALE
                    position += 4
                } else if flags & 0x0080 != 0 { // WE_HAVE_A_TWO_BY_TWO
                    position += 8
                }
                guard flags & 0x0020 != 0 else { break } // MORE_COMPONENTS
            }
            return out
        }
    }

    // MARK: - CFF

    /// Hollows the charstrings of the glyphs not in use.
    ///
    /// A CFF font is a chain of structures located by absolute offsets written
    /// into its Top DICT, and shrinking the CharStrings moves everything after
    /// them. So the font is laid out afresh: the front matter is copied as it
    /// was, every structure the Top DICT points at follows in a known order,
    /// and the Top DICT is re-encoded with every offset as a five-byte integer
    /// — whose length does not depend on its value, which is what lets the
    /// offsets be settled after the layout rather than before it.
    ///
    /// A CID-keyed font adds a second level: each Font DICT in the FDArray
    /// names a Private DICT by absolute offset too, and gets the same
    /// treatment. Local subroutines are reached from their Private DICT by a
    /// *relative* offset, so a Private DICT and its subroutines move together
    /// as one block and that offset stays true.
    enum CFFSubset {
        static func tables(of font: SFNT, keeping glyphs: Set<Int>) -> [(tag: UInt32, data: Data)]? {
            guard let cff = font.tables[Tag.cff],
                  let head = font.tables[Tag.head], let hhea = font.tables[Tag.hhea],
                  let hmtx = font.tables[Tag.hmtx], let maxp = font.tables[Tag.maxp],
                  let cut = CFF(bytes: Bytes(cff)).subset(keeping: glyphs)
            else { return nil }
            return [(Tag.cff, cut), (Tag.head, head), (Tag.hhea, hhea), (Tag.hmtx, hmtx), (Tag.maxp, maxp)]
        }
    }

    /// Just enough of the Compact Font Format to move its parts around.
    struct CFF {
        let bytes: Bytes

        /// An INDEX: where each item lies, and the whole extent.
        struct Index {
            var items: [Range<Int>]
            var range: Range<Int>
        }

        /// One operator with its operands, as written.
        struct Entry {
            /// The operator, with the two-byte escaped ones as 1200 + second byte.
            var op: Int
            var operands: [Operand]
        }

        struct Operand {
            /// The bytes as they were, so anything not rewritten is copied
            /// exactly — a real number in particular has no canonical encoding.
            var raw: [UInt8]
            /// The value, when it is an integer.
            var value: Int?
        }

        // Operators this rewrites or needs to read.
        private enum Op {
            static let charset = 15
            static let encoding = 16
            static let charStrings = 17
            static let privateDict = 18
            static let subrs = 19
            static let charstringType = 1206
            static let ros = 1230
            static let fdArray = 1236
            static let fdSelect = 1237
        }

        func subset(keeping glyphs: Set<Int>) -> Data? {
            guard let headerSize = bytes.u8(2).map(Int.init), headerSize >= 4,
                  let header = bytes.slice(0 ..< headerSize),
                  let names = index(at: headerSize),
                  let tops = index(at: names.range.upperBound), tops.items.count == 1,
                  let strings = index(at: tops.range.upperBound),
                  let globalSubrs = index(at: strings.range.upperBound),
                  let top = dict(tops.items[0])
            else { return nil }

            func operand(_ op: Int, _ position: Int = 0) -> Int? {
                guard let entry = top.first(where: { $0.op == op }), position < entry.operands.count
                else { return nil }
                return entry.operands[position].value
            }

            // Type 1 charstrings in a CFF are a thing the format allows and
            // nothing produces; `endchar` is the same byte in both, but this
            // has only been checked against Type 2.
            if let type = operand(Op.charstringType), type != 2 { return nil }
            guard let charStringsOffset = operand(Op.charStrings),
                  let charStrings = index(at: charStringsOffset)
            else { return nil }
            let glyphCount = charStrings.items.count
            let isCID = top.contains { $0.op == Op.ros }

            // Which Top DICT operators get new offsets. Decided first, because
            // the re-encoded Top DICT's length — and so where everything after
            // it lands — depends on that and nothing else.
            var rewritten: Set<Int> = [Op.charStrings]
            let charsetOffset = operand(Op.charset) ?? 0
            if charsetOffset > 2 { rewritten.insert(Op.charset) } // 0–2 are the predefined charsets
            let encodingOffset = operand(Op.encoding) ?? 0
            if !isCID, encodingOffset > 1 { rewritten.insert(Op.encoding) } // 0–1 are predefined encodings
            if !isCID, top.contains(where: { $0.op == Op.privateDict }) { rewritten.insert(Op.privateDict) }
            if isCID {
                guard top.contains(where: { $0.op == Op.fdArray }), top.contains(where: { $0.op == Op.fdSelect })
                else { return nil }
                rewritten.formUnion([Op.fdArray, Op.fdSelect])
            }
            let placeholders = Dictionary(uniqueKeysWithValues: rewritten.map {
                ($0, $0 == Op.privateDict ? [0, 0] : [0])
            })
            let front = header.count + names.range.count
                + Self.buildIndex([Self.encode(top, replacing: placeholders)]).count
                + strings.range.count + globalSubrs.range.count

            var tail = [UInt8]()
            var offsets: [Int: [Int]] = [:]
            func place<Section: Collection>(_ section: Section) -> Int where Section.Element == UInt8 {
                let at = front + tail.count
                tail.append(contentsOf: section)
                return at
            }

            if rewritten.contains(Op.charset) {
                guard let length = charsetLength(at: charsetOffset, glyphs: glyphCount),
                      let raw = bytes.slice(charsetOffset ..< charsetOffset + length)
                else { return nil }
                offsets[Op.charset] = [place(raw)]
            }
            if rewritten.contains(Op.encoding) {
                guard let length = encodingLength(at: encodingOffset),
                      let raw = bytes.slice(encodingOffset ..< encodingOffset + length)
                else { return nil }
                offsets[Op.encoding] = [place(raw)]
            }
            if isCID {
                guard let selectOffset = operand(Op.fdSelect),
                      let length = fdSelectLength(at: selectOffset, glyphs: glyphCount),
                      let raw = bytes.slice(selectOffset ..< selectOffset + length)
                else { return nil }
                offsets[Op.fdSelect] = [place(raw)]
            }

            // The point of it all: every unused glyph becomes a bare `endchar`.
            var programs: [ArraySlice<UInt8>] = []
            programs.reserveCapacity(glyphCount)
            for (glyph, range) in charStrings.items.enumerated() {
                programs.append(glyphs.contains(glyph) ? bytes.raw[range] : [14])
            }
            offsets[Op.charStrings] = [place(Self.buildIndex(programs))]

            if rewritten.contains(Op.privateDict) {
                guard let entry = top.first(where: { $0.op == Op.privateDict }),
                      let block = privateBlock(entry)
                else { return nil }
                offsets[Op.privateDict] = [block.size, place(block.bytes)]
            }
            if isCID {
                guard let arrayOffset = operand(Op.fdArray), let fdArray = index(at: arrayOffset) else { return nil }
                var dicts: [[UInt8]] = []
                for range in fdArray.items {
                    guard let fontDict = dict(range) else { return nil }
                    var moved: [Int: [Int]] = [:]
                    if let entry = fontDict.first(where: { $0.op == Op.privateDict }) {
                        guard let block = privateBlock(entry) else { return nil }
                        moved[Op.privateDict] = [block.size, place(block.bytes)]
                    }
                    dicts.append(Self.encode(fontDict, replacing: moved))
                }
                offsets[Op.fdArray] = [place(Self.buildIndex(dicts))]
            }

            var out = [UInt8]()
            out.append(contentsOf: header)
            out.append(contentsOf: bytes.raw[names.range])
            out.append(contentsOf: Self.buildIndex([Self.encode(top, replacing: offsets)]))
            out.append(contentsOf: bytes.raw[strings.range])
            out.append(contentsOf: bytes.raw[globalSubrs.range])
            // The offsets were computed against this length; if it came out
            // otherwise, nothing after it can be trusted.
            guard out.count == front else { return nil }
            out.append(contentsOf: tail)
            return Data(out)
        }

        /// A Private DICT together with the local subroutines it points at,
        /// as one block to be copied whole.
        private func privateBlock(_ entry: Entry) -> (size: Int, bytes: ArraySlice<UInt8>)? {
            guard entry.operands.count == 2, let size = entry.operands[0].value,
                  let offset = entry.operands[1].value, size >= 0, offset >= 0,
                  let privateDict = dict(offset ..< offset + size)
            else { return nil }
            var end = offset + size
            if let subrs = privateDict.first(where: { $0.op == Op.subrs })?.operands.first?.value {
                // Subroutines are almost always right after the dictionary.
                // Ones placed *before* it would need a negative offset kept
                // valid across the move, which is not something this attempts.
                guard subrs >= size, let subrIndex = index(at: offset + subrs) else { return nil }
                end = max(end, subrIndex.range.upperBound)
            }
            guard let raw = bytes.slice(offset ..< end) else { return nil }
            return (size, raw)
        }

        // MARK: Reading

        func index(at offset: Int) -> Index? {
            guard let count = bytes.u16(offset).map(Int.init) else { return nil }
            guard count > 0 else { return Index(items: [], range: offset ..< offset + 2) }
            guard let offSize = bytes.u8(offset + 2).map(Int.init), (1 ... 4).contains(offSize) else { return nil }

            // Offsets are one-based from the byte before the data.
            let base = offset + 3 + (count + 1) * offSize - 1
            var positions: [Int] = []
            positions.reserveCapacity(count + 1)
            for item in 0 ... count {
                var value = 0
                for byte in 0 ..< offSize {
                    guard let next = bytes.u8(offset + 3 + item * offSize + byte) else { return nil }
                    value = value << 8 | Int(next)
                }
                positions.append(base + value)
            }
            guard let last = positions.last, last <= bytes.count else { return nil }

            var items: [Range<Int>] = []
            items.reserveCapacity(count)
            for item in 0 ..< count {
                guard positions[item] <= positions[item + 1] else { return nil }
                items.append(positions[item] ..< positions[item + 1])
            }
            return Index(items: items, range: offset ..< last)
        }

        func dict(_ range: Range<Int>) -> [Entry]? {
            guard range.lowerBound >= 0, range.upperBound <= bytes.count else { return nil }
            var entries: [Entry] = []
            var operands: [Operand] = []
            var position = range.lowerBound

            while position < range.upperBound {
                guard let b0 = bytes.u8(position) else { return nil }
                switch b0 {
                case 0 ... 21:
                    var op = Int(b0)
                    var length = 1
                    if b0 == 12 {
                        guard let b1 = bytes.u8(position + 1) else { return nil }
                        op = 1200 + Int(b1)
                        length = 2
                    }
                    entries.append(Entry(op: op, operands: operands))
                    operands = []
                    position += length
                case 28:
                    guard let value = bytes.i16(position + 1), let raw = bytes.slice(position ..< position + 3)
                    else { return nil }
                    operands.append(Operand(raw: Array(raw), value: Int(value)))
                    position += 3
                case 29:
                    guard let value = bytes.u32(position + 1), let raw = bytes.slice(position ..< position + 5)
                    else { return nil }
                    operands.append(Operand(raw: Array(raw), value: Int(Int32(bitPattern: value))))
                    position += 5
                case 30:
                    // A real number: nibbles until one is 0xF, in either half
                    // of a byte.
                    var end = position + 1
                    while true {
                        guard let nibbles = bytes.u8(end) else { return nil }
                        end += 1
                        if nibbles >> 4 == 0xF || nibbles & 0xF == 0xF { break }
                    }
                    guard let raw = bytes.slice(position ..< end) else { return nil }
                    operands.append(Operand(raw: Array(raw), value: nil))
                    position = end
                case 32 ... 246:
                    operands.append(Operand(raw: [b0], value: Int(b0) - 139))
                    position += 1
                case 247 ... 250:
                    guard let b1 = bytes.u8(position + 1) else { return nil }
                    operands.append(Operand(raw: [b0, b1], value: (Int(b0) - 247) * 256 + Int(b1) + 108))
                    position += 2
                case 251 ... 254:
                    guard let b1 = bytes.u8(position + 1) else { return nil }
                    operands.append(Operand(raw: [b0, b1], value: -(Int(b0) - 251) * 256 - Int(b1) - 108))
                    position += 2
                default:
                    return nil // 22–27, 31 and 255 are reserved
                }
            }
            // Operands with no operator after them are a dictionary cut short.
            guard operands.isEmpty else { return nil }
            return entries
        }

        /// How long a charset is — which is not written anywhere, and has to
        /// be found by walking it to the last glyph.
        func charsetLength(at offset: Int, glyphs: Int) -> Int? {
            guard let format = bytes.u8(offset) else { return nil }
            switch format {
            case 0:
                return 1 + 2 * (glyphs - 1)
            case 1, 2:
                var position = offset + 1
                var covered = 1 // .notdef is never listed
                while covered < glyphs {
                    let left: Int?
                    if format == 1 {
                        left = bytes.u8(position + 2).map(Int.init)
                    } else {
                        left = bytes.u16(position + 2).map(Int.init)
                    }
                    guard bytes.u16(position) != nil, let left else { return nil }
                    position += format == 1 ? 3 : 4
                    covered += left + 1
                }
                return position - offset
            default:
                return nil
            }
        }

        func encodingLength(at offset: Int) -> Int? {
            guard let format = bytes.u8(offset) else { return nil }
            var position = offset + 1
            switch format & 0x7F {
            case 0:
                guard let codes = bytes.u8(position) else { return nil }
                position += 1 + Int(codes)
            case 1:
                guard let ranges = bytes.u8(position) else { return nil }
                position += 1 + 2 * Int(ranges)
            default:
                return nil
            }
            if format & 0x80 != 0 { // supplements follow
                guard let supplements = bytes.u8(position) else { return nil }
                position += 1 + 3 * Int(supplements)
            }
            return position - offset
        }

        func fdSelectLength(at offset: Int, glyphs: Int) -> Int? {
            guard let format = bytes.u8(offset) else { return nil }
            switch format {
            case 0:
                return 1 + glyphs
            case 3:
                guard let ranges = bytes.u16(offset + 1) else { return nil }
                return 3 + 3 * Int(ranges) + 2 // ranges, then the sentinel
            default:
                return nil
            }
        }

        // MARK: Writing

        /// Writes a DICT back, copying every operand as it was except those
        /// of the operators named, which are written afresh as five-byte
        /// integers.
        static func encode(_ entries: [Entry], replacing: [Int: [Int]]) -> [UInt8] {
            var out = [UInt8]()
            for entry in entries {
                if let values = replacing[entry.op] {
                    for value in values {
                        out.append(29)
                        out.append32(UInt32(bitPattern: Int32(clamping: value)))
                    }
                } else {
                    for operand in entry.operands { out.append(contentsOf: operand.raw) }
                }
                if entry.op >= 1200 {
                    out.append(12)
                    out.append(UInt8(truncatingIfNeeded: entry.op - 1200))
                } else {
                    out.append(UInt8(truncatingIfNeeded: entry.op))
                }
            }
            return out
        }

        static func buildIndex(_ items: [some Collection<UInt8>]) -> [UInt8] {
            guard !items.isEmpty else { return [0, 0] }
            let total = items.reduce(0) { $0 + $1.count }
            let offSize: Int = total + 1 < 1 << 8 ? 1 : total + 1 < 1 << 16 ? 2 : total + 1 < 1 << 24 ? 3 : 4

            var out = [UInt8]()
            out.append16(UInt16(truncatingIfNeeded: items.count))
            out.append(UInt8(offSize))
            var offset = 1
            func appendOffset(_ value: Int) {
                for shift in stride(from: (offSize - 1) * 8, through: 0, by: -8) {
                    out.append(UInt8(truncatingIfNeeded: value >> shift))
                }
            }
            appendOffset(offset)
            for item in items {
                offset += item.count
                appendOffset(offset)
            }
            for item in items { out.append(contentsOf: item) }
            return out
        }
    }

    // MARK: - Bytes

    /// Bounds-checked big-endian reads. Every read past the end answers nil,
    /// so a truncated table is a refusal rather than a crash.
    struct Bytes {
        let raw: [UInt8]

        init(_ data: Data) { raw = [UInt8](data) }
        init(_ bytes: [UInt8]) { raw = bytes }

        var count: Int { raw.count }

        func u8(_ at: Int) -> UInt8? {
            guard at >= 0, at < raw.count else { return nil }
            return raw[at]
        }

        func u16(_ at: Int) -> UInt16? {
            guard at >= 0, at + 2 <= raw.count else { return nil }
            return UInt16(raw[at]) << 8 | UInt16(raw[at + 1])
        }

        func i16(_ at: Int) -> Int16? {
            u16(at).map { Int16(bitPattern: $0) }
        }

        func u32(_ at: Int) -> UInt32? {
            guard at >= 0, at + 4 <= raw.count else { return nil }
            return UInt32(raw[at]) << 24 | UInt32(raw[at + 1]) << 16 | UInt32(raw[at + 2]) << 8 | UInt32(raw[at + 3])
        }

        func slice(_ range: Range<Int>) -> ArraySlice<UInt8>? {
            guard range.lowerBound >= 0, range.upperBound <= raw.count else { return nil }
            return raw[range]
        }
    }
}

private extension Array where Element == UInt8 {
    mutating func append16(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    mutating func append32(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value >> 24))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }
}
