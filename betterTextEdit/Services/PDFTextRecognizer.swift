import CoreGraphics
import Foundation
import PDFKit
import Vision

/// Reads the words off a page that has none in it.
///
/// The one part of making a scan searchable that is not a question about a
/// file. It renders the page as a picture, hands the picture to the system's
/// own recognizer, and turns what comes back into the values
/// `PDFOCRWriter` writes — so everything downstream of here is an ordinary
/// engine write with ordinary tests, and this stays the thin edge where a
/// window server, a model on disk and half a second per page live.
///
/// Three hundred dots to the inch because that is what recognition wants and
/// what a scanner produces: below about two hundred the accurate level starts
/// dropping small type, and above three hundred the extra pixels cost time and
/// buy nothing.
enum PDFTextRecognizer {
    /// Render scale against PDF's own seventy-two points to the inch.
    private static let density: CGFloat = 300.0 / 72.0

    /// The page as pixels, exactly covering what a reader is shown of it.
    ///
    /// The crop box rather than the sheet, turned by `/Rotate` if it has one —
    /// which is the whole reason the same `Turned` is handed to the mapping
    /// afterwards. The recognizer answers in fractions of the picture it was
    /// given, and those fractions mean nothing unless both ends agree on what
    /// picture that was.
    static func render(_ page: PDFPage, seenAs turned: PDFDecorationWriter.Turned) -> CGImage? {
        let size = NSSize(
            width: (turned.box.width * density).rounded(),
            height: (turned.box.height * density).rounded()
        )
        guard size.width >= 1, size.height >= 1 else { return nil }

        let image = page.thumbnail(of: size, for: .cropBox)
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// Every line the recognizer finds, in the page's own coordinates.
    ///
    /// Off the main thread, and not as an optimisation: `perform` is
    /// synchronous and takes long enough per page that running it where the
    /// window is drawn would stop the document from scrolling for the length of
    /// the document.
    ///
    /// The page rather than a picture of it, so that the drawing goes with the
    /// reading. A letter page at three hundred dots to the inch is two and a
    /// half thousand pixels across, and rendering that on the main thread once
    /// per page is the same freeze by a different route — the caller is
    /// `@MainActor`, so a picture it made would be one it made there.
    static func lines(
        in page: PDFPage, seenAs turned: PDFDecorationWriter.Turned
    ) async -> [PDFRecognizedLine] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let image = render(page, seenAs: turned) else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: read(image, seenAs: turned))
            }
        }
    }

    /// A failed recognition is no words rather than an error.
    ///
    /// There is nothing for the user to do about a page the recognizer would
    /// not look at, and a document of forty scans should not lose the
    /// thirty-nine that worked because of the one that didn't.
    ///
    /// Reachable directly as well as through `lines(in:seenAs:)`, for the one
    /// caller that is already off the main thread: a folder batch runs on a
    /// background queue from end to end, and hopping off it to come back to it
    /// would be ceremony around a call that is already where it belongs.
    static func read(
        _ image: CGImage, seenAs turned: PDFDecorationWriter.Turned
    ) -> [PDFRecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // What separates recognition from transcription: the accurate level
        // reads glyph shapes, and language correction is what turns "rn" back
        // into "m" using the words either side of it.
        request.usesLanguageCorrection = true

        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            return []
        }

        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return PDFRecognizedLine(
                text: candidate.string,
                box: PDFOCRWriter.box(of: observation.boundingBox, seenAs: turned),
                confidence: Double(candidate.confidence)
            )
        }
    }
}
