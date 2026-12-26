import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Filling in the fields a document already has.
///
/// The promise here is narrower than it looks and fails silently when it is
/// broken. A form that is filled in has to say two things at once: `/V`, which
/// is what a submission carries and what every other program reads back, and
/// the widget's `/AP /N`, which is what the paper shows. Write one and not the
/// other and the document is either blank on screen or blank to everything that
/// asks it a question — and in both cases it opens, renders, and looks fine.
///
/// The other half is the tree. `/FT`, `/Ff`, `/DA` and `/V` flow down the field
/// tree the way `/Resources` flows down the page tree, and forms built by real
/// tools lean on it: a radio group states its type once at the top and its
/// buttons state nothing but their own rectangles. A reader that looks only at
/// terminal dictionaries sees a form full of fields with no type — so the
/// inheritance is stated below rather than assumed.
@Suite("Forms")
struct FormTests {
    // MARK: - Fixtures

    private static let pageBody = """
    BT
    /F1 12 Tf
    72 700 Td
    (Please complete the form below.) Tj
    ET
    """

    private static let helvetica = "<< /Type /Font /Subtype /Type1 "
        + "/BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"

    /// The face the writer reaches for first when the one a form names cannot
    /// say what was typed. Stated here because a test about what happens *past*
    /// it has to start from the same face the writer starts from.
    private static let fallbackFace = "Helvetica"

    /// The catalog of a document whose form names `fields` and whose default
    /// resources carry one base-14 face for a `/DA` to reach.
    private static func catalog(fields: String, extra: String = "") -> String {
        """
        << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [\(fields)] \
        /DR << /Font << /Helv 5 0 R >> >> \(extra) >> >>
        """
    }

    /// A one-page document holding whatever field objects a test supplies.
    ///
    /// Objects 1 to 5 are always the catalog, the page tree, the page, its
    /// content and the font; everything from 6 on is the form. The page's
    /// `/Annots` names them all, which is how a widget is found to be on a page
    /// at all — `/P` is optional and most writers leave it out.
    private static func document(
        catalog: String, annots: String, objects: [String], generations: [Int] = []
    ) -> Data {
        HandBuiltPDF(objects: [
            catalog,
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [\(annots)] >>
            """,
            HandBuiltPDF.stream("", pageBody),
            helvetica,
        ] + objects, generations: generations).data()
    }

    /// One text field merged with its only widget, which is what a form with
    /// one box per field looks like everywhere.
    private static func textField(
        appearance: String = "/DA (/Helv 10 Tf 0 g)",
        rect: String = "[72 600 372 624]",
        extra: String = "",
        generation: Int = 0
    ) -> Data {
        document(
            catalog: catalog(fields: "6 \(generation) R"),
            annots: "6 \(generation) R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Tx /T (name) /TU (Your name) \
            /Rect \(rect) /F 4 \(appearance) /MK << /BG [1 1 1] /BC [0 0 0] >> \
            /BS << /W 1 /S /S >> \(extra) >>
            """],
            generations: [0, 0, 0, 0, 0, generation]
        )
    }

    /// One field drawn on two pages — a name repeated in a footer, which is one
    /// field with one widget per page rather than two fields.
    private static func acrossTwoPages() -> Data {
        HandBuiltPDF(objects: [
            catalog(fields: "6 0 R"),
            "<< /Type /Pages /Kids [3 0 R 8 0 R] /Count 2 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [7 0 R] >>
            """,
            HandBuiltPDF.stream("", pageBody),
            helvetica,
            "<< /FT /Tx /T (name) /DA (/Helv 10 Tf 0 g) /Kids [7 0 R 9 0 R] >>",
            """
            << /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [72 100 272 124] /F 4 \
            /MK << /BG [1 1 1] >> >>
            """,
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 10 0 R /Annots [9 0 R] >>
            """,
            """
            << /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [72 100 272 124] /F 4 \
            /MK << /BG [1 1 1] >> >>
            """,
            HandBuiltPDF.stream("", pageBody),
        ]).data()
    }

    /// One text field with two widgets under it: a box on the page, and a
    /// second one whose rectangle has collapsed to nothing.
    ///
    /// Forms in the wild carry these — a field repeated in a footer, a
    /// generator's leftover — and the one on the page is the one anybody
    /// clicks.
    private static func twoWidgets(second rect: String) -> Data {
        document(
            catalog: catalog(fields: "6 0 R"),
            annots: "7 0 R 8 0 R",
            objects: [
                "<< /FT /Tx /T (name) /TU (Your name) /DA (/Helv 10 Tf 0 g) /Kids [7 0 R 8 0 R] >>",
                """
                << /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [72 600 372 624] /F 4 \
                /MK << /BG [1 1 1] /BC [0 0 0] >> /BS << /W 1 /S /S >> >>
                """,
                "<< /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect \(rect) /F 4 >>",
            ]
        )
    }

    /// A radio group as the file really writes one: one field with the type,
    /// the flags and the value on it, and one widget per button underneath
    /// stating nothing but a rectangle and an appearance dictionary whose keys
    /// are the export values.
    private static func radioGroup() -> Data {
        document(
            catalog: catalog(fields: "6 0 R", extra: "/DA (/Helv 9 Tf 0 g)"),
            annots: "7 0 R 8 0 R",
            objects: [
                "<< /FT /Btn /Ff 32768 /T (plan) /Kids [7 0 R 8 0 R] >>",
                """
                << /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [72 500 88 516] /F 4 \
                /AP << /N << /Monthly \(box("0 0 1")) /Off \(box("1 1 1")) >> >> /AS /Off >>
                """,
                """
                << /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [72 470 88 486] /F 4 \
                /AP << /N << /Yearly \(box("0 0 1")) /Off \(box("1 1 1")) >> >> /AS /Off >>
                """,
            ]
        )
    }

    /// One checkbox, merged with its widget, off to begin with.
    private static func checkbox() -> Data {
        document(
            catalog: catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /Rect [72 400 88 416] /F 4 \
            /AP << /N << /On \(box("0 0 0")) /Off \(box("1 1 1")) >> >> /AS /Off >>
            """]
        )
    }

    /// A combo box whose options are export/display pairs — the shape that
    /// puts database codes in a reader's menu when only the first half is read.
    private static func comboBox() -> Data {
        document(
            catalog: catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Ch /Ff 131072 /T (region) \
            /Opt [[(N) (North)] [(S) (South)]] /Rect [72 300 272 324] /F 4 \
            /DA (/Helv 9 Tf 0 g) /MK << /BG [1 1 1] >> >>
            """]
        )
    }

    /// A tiny form XObject standing in for a button's drawn state.
    private static func box(_ color: String) -> String {
        HandBuiltPDF.stream(
            "/Type /XObject /Subtype /Form /BBox [0 0 16 16] /Resources << >>",
            "\(color) rg\n0 0 16 16 re\nf"
        )
    }

    // MARK: - Reading

    @Test("A merged field and widget is read as one field on one page")
    func readsAMergedField() throws {
        let file = try PDFFile(data: Self.textField())
        let fields = PDFFormReader.read(file)
        #expect(fields.count == 1)

        let field = try #require(fields.first)
        #expect(field.kind == .text)
        #expect(field.name == "name")
        #expect(field.title == "Your name")
        #expect(field.appearance == "/Helv 10 Tf 0 g")
        #expect(field.isFillable)
        #expect(field.widgets.count == 1)
        #expect(field.widgets[0].page == 0)
        #expect(field.widgets[0].rect == CGRect(x: 72, y: 600, width: 300, height: 24))
        // The field and its widget are one object, which is what the writer has
        // to notice before it replaces either of them.
        #expect(field.widgets[0].number == field.number)
    }

    /// A field drawn on more than one page. Each widget carries the page it is
    /// on and the field's own `page` is the first of them, so anything acting on
    /// the widget that was clicked has to ask the widget rather than the field —
    /// a click on page 4 of a footer field is not a click on page 1.
    @Test("A field repeated on two pages carries a page per widget")
    func readsAPagePerWidget() throws {
        let file = try PDFFile(data: Self.acrossTwoPages())
        let field = try #require(PDFFormReader.read(file).first)
        #expect(field.widgets.count == 2, "the fixture is meant to be one field on two pages")
        #expect(field.widgets.map(\.page) == [0, 1])
        #expect(field.page == 0, "the field's own page is the first any widget of it is on")

        // And filling it in fills in both, since a repeated field says one
        // thing wherever it is drawn.
        let written = try PDFFormWriter.set(.text("Ada"), on: field, in: file)
        #expect(PageUnderTest.reopens(written, pages: 2))

        let after = try PDFFile(data: written)
        for widget in try #require(PDFFormReader.read(after).first).widgets {
            #expect(Self.appearance(of: widget, in: after)?.text == "Ada")
        }
    }

    @Test("A field's type, flags and appearance are inherited from the tree")
    func inheritsThroughTheTree() throws {
        // Nothing on the terminal fields but a name and a rectangle: the type,
        // the flags, and the string that says what the value is drawn in all
        // sit above them.
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R", extra: "/DA (/Helv 7 Tf 0 g)"),
            annots: "8 0 R 9 0 R",
            objects: [
                "<< /FT /Tx /Ff 4096 /DA (/Helv 11 Tf 0 g) /T (notes) /Kids [7 0 R] >>",
                "<< /Parent 6 0 R /T (inner) /Kids [8 0 R 9 0 R] >>",
                "<< /Type /Annot /Subtype /Widget /Parent 7 0 R /Rect [72 600 372 660] /F 4 >>",
                "<< /Type /Annot /Subtype /Widget /Parent 7 0 R /Rect [72 500 372 560] /F 4 >>",
            ]
        )

        let file = try PDFFile(data: data)
        let fields = PDFFormReader.read(file)
        #expect(fields.count == 1, "two widgets of one field are one field")

        let field = try #require(fields.first)
        #expect(field.kind == .text)
        #expect(field.isMultiline, "/Ff 4096 is bit 13, and it was two levels up")
        #expect(field.name == "notes.inner", "every /T on the way down, joined")
        #expect(
            field.appearance == "/Helv 11 Tf 0 g",
            "the field's own /DA wins over the form's default"
        )
        #expect(field.widgets.count == 2)
        #expect(PDFFormReader.style(of: field.appearance).size == 11)
    }

    @Test("The form's own /DA is the default where no field states one")
    func inheritsTheFormDefault() throws {
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R", extra: "/DA (/Helv 7 Tf 0 g) /Q 1"),
            annots: "6 0 R",
            objects: [
                "<< /Type /Annot /Subtype /Widget /FT /Tx /T (plain) /Rect [72 600 372 624] /F 4 >>",
            ]
        )

        let field = try #require(PDFFormReader.read(try PDFFile(data: data)).first)
        #expect(field.appearance == "/Helv 7 Tf 0 g")
        #expect(field.quadding == 1)

        let style = PDFFormReader.style(of: field.appearance)
        #expect(style.font == "Helv")
        #expect(style.size == 7)
        #expect(!style.isAutomatic)
    }

    @Test("A button's export values come out of its appearance dictionary")
    func readsExportValues() throws {
        let field = try #require(PDFFormReader.read(try PDFFile(data: Self.radioGroup())).first)
        #expect(field.kind == .radio, "/Ff bit 16 is a radio group, not a checkbox")
        #expect(field.widgets.count == 2)
        #expect(field.widgets[0].states == ["Monthly"], "/Off is a state of being in none of them")
        #expect(field.widgets[1].states == ["Yearly"])
        #expect(!field.widgets[0].isOn)
    }

    @Test("A choice field's options keep their display half")
    func readsChoiceOptions() throws {
        let field = try #require(PDFFormReader.read(try PDFFile(data: Self.comboBox())).first)
        #expect(field.kind == .combo)
        #expect(field.options.map(\.export) == ["N", "S"])
        #expect(field.options.map(\.display) == ["North", "South"])
    }

    @Test("A /DA with no size asks to be sized from the box")
    func readsAutomaticSize() {
        #expect(PDFFormReader.style(of: "/Helv 0 Tf 0 g").isAutomatic)
        #expect(PDFFormReader.style(of: "0 0 1 rg /Helv 12 Tf").color
            == PDFColor(red: 0, green: 0, blue: 1))
        #expect(PDFFormReader.style(of: "").isAutomatic, "a field that says nothing is sized to fit")
    }

    // MARK: - Typing into one

    @Test("A typed value survives a reopen, and PDFKit reads it back")
    func textValueSurvivesReopen() throws {
        let original = Self.textField()
        let file = try PDFFile(data: original)
        let field = try #require(PDFFormReader.read(file).first)

        let written = try PDFFormWriter.set(.text("Ada Lovelace"), on: field, in: file)
        #expect(written.starts(with: original), "the original is still a prefix of the file")
        #expect(PageUnderTest.reopens(written, pages: 1))

        let reopened = try PDFFile(data: written)
        let again = try #require(PDFFormReader.read(reopened).first)
        #expect(again.value == "Ada Lovelace")

        // The second opinion: PDFKit reads the form the way anything else
        // would, and a value only this engine can see is not a filled-in form.
        let document = try #require(PDFDocument(data: written))
        let widget = try #require(document.page(at: 0)?.annotations.first { $0.widgetFieldType != nil })
        #expect(widget.widgetStringValue == "Ada Lovelace")
    }

    @Test("The value is drawn as well as stated")
    func regeneratesTheAppearance() throws {
        let file = try PDFFile(data: Self.textField())
        let field = try #require(PDFFormReader.read(file).first)
        let written = try PDFFormWriter.set(.text("Ada Lovelace"), on: field, in: file)

        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(drawn.body.contains("/Tx BMC"), "the value is marked as the value")
        #expect(drawn.body.contains("Tj"), "something is actually shown")
        #expect(drawn.body.contains("EMC"))
        #expect(drawn.text == "Ada Lovelace")

        // The form has to be the size of the box a reader maps it onto, or the
        // value is drawn at the wrong scale.
        let bbox = PDFFormReader.rect(drawn.dictionary["BBox"], in: drawn.file)
        #expect(bbox.width == 300)
        #expect(bbox.height == 24)

        // And it has to name the font it sets the value in, or nothing is
        // drawn at all.
        let resources = drawn.dictionary["Resources"]?.dictionaryValue ?? [:]
        #expect(resources["Font"]?.dictionaryValue?.isEmpty == false)

        // Drawn, not merely present: the words have to put ink on the paper.
        let rendered = try #require(RenderedPage(data: written, page: 0))
        #expect(rendered.ink(in: CGRect(x: 74, y: 602, width: 296, height: 20)) > 0)
    }

    @Test("An automatically sized field shrinks a long value")
    func automaticSizeShrinks() throws {
        let data = Self.textField(appearance: "/DA (/Helv 0 Tf 0 g)", rect: "[72 600 222 618]")
        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        #expect(PDFFormReader.style(of: field.appearance).isAutomatic)

        let short = try #require(Self.size(ofValue: "Ada", on: field, in: file))
        let long = try #require(Self.size(
            ofValue: "Augusta Ada King, Countess of Lovelace", on: field, in: file
        ))

        #expect(long < short, "the long value had to shrink to fit the same box")
        #expect(long >= PDFFormWriter.minimumSize, "and never past the floor")
        // The short one is held by the height of the box rather than by its
        // width, so it is the box that decides and not the text.
        #expect(short <= 18 / 0.97 + 0.01)
    }

    @Test("A value longer than /MaxLen is cut to it")
    func honoursMaximumLength() throws {
        let data = Self.textField(extra: "/MaxLen 4")
        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)

        let written = try PDFFormWriter.set(.text("Lovelace"), on: field, in: file)
        let again = try #require(PDFFormReader.read(try PDFFile(data: written)).first)
        #expect(again.value == "Love")
    }

    @Test("A multi-line field wraps the value to its box and a single-line one doesn’t")
    func multilineWraps() throws {
        let sentence = "The committee reviewed the operating results for the quarter and "
            + "found them consistent with the guidance issued in March."

        /// The number of lines the value was set on, which is one `Tm` each.
        func lines(_ flags: String, rect: String) throws -> Int {
            let data = Self.document(
                catalog: Self.catalog(fields: "6 0 R"),
                annots: "6 0 R",
                objects: ["""
                << /Type /Annot /Subtype /Widget /FT /Tx \(flags) /T (notes) \
                /Rect \(rect) /F 4 /DA (/Helv 9 Tf 0 g) /MK << /BG [1 1 1] >> >>
                """]
            )
            let file = try PDFFile(data: data)
            let field = try #require(PDFFormReader.read(file).first)
            let written = try PDFFormWriter.set(.text(sentence), on: field, in: file)
            let drawn = try #require(Self.appearance(ofFieldOn: written))
            #expect(drawn.text.hasPrefix("The committee"))
            return drawn.operations.filter { $0.name == "Tm" }.count
        }

        let wrapped = try lines("/Ff 4096", rect: "[72 500 272 600]")
        #expect(wrapped > 1, "the value was broken to the width of the box")

        // The same words in a box of the same width that does not take line
        // breaks. A single-line field draws one line whatever was typed —
        // clipped at the edge of the box, which is what every reader does.
        #expect(try lines("", rect: "[72 500 272 524]") == 1)
    }

    @Test("An emptied field is emptied rather than left saying what it said")
    func clearingAField() throws {
        let file = try PDFFile(data: Self.textField())
        let field = try #require(PDFFormReader.read(file).first)
        let filled = try PDFFormWriter.set(.text("Ada"), on: field, in: file)

        let second = try PDFFile(data: filled)
        let again = try #require(PDFFormReader.read(second).first)
        let cleared = try PDFFormWriter.set(.text(""), on: again, in: second)

        let last = try #require(PDFFormReader.read(try PDFFile(data: cleared)).first)
        #expect(last.value == "")
        #expect(try #require(Self.appearance(ofFieldOn: cleared)).text == "")
    }

    @Test("A font the form names and the engine can’t use is embedded instead")
    func fallsBackToEmbedding() throws {
        // `/DA` naming a face that is not in `/DR` at all — which is what a
        // subsetted form font that has lost the character being typed comes to
        // as well: the setter says it cannot say the word, and the answer is a
        // face that can rather than a name spelled short.
        let data = Self.textField(appearance: "/DA (/Missing 10 Tf 0 g)")
        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)

        let written = try PDFFormWriter.set(.text("Ada Lovelace"), on: field, in: file)
        #expect(PageUnderTest.reopens(written, pages: 1))

        let drawn = try #require(Self.appearance(ofFieldOn: written))
        let resources = drawn.file.resolve(drawn.dictionary["Resources"] ?? .null)
            .dictionaryValue ?? [:]
        let fonts = drawn.file.resolve(resources["Font"] ?? .null).dictionaryValue ?? [:]
        let embedded = try #require(fonts.values.first.map {
            drawn.file.resolve($0).dictionaryValue ?? [:]
        })
        #expect(embedded["Subtype"]?.nameValue == "Type0", "a face the file did not have")
        #expect(embedded["ToUnicode"] != nil, "and one the words can be read back out of")
        #expect(drawn.text == "Ada Lovelace")

        // And emptying it again takes the drawing with it, rather than leaving
        // the value it drew when there was one.
        let second = try PDFFile(data: written)
        let cleared = try PDFFormWriter.set(
            .text(""), on: try #require(PDFFormReader.read(second).first), in: second
        )
        #expect(try #require(Self.appearance(ofFieldOn: cleared)).text == "")
    }

    @Test("A widget with no box to draw in is skipped rather than failing the field")
    func skipsAWidgetWithNoBox() throws {
        let data = Self.twoWidgets(second: "[72 500 72 500]")
        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        #expect(field.widgets.count == 2, "the fixture is meant to carry two widgets")

        let written = try PDFFormWriter.set(.text("Ada"), on: field, in: file)
        #expect(PageUnderTest.reopens(written, pages: 1))

        let after = try PDFFile(data: written)
        let again = try #require(PDFFormReader.read(after).first)
        #expect(again.value == "Ada", "the whole field was refused over the widget nobody sees")
        #expect(
            Self.appearance(of: again.widgets[0], in: after)?.text == "Ada",
            "the widget on the page was left undrawn"
        )
    }

    /// A value in a script the fallback face has no glyphs for. `/V` would
    /// encode either way — what is at stake is whether the page can draw it,
    /// and refusing while an installed font could set it is refusing for no
    /// reason.
    @Test("A value Helvetica can’t spell is set in an installed face that can")
    func fallsBackPastHelvetica() throws {
        guard let helvetica = PDFFontEmbedder.availableFonts()
            .first(where: { $0.postScriptName == Self.fallbackFace }),
            let setter = PDFTextSetter(font: helvetica, original: PDFFontInfo()),
            let wanted = ["Привет", "日本語", "한국어"].first(where: { !setter.canSet($0) })
        else { return }

        let file = try PDFFile(data: Self.textField())
        let field = try #require(PDFFormReader.read(file).first)
        let written = try PDFFormWriter.set(.text(wanted), on: field, in: file)
        #expect(PageUnderTest.reopens(written, pages: 1))

        #expect(
            PDFFormReader.read(try PDFFile(data: written)).first?.value == wanted,
            "the value never reached /V"
        )
        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(drawn.text == wanted, "the value was written into the file but not drawn on it")
    }

    // MARK: - Buttons

    @Test("Picking one button of a group turns every other one off")
    func radioFlipsEveryWidget() throws {
        let file = try PDFFile(data: Self.radioGroup())
        let field = try #require(PDFFormReader.read(file).first)

        let written = try PDFFormWriter.set(.state("Yearly"), on: field, in: file)
        #expect(PageUnderTest.reopens(written, pages: 1))

        let again = try #require(PDFFormReader.read(try PDFFile(data: written)).first)
        #expect(again.value == "Yearly")
        // The classic bug is here: setting /AS on the widget that was picked
        // and leaving the other one showing its own on-state, which is a form
        // with two answers selected.
        #expect(again.widgets[0].state == "Off")
        #expect(again.widgets[1].state == "Yearly")
        #expect(!again.widgets[0].isOn)
        #expect(again.widgets[1].isOn)

        // And back again, which has to move both the other way.
        let second = try PDFFile(data: written)
        let flipped = try PDFFormWriter.set(
            .state("Monthly"), on: try #require(PDFFormReader.read(second).first), in: second
        )
        let last = try #require(PDFFormReader.read(try PDFFile(data: flipped)).first)
        #expect(last.value == "Monthly")
        #expect(last.widgets[0].state == "Monthly")
        #expect(last.widgets[1].state == "Off")
    }

    @Test("A checkbox goes off, on, and off again")
    func checkboxTogglesBothWays() throws {
        var data = Self.checkbox()
        var file = try PDFFile(data: data)
        var field = try #require(PDFFormReader.read(file).first)
        #expect(field.kind == .checkbox)
        #expect(!field.widgets[0].isOn)

        data = try PDFFormWriter.set(.state("On"), on: field, in: file)
        file = try PDFFile(data: data)
        field = try #require(PDFFormReader.read(file).first)
        #expect(field.value == "On")
        #expect(field.widgets[0].state == "On")
        #expect(field.widgets[0].isOn)

        data = try PDFFormWriter.set(.state(nil), on: field, in: file)
        file = try PDFFile(data: data)
        field = try #require(PDFFormReader.read(file).first)
        #expect(field.value == "Off", "cleared is a state, not a missing entry")
        #expect(field.widgets[0].state == "Off")
        #expect(!field.widgets[0].isOn)
        #expect(PageUnderTest.reopens(data, pages: 1))
    }

    @Test("A state the form has no appearance for is refused")
    func refusesAnInventedState() throws {
        let file = try PDFFile(data: Self.checkbox())
        let field = try #require(PDFFormReader.read(file).first)
        #expect(throws: PDFFormWriter.FormError.self) {
            _ = try PDFFormWriter.set(.state("Maybe"), on: field, in: file)
        }
    }

    // MARK: - Choices

    @Test("A choice field records the export value and shows the display one")
    func choiceWritesTheExportValue() throws {
        let file = try PDFFile(data: Self.comboBox())
        let field = try #require(PDFFormReader.read(file).first)

        let written = try PDFFormWriter.set(.text("S"), on: field, in: file)
        let reopened = try PDFFile(data: written)
        let again = try #require(PDFFormReader.read(reopened).first)
        #expect(again.value == "S", "what a submission carries")
        #expect(again.shown == "South", "what a reader shows")

        // Which row is picked, so a reader is not left matching strings against
        // options that may read the same.
        let dictionary = reopened.object(again.number).dictionaryValue ?? [:]
        #expect(reopened.resolve(dictionary["I"]).asArray.compactMap(\.intValue) == [1])

        #expect(try #require(Self.appearance(ofFieldOn: written)).text == "South")
    }

    // MARK: - What is refused

    @Test("A signature field is shown and refused")
    func refusesASignatureField() throws {
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Sig /T (signature) \
            /Rect [72 200 272 240] /F 4 >>
            """]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        #expect(field.kind == .signature, "shown, so somebody can see the form asks for one")
        #expect(!field.isFillable)

        #expect(throws: PDFFormWriter.FormError.self) {
            _ = try PDFFormWriter.set(.text("Ada"), on: field, in: file)
        }
    }

    @Test("A read-only field is refused, and a comb field is filled a cell at a time")
    func refusesWhatItCannotHonour() throws {
        let locked = Self.textField(extra: "/Ff 1")
        let lockedFile = try PDFFile(data: locked)
        let lockedField = try #require(PDFFormReader.read(lockedFile).first)
        #expect(lockedField.isReadOnly)
        #expect(!lockedField.isFillable)
        #expect(throws: PDFFormWriter.FormError.self) {
            _ = try PDFFormWriter.set(.text("Ada"), on: lockedField, in: lockedFile)
        }

        // A comb field lays one character per cell across /MaxLen cells, and
        // getting the cells wrong puts every character in the wrong box.
        let comb = Self.textField(extra: "/Ff 16777216 /MaxLen 9")
        let combFile = try PDFFile(data: comb)
        let combField = try #require(PDFFormReader.read(combFile).first)
        #expect(combField.isComb)
        #expect(combField.isFillable)
        let filled = try PDFFormWriter.set(.text("123456789"), on: combField, in: combFile)
        #expect(PageUnderTest.reopens(filled, pages: 1))
        let read = try #require(PDFFormReader.read(try PDFFile(data: filled)).first)
        #expect(read.value == "123456789")

        // Where the digits went is only on the paper once the form is.
        let paper = try PDFFlattener.flatten(.fields, in: try PDFFile(data: filled))
        let page = try #require(try PDFFile(data: paper).pageReference(at: 0))
        let runs = PDFTextReader.read(page: page, in: try PDFFile(data: paper)).runs.filter { "123456789".contains($0.text) }
        let box = try #require(combField.widgets.first?.rect)
        #expect(runs.count == 9)
        for (index, run) in runs.enumerated() {
            let middle = box.minX + box.width / 9 * (CGFloat(index) + 0.5)
            #expect(abs(run.bounds.midX - middle) < 1, "\(run.text) is out of its cell")
        }
    }

    // MARK: - The box the value sits in

    @Test("The box a form already draws is kept rather than redrawn")
    func recoversTheExistingBackground() throws {
        // A widget whose appearance draws a tinted box before the marker that
        // opens its value — which is what every form writer produces, and what
        // redrawing from /MK would throw away.
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Tx /T (tinted) /Rect [72 600 272 624] /F 4 \
            /DA (/Helv 9 Tf 0 g) /AP << /N \(HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 200 24] /Resources << >>",
                "0.9 0.94 1 rg\n0 0 200 24 re\nf\n/Tx BMC\nEMC"
            )) >> >>
            """]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        let written = try PDFFormWriter.set(.text("Ada"), on: field, in: file)

        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(
            drawn.body.contains("0.9 0.94 1 rg"),
            "the form designer drew the box; the value goes on top of it"
        )
        #expect(drawn.text == "Ada")
    }

    @Test("A field with nothing drawn and nothing said gets a plain box")
    func drawsAPlainBoxWhereThereIsNothingToRecover() throws {
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Tx /T (bare) /Rect [72 600 272 624] /F 4 \
            /DA (/Helv 9 Tf 0 g) >>
            """]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        let written = try PDFFormWriter.set(.text("Ada"), on: field, in: file)

        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(drawn.body.contains("re"), "a box, so the value isn’t floating on the paper")
        #expect(drawn.text == "Ada")
    }

    /// An appearance with no marker around its value and no text of its own:
    /// the value is drawn through a nested form, which some producers emit.
    /// Nothing in the stream says which `Do` is the box and which is the value,
    /// so keeping it whole would draw the old value under the new one for good.
    @Test("An unmarked appearance whose value is a form is rebuilt, not kept")
    func rebuildsWhereTheValueCannotBeToldFromTheBox() throws {
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: [
                """
                << /Type /Annot /Subtype /Widget /FT /Tx /T (drawn) /V (Grace) \
                /Rect [72 600 272 624] /F 4 /DA (/Helv 9 Tf 0 g) \
                /MK << /BG [0.9 0.94 1] >> /AP << /N \(HandBuiltPDF.stream(
                    "/Type /XObject /Subtype /Form /BBox [0 0 200 24] "
                        + "/Resources << /XObject << /Val 7 0 R >> >>",
                    "0.9 0.94 1 rg\n0 0 200 24 re\nf\n/Val Do"
                )) >> >>
                """,
                HandBuiltPDF.stream(
                    "/Type /XObject /Subtype /Form /BBox [0 0 200 24] "
                        + "/Resources << /Font << /F1 5 0 R >> >>",
                    "BT\n/F1 9 Tf\n2 8 Td\n(Grace) Tj\nET"
                ),
            ]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        #expect(field.value == "Grace", "the fixture is meant to arrive already filled in")

        let written = try PDFFormWriter.set(.text("Hopper"), on: field, in: file)
        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(!drawn.body.contains("/Val Do"), "the old value is still drawn under the new one")
        #expect(drawn.body.contains("0.9 0.94 1 rg"), "the box the /MK describes was not redrawn")
        #expect(drawn.text == "Hopper")
    }

    /// The other half of the same heuristic. An unfilled field draws no value,
    /// so everything in its appearance is the box — including a prompt, a unit
    /// or a currency symbol the designer set as text inside it.
    @Test("A label drawn as text inside an empty field's box survives being filled")
    func keepsALabelDrawnInsideAnEmptyBox() throws {
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Tx /T (total) /Rect [72 600 272 624] /F 4 \
            /DA (/Helv 9 Tf 0 g) /AP << /N \(HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 200 24] "
                    + "/Resources << /Font << /F1 5 0 R >> >>",
                "0.95 g\n0 0 200 24 re\nf\nBT\n/F1 9 Tf\n4 8 Td\n(USD) Tj\nET"
            )) >> >>
            """]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        #expect(field.value.isEmpty, "the fixture is meant to arrive empty")

        let written = try PDFFormWriter.set(.text("42"), on: field, in: file)
        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(drawn.body.contains("(USD)"), "the label the designer drew in the box was dropped")
        #expect(drawn.text.contains("42"), "the value was not drawn")
    }

    /// And the limit that cuts the other way, stated rather than discovered: a
    /// form that arrives filled in, with nothing marking where its value
    /// starts, has that value drawn as text like any label — so everything from
    /// the first `BT` goes, label included. Only a marker can tell them apart,
    /// and this writer leaves one behind for the next time round.
    @Test("An unmarked filled field loses what was drawn ahead of its value")
    func dropsWhatSitsAheadOfAnUnmarkedValue() throws {
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Tx /T (total) /V (7) /Rect [72 600 272 624] \
            /F 4 /DA (/Helv 9 Tf 0 g) /AP << /N \(HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 200 24] "
                    + "/Resources << /Font << /F1 5 0 R >> >>",
                "0.95 g\n0 0 200 24 re\nf\nBT\n/F1 9 Tf\n4 8 Td\n(USD) Tj\nET\n"
                    + "BT\n/F1 9 Tf\n40 8 Td\n(7) Tj\nET"
            )) >> >>
            """]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        let written = try PDFFormWriter.set(.text("9"), on: field, in: file)

        let drawn = try #require(Self.appearance(ofFieldOn: written))
        #expect(drawn.body.contains("0.95 g"), "the box itself was not kept")
        #expect(!drawn.body.contains("(7)"), "the value it arrived with is still drawn")
        #expect(drawn.text == "9")

        // Filled a second time, the marker this writer left is what keeps the
        // box — so nothing else is lost after the first pass.
        let second = try PDFFile(data: written)
        let again = try PDFFormWriter.set(
            .text("11"), on: try #require(PDFFormReader.read(second).first), in: second
        )
        #expect(try #require(Self.appearance(ofFieldOn: again)).body.contains("0.95 g"))
    }

    @Test("The widget's other appearances are left where they are")
    func keepsTheOtherAppearances() throws {
        // A form's widget carries a rollover and a down appearance beside its
        // normal one. Replacing the whole `/AP` to change the value would take
        // both with it, and the field would stop reacting to the pointer.
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Tx /T (hovered) /Rect [72 600 272 624] /F 4 \
            /DA (/Helv 9 Tf 0 g) /AP << /N \(HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 200 24] /Resources << >>", "/Tx BMC\nEMC"
            )) /D \(HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 200 24] /Resources << >>",
                "0.8 0.8 0.8 rg\n0 0 200 24 re\nf"
            )) >> >>
            """]
        )

        let file = try PDFFile(data: data)
        let field = try #require(PDFFormReader.read(file).first)
        let written = try PDFFormWriter.set(.text("Ada"), on: field, in: file)

        let reopened = try PDFFile(data: written)
        let annotation = try #require(reopened.object(field.number).dictionaryValue)
        let appearances = try #require(reopened.resolve(annotation["AP"]).dictionaryValue)
        #expect(appearances["D"] != nil, "the down appearance was not the one being changed")
        #expect(reopened.resolve(appearances["N"]).streamValue != nil)
    }

    @Test("A button with nothing to turn on is not offered")
    func doesNotOfferAButtonWithNoState() throws {
        // Its `/AP /N` holds only `/Off`, so there is no export value a click
        // could mean — and a box that lights up under the pointer and then does
        // nothing is worse than one that never did.
        let data = Self.document(
            catalog: Self.catalog(fields: "6 0 R"),
            annots: "6 0 R",
            objects: ["""
            << /Type /Annot /Subtype /Widget /FT /Btn /T (stuck) /Rect [72 400 88 416] /F 4 \
            /AP << /N << /Off \(Self.box("1 1 1")) >> >> /AS /Off >>
            """]
        )

        let field = try #require(PDFFormReader.read(try PDFFile(data: data)).first)
        #expect(field.kind == .checkbox)
        #expect(field.widgets[0].states.isEmpty)
        #expect(!field.isFillable)
    }

    // MARK: - Generations

    @Test("A field rewritten at a generation above zero keeps it")
    func preservesGenerations() throws {
        let original = Self.textField(generation: 3)
        let file = try PDFFile(data: original)
        #expect(file.generation(of: 6) == 3)

        let field = try #require(PDFFormReader.read(file).first)
        #expect(field.generation == 3)
        #expect(field.widgets[0].generation == 3)

        let written = try PDFFormWriter.set(.text("Ada"), on: field, in: file)
        let appended = String(decoding: written.dropFirst(original.count), as: UTF8.self)
        #expect(
            appended.contains("6 3 obj"),
            "the replacement has to carry the generation every /6 3 R names"
        )
        #expect(!appended.contains("6 0 obj"))

        // And the file that comes back has to be one where the replacement is
        // what is found, rather than one where the original is still standing.
        let reopened = try PDFFile(data: written)
        #expect(reopened.generation(of: 6) == 3)
        #expect(PDFFormReader.read(reopened).first?.value == "Ada")
    }

    // MARK: - Reading what was written

    /// One widget's appearance stream, read back out of the file it was written
    /// into.
    private struct Drawn {
        let dictionary: [String: PDFValue]
        let body: String
        let file: PDFFile

        var operations: [PDFOperation] { PDFContentStream.parse(Array(body.utf8)) }

        /// The size the value was actually set at, out of the `Tf` this writer
        /// put there — which for an automatically sized field is the whole
        /// answer.
        var size: CGFloat? {
            operations.last { $0.name == "Tf" }?.operands.last?.doubleValue.map { CGFloat($0) }
        }

        /// What the show-text operators say, decoded back through the fonts the
        /// appearance itself names.
        ///
        /// The round trip is the point. Bytes in a `Tj` are codes in whatever
        /// the appearance's own `/Font` says they are, and a writer that emitted
        /// the right characters against the wrong encoding produces a stream
        /// that is perfectly well-formed and draws somebody else's name.
        var text: String {
            let resources = file.resolve(dictionary["Resources"] ?? .null).dictionaryValue ?? [:]
            let table = file.resolve(resources["Font"] ?? .null).dictionaryValue ?? [:]
            var fonts: [String: PDFFontInfo] = [:]
            for (name, value) in table {
                fonts[name] = PDFFontLoader.load(value, named: name, from: file)
            }

            var out = ""
            var current: PDFFontInfo?
            for operation in operations {
                switch operation.name {
                case "Tf":
                    current = operation.operands.first?.nameValue.flatMap { fonts[$0] }
                case "Tj":
                    guard let bytes = operation.operands.last?.stringBytes, let font = current
                    else { break }
                    out += font.decode(bytes).map(\.text).joined()
                default:
                    break
                }
            }
            return out
        }
    }

    /// The appearance of the one field in a written document.
    private static func appearance(ofFieldOn data: Data) -> Drawn? {
        guard let file = try? PDFFile(data: data),
              let widget = PDFFormReader.read(file).first?.widgets.first
        else { return nil }
        return appearance(of: widget, in: file)
    }

    /// The appearance of one named widget, for a field drawn through more than
    /// one of them.
    private static func appearance(of widget: PDFFormReader.Widget, in file: PDFFile) -> Drawn? {
        guard let number = widget.number,
              let annotation = file.object(number).dictionaryValue,
              let stream = file.resolve(
                  file.resolve(annotation["AP"]).dictionaryValue?["N"] ?? .null
              ).streamValue,
              let decoded = file.decode(stream)
        else { return nil }
        return Drawn(
            dictionary: stream.dictionary, body: String(decoding: decoded, as: UTF8.self), file: file
        )
    }

    private static func size(
        ofValue text: String, on field: PDFFormReader.Field, in file: PDFFile
    ) -> CGFloat? {
        guard let written = try? PDFFormWriter.set(.text(text), on: field, in: file) else { return nil }
        return appearance(ofFieldOn: written)?.size
    }
}
