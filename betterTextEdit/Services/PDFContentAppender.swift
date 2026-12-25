import Foundation

/// Adds a content stream to a page, after everything the page already draws.
///
/// Every other write in this engine replaces bytes that were already there —
/// which is why nothing until now could put anything on a page that the
/// document did not already contain. Appending is the other half: it is how new
/// text arrives, and it is how text that has been moved out of the form it was
/// drawn through gets drawn again.
///
/// Being last also settles what is on top. A PDF has no z-order beyond the
/// order things are painted in, so a paragraph appended here sits over anything
/// the page drew before it — where a paragraph rewritten in place stays exactly
/// as buried as it always was.
enum PDFContentAppender {
    enum AppendError: LocalizedError {
        case notAPage

        var errorDescription: String? {
            switch self {
            case .notAPage: "That page can’t be added to."
            }
        }
    }

    /// Puts `body` at the end of a page's content, and hands back both objects
    /// it was written as.
    ///
    /// Both, because they are one thing: the `q` in front of the page's own
    /// content only balances the `Q` this body opens with, and anything taking
    /// the append off again has to take the pair. Nothing in the file relates
    /// them, so those two numbers are the only record there can be — a caller
    /// that keeps one and drops the other leaves a `q` nothing closes.
    ///
    /// The page's own content is held between a `q` put in front of it and the
    /// `Q` this stream opens with, so what is appended starts from the state
    /// the page started in rather than the state it happened to finish in. A
    /// page's streams are one program concatenated, and a great many pages
    /// transform their coordinates once at the top and never restore them —
    /// which is how a converter or a scanner fits a sheet onto the paper.
    /// Without the pair, text appended to one of those inherits the transform
    /// and lands wherever it sends it. Appending twice nests correctly: each
    /// `Q` pops the `q` of the append after it, so every appended body is drawn
    /// in the state the page opened in — and taking a whole pair back out
    /// leaves the rest of them nesting exactly as they did.
    ///
    /// `/Contents` has four shapes and each needs a different write, which is
    /// the whole difficulty. It can be one indirect reference to a stream, one
    /// indirect reference to an *array* of streams, a direct array in the page
    /// dictionary, or — against the spec but out there — a stream inline. The
    /// two that begin with a reference look identical until the object behind
    /// it is resolved, so the raw value has to be examined rather than asked
    /// for a list of stream numbers: `PDFFile.contentStreamNumbers(forPage:)`
    /// answers `[42]` to both, which is precisely the distinction that matters
    /// here.
    ///
    /// Everything is read through the writer's pending updates first, so that
    /// appending after a rewrite of the same page sees the page as the rewrite
    /// left it rather than as the file has it.
    @discardableResult
    static func append(
        _ body: Data,
        toPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws -> Appended {
        guard let number = page.referenceValue?.number else { throw AppendError.notAPage }

        func current(_ object: Int) -> PDFValue {
            writer.updates[object] ?? file.object(object)
        }

        var dictionary = current(number).dictionaryValue ?? [:]
        let opening = writer.add(.stream(PDFObjectWriter.stream(Data("q\n".utf8))))
        let stream = writer.add(.stream(PDFObjectWriter.stream(Data("Q\n".utf8) + body)))
        guard let added = stream.referenceValue?.number,
              let opened = opening.referenceValue?.number
        else { throw AppendError.notAPage }

        switch dictionary["Contents"] ?? .null {
        case .null:
            dictionary["Contents"] = .array([opening, stream])
            writer.set(number, to: .dictionary(dictionary))

        case let .reference(existing, generation):
            if let items = current(existing).arrayValue {
                // Already a list of streams. The list itself is left alone for
                // the same reason a single stream is — a duplicated page names
                // the one its original names, and rewriting it would put this
                // append on both — so the page is given the longer list of its
                // own instead.
                dictionary["Contents"] = .array([opening] + items + [stream])
                writer.set(number, to: .dictionary(dictionary))
            } else {
                // One stream. It becomes the middle of three, and the page has
                // to be told — the stream object itself is left untouched,
                // since other pages are entitled to share it. The reference to
                // it is rewritten exactly as the page spelled it, generation
                // included, or the page stops naming its own content.
                dictionary["Contents"] = .array([
                    opening, .reference(number: existing, generation: generation), stream,
                ])
                writer.set(number, to: .dictionary(dictionary))
            }

        case let .array(items):
            dictionary["Contents"] = .array([opening] + items + [stream])
            writer.set(number, to: .dictionary(dictionary))

        case let inline:
            // A stream written directly into the page dictionary. Not legal,
            // and not worth refusing over: it is left exactly as it is, with
            // the new one placed beside it.
            dictionary["Contents"] = .array([opening, inline, stream])
            writer.set(number, to: .dictionary(dictionary))
        }

        return Appended(opening: opened, body: added)
    }

    /// The two objects one append is made of.
    struct Appended {
        /// The `q` put in front of the page's own content.
        let opening: Int
        /// The `Q` and the operators appended after it.
        let body: Int
    }
}

/// Hangs new resources — a picture, a font, a graphics state — off a page.
///
/// A content stream names what it draws with: `/BTE1 Do` means nothing until
/// `/BTE1` resolves against the page's `/Resources`. Getting that entry to the
/// right place is most of the work of putting anything new on a page, because
/// `/Resources` is one of the four attributes a page may inherit rather than
/// state, and the dictionary it inherits belongs to every other page under the
/// same node.
///
/// So the page gets its own copy rather than the ancestor's being edited: the
/// same rule the page operations follow when they materialise an inherited
/// attribute before moving a page, for the same reason. The copy is shallow —
/// the entries in it are nearly always references, and what is copied is the
/// naming, not the fonts and pictures being named.
///
/// The one category being added to is copied as well, and written into the
/// page's resources directly rather than left as the reference it may have
/// been. An indirect `/XObject` table can be named by any number of pages, and
/// nothing short of walking the whole tree says which — so it is never written
/// through. The cost is a dictionary of names per page that gains a picture;
/// the alternative is a picture appearing on pages nobody put it on.
enum PDFPageResources {
    /// Adds values under names nothing already in scope answers to, and hands
    /// back the name each one was given.
    @discardableResult
    static func add(
        _ values: [PDFValue],
        to category: String,
        ofPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws -> [String] {
        guard let number = page.referenceValue?.number,
              var dictionary = (writer.updates[number] ?? file.object(number)).dictionaryValue,
              !dictionary.isEmpty
        else { throw PDFContentAppender.AppendError.notAPage }
        guard !values.isEmpty else { return [] }

        // Inheritance is per attribute, not per entry: a page that states any
        // `/Resources` of its own inherits none of the ancestor's, so the two
        // are never merged here either.
        let stated = dictionary["Resources"] ?? .null
        var resources = (stated.isNull
            ? file.inherited("Resources", forPage: page)
            : file.resolve(stated)).dictionaryValue ?? [:]

        var table = file.resolve(resources[category] ?? .null).dictionaryValue ?? [:]
        var names: [String] = []
        var next = 1
        for value in values {
            // The counter starts again at one on every save while the names it
            // minted last time are still in the file, so what settles the name
            // is the table rather than the count: add a picture, save, add
            // another, and the second must not take the first one's name and
            // leave the first drawing it.
            while table["BTE\(next)"] != nil { next += 1 }
            let name = "BTE\(next)"
            next += 1
            table[name] = value
            names.append(name)
        }

        resources[category] = .dictionary(table)
        dictionary["Resources"] = .dictionary(resources)
        writer.set(number, to: .dictionary(dictionary))
        return names
    }

    /// The same for a single value, which is what putting one picture on a page
    /// asks for.
    static func add(
        _ value: PDFValue,
        to category: String,
        ofPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws -> String {
        guard let name = try add([value], to: category, ofPage: page, in: file, into: &writer).first
        else { throw PDFContentAppender.AppendError.notAPage }
        return name
    }
}
