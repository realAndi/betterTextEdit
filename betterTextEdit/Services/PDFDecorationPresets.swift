import Foundation

/// A header, footer and watermark kept by name, so the same stamp can be put on
/// a folder of documents nobody has open.
///
/// The batch runner takes one of these as a value rather than as a path to one.
/// That is the whole reason this is a separate thing from the sheets that make
/// it: a run works on documents with no window, no font panel and no user, and
/// an operation that had to go and read a file before it could start would be
/// one whose behaviour depended on what was on disk at the moment it ran.
/// Reading is here; running is over there; between them passes a value.
///
/// A picture watermark carries its own bytes, and knowingly. A preset naming a
/// file on disk would be a preset that stopped working the first time somebody
/// tidied their Downloads folder — silently, in the middle of a batch, on the
/// twentieth of forty documents. Base-64 in a JSON file is a poor way to store a
/// PNG and a fine way to store one that has to still be there in a year.
struct PDFDecorationPreset: Codable, Identifiable, Equatable {
    let id: UUID
    /// What it is called in the menu. Typed by whoever saved it — there is
    /// nothing in a decoration to name one after.
    var name: String
    var decoration: PDFDecorationWriter.Decoration
    /// Which pages it goes on, carried along with it.
    ///
    /// A scope stated as page numbers means something different in every
    /// document it is applied to, which is exactly what a preset saying "the
    /// first page" has to mean. A preset that dropped the scope would silently
    /// stamp every page of everything.
    var pages: PDFDecorationWriter.Pages
    let created: Date

    init(
        id: UUID = UUID(),
        name: String,
        decoration: PDFDecorationWriter.Decoration,
        pages: PDFDecorationWriter.Pages = .all,
        created: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.decoration = decoration
        self.pages = pages
        self.created = created
    }
}

/// The presets on this Mac, as one JSON file in Application Support.
///
/// One file rather than a folder of them, unlike the signatures next door: a
/// signature is a picture somebody may want to look at or copy elsewhere, and a
/// preset is a paragraph of settings nobody will ever open by hand. What the two
/// share is the reason they are on disk as readable files at all — they belong
/// to the person rather than to a document, and `UserDefaults` is not where a
/// thing somebody made should live.
///
/// Nothing here throws. A preset list that will not decode — hand-edited, or
/// written by a version of the app that spelled a decoration differently — is
/// answered as no presets rather than as an error, because there is nothing the
/// person could do about it and a sheet that refused to open over it would be
/// worse than one offering an empty menu.
enum PDFDecorationPresets {
    /// `~/Library/Application Support/betterTextEdit`.
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("betterTextEdit", isDirectory: true)
    }()

    static var fileURL: URL { directory.appendingPathComponent("Decorations.json") }

    /// Everything saved, newest first — the order they are offered in, because
    /// the one just made is the one about to be used.
    static func all() -> [PDFDecorationPreset] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return decoded(data)
    }

    /// Keeps one, replacing any of the same name.
    @discardableResult
    static func save(_ preset: PDFDecorationPreset) -> [PDFDecorationPreset] {
        let out = merging(preset, into: all())
        write(out)
        return out
    }

    /// One preset put among the others, newest first and one to a name.
    ///
    /// By name rather than by id, because the name is the whole of what anybody
    /// can see: two rows reading "Confidential" in the same menu is a choice
    /// nobody can make, and saving over one is what somebody typing the same
    /// name again meant. Held apart from the file so the rule can be checked
    /// without one — what is on disk belongs to whoever is running the tests.
    static func merging(
        _ preset: PDFDecorationPreset, into presets: [PDFDecorationPreset]
    ) -> [PDFDecorationPreset] {
        [preset] + presets.filter { $0.name != preset.name }
    }

    @discardableResult
    static func remove(_ id: UUID) -> [PDFDecorationPreset] {
        let out = all().filter { $0.id != id }
        write(out)
        return out
    }

    // MARK: - The file

    /// Held apart from the file so that a round trip can be checked without one
    /// — which is the only part of this worth testing, and the part that breaks
    /// if a decoration ever gains a field.
    static func decoded(_ data: Data) -> [PDFDecorationPreset] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode([PDFDecorationPreset].self, from: data) else {
            return []
        }
        return stored.sorted { $0.created > $1.created }
    }

    static func encoded(_ presets: [PDFDecorationPreset]) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(presets)
    }

    private static func write(_ presets: [PDFDecorationPreset]) {
        guard let data = encoded(presets) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
