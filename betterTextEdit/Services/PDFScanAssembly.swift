import CoreGraphics
import Foundation

/// Makes a PDF out of pictures of paper.
///
/// Every other writer in this engine is handed a file and appends to it. This
/// one is handed photographs and has to produce the file itself, which is the
/// only place here that question comes up — a scanner, a phone and a folder of
/// images all arrive as pixels with no document around them.
///
/// It is still an incremental write. The seed is the smallest valid PDF that
/// has the pages at the sizes they need to be and draws nothing at all, and the
/// pictures go on it exactly the way `PDFImageWriter` puts a picture on any
/// other page. Nothing here is a second way of embedding an image: a scan is
/// worth no less than the JPEG passthrough, the `/SMask`, and the orientation
/// the rest of the engine already gets right.
///
/// The pages are written into the seed rather than added with
/// `PDFPageOperations.insertBlank`, which takes its neighbour's size — and a
/// document of scans is exactly the case where the neighbour's size is the
/// wrong answer, since a landscape receipt may follow a portrait letter.
enum PDFScanAssembly {
    enum AssemblyError: LocalizedError {
        case nothingToAssemble

        var errorDescription: String? {
            switch self {
            case .nothingToAssemble: "There are no pages to make a PDF from."
            }
        }
    }

    // MARK: - What the pages are cut from

    /// The sheet a scan is laid out against.
    ///
    /// Stated as the two edges rather than as width and height, because which
    /// is which depends on the picture: a page is turned to match what was
    /// photographed rather than the photograph being turned to match the page.
    struct Paper: Equatable {
        /// The shorter edge, in points.
        var short: CGFloat
        /// The longer edge, in points.
        var long: CGFloat

        static let letter = Paper(short: 612, long: 792)
        /// 210 by 297 millimetres, at 72 points to the inch.
        static let a4 = Paper(short: 595.276, long: 841.89)

        /// The regions that print on Letter. Everywhere else in the world is
        /// on A4, so the short list is the one worth keeping.
        ///
        /// Not read from the printer: a document is made here whether or not
        /// anything is plugged in, and the printer somebody happens to have
        /// selected is a worse answer than where they are than the region they
        /// set the Mac to.
        private static let letterRegions: Set<String> = [
            "US", "CA", "MX", "CL", "CO", "CR", "DO", "GT", "NI", "PA", "PH", "PR", "SV", "VE",
        ]

        static func preferred(for locale: Locale = .current) -> Paper {
            guard let region = locale.region?.identifier else { return .a4 }
            return letterRegions.contains(region) ? .letter : .a4
        }
    }

    /// The page a picture of that shape belongs on.
    ///
    /// The picture's own proportions, at the largest scale that still fits the
    /// paper — so the page is a Letter or an A4 in all but the one dimension
    /// the photograph disagreed about. A page cut to the paper exactly would
    /// mean one of two things instead, and both are worse: bands of white down
    /// the sides where a phone's 4:3 does not meet a 4:5 sheet, or a scan
    /// stretched until it does.
    ///
    /// The paper is turned to meet the picture, because a landscape scan on a
    /// portrait sheet wastes most of the page and prints small.
    static func page(for image: CGSize, on paper: Paper) -> CGSize {
        guard image.width > 0, image.height > 0 else {
            return CGSize(width: paper.short, height: paper.long)
        }
        let bounds = image.width > image.height
            ? CGSize(width: paper.long, height: paper.short)
            : CGSize(width: paper.short, height: paper.long)
        let scale = min(bounds.width / image.width, bounds.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    // MARK: - Assembling

    /// A document of one full-page picture per page.
    ///
    /// Each picture is drawn over the whole of its page rather than inset on
    /// it, which is what makes the result a scan rather than a scan mounted on
    /// a sheet: the page was cut to the picture's proportions, so filling it
    /// stretches nothing.
    ///
    /// One appended revision covers every page, so a folder of forty images is
    /// one write and one thing to have gone wrong, and the pictures share the
    /// numbering of a single writer.
    static func document(from images: [Data], paper: Paper = .preferred()) throws -> Data {
        guard !images.isEmpty else { throw AssemblyError.nothingToAssemble }

        // Every page's size is settled before a byte is written: the seed has
        // to state them, and it is written first.
        let sizes = try images.map { image in
            guard let size = PDFImageWriter.size(of: image) else {
                throw PDFImageWriter.ImageError.unreadable
            }
            return page(for: size, on: paper)
        }

        let file = try PDFFile(data: seed(sizes))
        var writer = PDFIncrementalWriter(file: file)
        for (index, image) in images.enumerated() {
            guard let reference = file.pageReference(at: index) else {
                throw PDFPageOperations.PageError.noSuchPage
            }
            let embedded = try PDFImageWriter.embed(image, into: &writer)
            try PDFImageWriter.place(
                embedded,
                at: CGRect(origin: .zero, size: sizes[index]),
                onPage: reference,
                in: file,
                into: &writer
            )
        }
        return try writer.build()
    }

    /// The document the pictures are appended to: the pages at their sizes, and
    /// nothing on them.
    ///
    /// Written out here rather than through `PDFObjectWriter.indirectObject`
    /// alone because a file needs a header, a cross-reference table and a
    /// trailer as well as its objects, and this is the one place in the engine
    /// that has no earlier revision to take those from.
    ///
    /// A page states no `/Contents` at all — `PDFContentAppender` gives it one
    /// — and states its `/Resources` empty rather than leaving it to be
    /// inherited, so that a page moved somewhere else later carries what it
    /// draws with and nothing else.
    private static func seed(_ sizes: [CGSize]) -> Data {
        let pages = PDFValue.reference(number: 2, generation: 0)
        var objects: [PDFValue] = [
            .dictionary(["Type": .name("Catalog"), "Pages": pages]),
            .dictionary([
                "Type": .name("Pages"),
                "Kids": .array((0 ..< sizes.count).map { .reference(number: 3 + $0, generation: 0) }),
                "Count": .integer(sizes.count),
            ]),
        ]
        for size in sizes {
            objects.append(.dictionary([
                "Type": .name("Page"),
                "Parent": pages,
                "MediaBox": .array([
                    .integer(0), .integer(0),
                    .real(Double(size.width)), .real(Double(size.height)),
                ]),
                "Resources": .dictionary([:]),
            ]))
        }

        var out = Data("%PDF-1.7\n".utf8)
        // The binary comment that tells anything transferring the file that it
        // is not text.
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(out.count)
            out.append(PDFObjectWriter.indirectObject(number: index + 1, value: object))
        }

        let start = out.count
        out.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets {
            // Twenty bytes an entry, end-of-line included: readers seek into
            // this table by multiplying.
            out.append(Data(String(format: "%010d %05d n \n", offset, 0).utf8))
        }
        out.append(Data("""
        trailer
        << /Size \(objects.count + 1) /Root 1 0 R >>
        startxref
        \(start)
        %%EOF

        """.utf8))
        return out
    }
}
