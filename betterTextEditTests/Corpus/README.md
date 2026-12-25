# Drop PDFs here

Anything in this directory is picked up by the test suite and run through every
test the generated corpus runs through — parsing, paragraph grouping, the
unchanged-paragraph invariant, an edit round trip, and the pixel check that says
an edit disturbed nothing else on the page.

Nothing has to be declared about a file. Whether it has editable text and
whether its cross-reference table is damaged are discovered when it is read, so
a scan, a damaged download and a clean report can sit here together.

The directory is ignored by git, because the interesting files are usually
someone's real documents. Keep a shared set somewhere else and point at it:

    BTE_CORPUS_DIR=~/pdf-corpus xcodebuild test \
      -project betterTextEdit.xcodeproj -scheme betterTextEdit \
      -destination 'platform=macOS'

What is worth adding is whatever this engine has not seen: LaTeX, Word,
InDesign, a scanner, a CJK toolchain, a fillable form, a file from a system that
writes cross-reference streams. The generated corpus covers the shapes that can
be described in code; this covers the ones that can only be met.
