#!/usr/bin/env python3
"""Does the test target still compile the whole PDF engine?

The tests do not import the app. A unit test bundle with a host application has
to launch that application to run, which means signing it, which means the build
that exists only to catch mistakes acquires a way to fail that has nothing to do
with the code. So the engine's sources are compiled into the test target as well
as the app's, and the bundle runs on its own under `xctest`.

The price is this file. A new `PDFSomething.swift` added to the app is invisible
to the tests until it is added to their target too, and nothing about that
failure announces itself: the suite goes on passing, over a slightly smaller
engine than the one that ships. So it is checked rather than remembered.

Run with no arguments. Exits non-zero, and says which files are adrift.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PROJECT = ROOT / "betterTextEdit.xcodeproj" / "project.pbxproj"
SERVICES = ROOT / "betterTextEdit" / "Services"
TEST_SOURCES_PHASE = "C10000000000000000000004"

# Engine files the tests have no use for: these reach into AppKit's document
# machinery or PDFKit's rendering rather than the file's own bytes, and are
# exercised through the application instead.
EXEMPT = {
    "PDFExporter.swift",      # draws a new PDF through NSPrintOperation
    "PDFImageExtractor.swift",  # pulls pictures out for the rich-text editor
    "PDFEditSession.swift",   # the view model, which is @MainActor throughout
    "PDFEditSession+Document.swift",
    "PDFTextRecognizer.swift",  # renders a page and asks Vision what it says
}


def main() -> int:
    if not PROJECT.exists():
        print(f"error: no project at {PROJECT}", file=sys.stderr)
        return 2

    text = PROJECT.read_text()

    phase = re.search(
        rf"{TEST_SOURCES_PHASE} /\* Sources \*/ = \{{(.*?)\n\t\t\}};",
        text,
        re.S,
    )
    if not phase:
        print(
            "error: the test target's Sources phase was not found. If the "
            "project was regenerated, update TEST_SOURCES_PHASE in this script.",
            file=sys.stderr,
        )
        return 2

    compiled = set(re.findall(r"/\* (\S+\.swift) in Sources \*/", phase.group(1)))
    on_disk = {p.name for p in SERVICES.glob("PDF*.swift")} - EXEMPT

    adrift = sorted(on_disk - compiled)
    if adrift:
        print(
            "error: these engine sources are built into the app but not into "
            "the tests, so nothing in the suite covers them:",
            file=sys.stderr,
        )
        for name in adrift:
            print(f"  {name}", file=sys.stderr)
        print(
            "\nAdd each one to the betterTextEditTests target — or, if it "
            "genuinely belongs to the app rather than to the engine, add it to "
            "EXEMPT in Tools/check_test_sources.py with a note saying why.",
            file=sys.stderr,
        )
        return 1

    # A file listed as exempt that no longer exists is a note about nothing.
    stale = sorted(name for name in EXEMPT if not (SERVICES / name).exists())
    if stale:
        print(
            "error: these files are exempted but no longer exist — drop them "
            "from EXEMPT in Tools/check_test_sources.py:",
            file=sys.stderr,
        )
        for name in stale:
            print(f"  {name}", file=sys.stderr)
        return 1

    print(f"{len(compiled)} sources in the test target; "
          f"all {len(on_disk)} engine files covered")
    return 0


if __name__ == "__main__":
    sys.exit(main())
