import AppKit
import Combine
import SwiftUI

// betterTextEdit's shared chrome.
//
// The rule for everything in this file: use the system's glass, the system's
// type scale, and the accent colour — from System Settings under the System
// theme, from the theme otherwise. The app should look like it came with
// macOS, not like it brought its own design language along.
//
// There's no `Theme` colour namespace here any more. Every view that needs a
// colour asks `ThemeStore.shared.current` for it directly, which is one hop
// rather than two and leaves nowhere for a second, stale answer to live.

// MARK: - Editor metrics

/// Shared limits for the editor's text size, so the toolbar menu and the View
/// menu agree on what "Bigger" means.
enum EditorMetrics {
    static let defaultFontSize = 13.0
    static let minimumFontSize = 9.0
    static let maximumFontSize = 28.0

    /// Extra leading between lines, in points. The default is what the editor
    /// used before it was adjustable.
    static let defaultLineSpacing = 2.5
    static let minimumLineSpacing = 0.0
    static let maximumLineSpacing = 12.0

    static func bigger(than size: Double) -> Double {
        min(size + 1, maximumFontSize)
    }

    static func smaller(than size: Double) -> Double {
        max(size - 1, minimumFontSize)
    }
}

// MARK: - Floating chrome

/// Metrics for the bars that float on Liquid Glass above the canvas — the tab
/// strip and the format bar. Shared so the two line up with each other and
/// inset from the window edge by the same amount.
enum Chrome {
    static let cornerRadius = 12.0
    static let inset = 10.0
    /// How far apart two glass shapes can be before they stop blending into one
    /// another inside a `GlassEffectContainer`.
    static let glassSpacing = 8.0

    static var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
}

// MARK: - Behind-window blur

/// The window's canvas as a plain behind-window material — the blur macOS had
/// before Liquid Glass.
///
/// Kept alongside `LiquidGlassCanvas` rather than replaced by it, because the
/// two aren't the same look and neither is a worse version of the other. Glass
/// refracts what's behind the window and catches light across its surface;
/// this only smears, which is calmer to work over for long stretches.
///
/// `.sidebar` is the system's translucent-canvas material and lets considerably
/// more of the desktop through than `.underWindowBackground`, which is tuned to
/// sit underneath opaque content rather than be looked at.
struct MaterialCanvas: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar

    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        // `.active`, not the default `.followsWindowActiveState`: the canvas is
        // the thing the whole window's colour comes from, and having it go grey
        // the moment you click another app is a bigger change than an inactive
        // window should make.
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context _: Context) {
        view.material = material
    }
}

// MARK: - Liquid Glass

/// The window's canvas, in Liquid Glass.
///
/// `NSGlassEffectView` is the real thing rather than the `NSVisualEffectView`
/// approximation: it refracts and specularly highlights what's behind the
/// window instead of just frosting it, and it tints itself properly rather than
/// needing a flat colour laid over the top.
///
/// It also settles what the blur dial should have been. Glass has two styles,
/// `.regular` and `.clear`, and no amount in between — so the choice belongs in
/// the Window picker beside Solid, not in a slider pretending to be continuous.
struct LiquidGlassCanvas: NSViewRepresentable {
    var style: NSGlassEffectView.Style
    /// What to pull the glass towards — the theme's canvas colour, at the
    /// strength the Tint dial asks for. `nil` leaves the glass untinted.
    var tint: NSColor?

    func makeNSView(context _: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        // The glass wraps a content view; ours is empty, because what floats
        // over this canvas are siblings in the SwiftUI hierarchy above it.
        let content = NSView()
        content.autoresizingMask = [.width, .height]
        view.contentView = content
        // Full-bleed: this is the window's whole surface, not a floating panel.
        view.cornerRadius = 0
        view.style = style
        view.tintColor = tint
        return view
    }

    func updateNSView(_ view: NSGlassEffectView, context _: Context) {
        view.style = style
        view.tintColor = tint
    }
}

// MARK: - Window configuration

/// Lets the content run under the title bar so the window background — blurred
/// or solid — is continuous behind the toolbar. The title bar, its buttons, and
/// the toolbar all stay native.
///
/// It is also where the window learns the two things SwiftUI has no vocabulary
/// for: whether the document on screen has unsaved changes, and what should
/// happen when the red button is clicked. Both need the `NSWindow` itself, and
/// this is the one place in the app that has one.
struct WindowConfigurator: NSViewRepresentable {
    var translucent: Bool
    /// The colour the window falls back to when it isn't translucent — the
    /// theme's, so the frame around the content matches what's inside it.
    var background: NSColor

    func makeCoordinator() -> WindowLifecycle {
        WindowLifecycle()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { apply(to: view.window, through: context.coordinator) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { apply(to: view.window, through: context.coordinator) }
    }

    private func apply(to window: NSWindow?, through lifecycle: WindowLifecycle) {
        guard let window else { return }
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        // A non-opaque window is what lets the behind-window blur show through.
        window.isOpaque = !translucent
        window.backgroundColor = translucent ? .clear : background
        lifecycle.take(over: window)
    }
}

/// The window's unsaved dot, its close button, and the Edit menu's Undo.
///
/// All three are AppKit's rather than SwiftUI's. The dot is `isDocumentEdited`,
/// which nothing in SwiftUI sets; the red button goes straight to AppKit and
/// never asks the app about unsaved work; and Undo is resolved through the
/// responder chain, which is exactly why it must not be a `CommandGroup` — an
/// app-wide Undo item takes ⌘Z away from every text view in the window.
///
/// It installs itself as the window's delegate but does not displace the one
/// SwiftUI put there. `responds(to:)` and `forwardingTarget(for:)` hand every
/// message this class doesn't implement straight on, and the one it does
/// implement — `windowShouldClose` — asks the previous delegate too before
/// answering yes.
@MainActor
final class WindowLifecycle: NSObject, NSWindowDelegate {
    private weak var window: NSWindow?
    private weak var previous: NSWindowDelegate?
    private var editedObserver: AnyCancellable?
    /// What `windowWillReturnUndoManager` answers with when the tab on screen
    /// isn't a PDF — the same thing `NSWindow` would have made for itself had
    /// nobody implemented the method.
    private lazy var fallbackUndoManager = UndoManager()

    func take(over window: NSWindow) {
        // `apply(to:)` runs on every SwiftUI update, so this is reached many
        // times for the one window and must be idempotent.
        if self.window !== window {
            self.window = window
            if window.delegate !== self {
                previous = window.delegate
                window.delegate = self
            }
        }
        if editedObserver == nil {
            editedObserver = AppModel.shared.$selection.sink { [weak self] selection in
                self?.window?.isDocumentEdited = selection.isModified
            }
        }
        window.isDocumentEdited = AppModel.shared.selection.isModified
    }

    // MARK: Closing

    /// The red button runs the same review quitting does. Cancel anywhere in it
    /// leaves the window exactly where it was.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard AppModel.shared.reviewUnsavedChanges(before: .closingTheWindow) else { return false }
        guard let previous, previous.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) else {
            return true
        }
        return previous.windowShouldClose?(sender) ?? true
    }

    /// Once the window really is going, the documents go with it. They have all
    /// just been reviewed, and leaving them in the singleton would strand them
    /// somewhere with no window to reach them through — and have the next quit
    /// ask again about changes already given up.
    func windowWillClose(_ notification: Notification) {
        AppModel.shared.discardAllDocuments()
        if let previous, previous.responds(to: #selector(NSWindowDelegate.windowWillClose(_:))) {
            previous.windowWillClose?(notification)
        }
    }

    // MARK: Undo

    /// The undo manager for anything in the window that doesn't bring its own.
    ///
    /// A text view answers for itself long before the chain reaches the window,
    /// so this never touches ⌘Z in the editor. What it catches is the PDF tab
    /// at the moment the keyboard focus is somewhere other than the page — a
    /// toolbar control, or a window that has just been brought forward — where
    /// the chain would otherwise reach nobody who has heard of the edit.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        if let session = AppModel.shared.selectedDocument?.pdfSession {
            return PDFUndoBridge.manager(for: session)
        }
        if let previous, previous.responds(to: #selector(NSWindowDelegate.windowWillReturnUndoManager(_:))) {
            return previous.windowWillReturnUndoManager?(window)
        }
        return fallbackUndoManager
    }

    // MARK: Passing everything else on

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || previous?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        previous?.responds(to: selector) == true ? previous : nil
    }
}

// MARK: - Middle-click

/// Reports a middle-click on whatever it's laid over — the gesture browsers use
/// to close a tab.
///
/// SwiftUI's gestures only ever see the primary button, so the only way to hear
/// the middle one is to put a real AppKit view in the way. The trick that keeps
/// it from being *in the way* of everything else is `hitTest`: it hands itself
/// back only while AppKit is routing an other-button event, and returns `nil`
/// otherwise, so ordinary clicks never reach it and carry on to the SwiftUI
/// view underneath — its tap gesture, its close button, its tooltip, all
/// untouched.
///
/// Firing on mouse-*up*, inside the bounds, is what a button does: press,
/// change your mind, drag off, and nothing happens.
struct MiddleClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context _: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatcherView, context _: Context) {
        view.action = action
    }

    final class CatcherView: NSView {
        var action: () -> Void = {}
        /// Whether the press that's in flight started here, so a middle-click
        /// begun somewhere else and released over this view does nothing.
        private var pressed = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            switch NSApp.currentEvent?.type {
            case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
                return super.hitTest(point)
            default:
                return nil
            }
        }

        /// A middle-click shouldn't have to be spent activating the window
        /// first — the tab it lands on is the one it means.
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

        override func otherMouseDown(with event: NSEvent) {
            guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
            pressed = true
        }

        override func otherMouseUp(with event: NSEvent) {
            guard event.buttonNumber == 2, pressed else { return super.otherMouseUp(with: event) }
            pressed = false
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            action()
        }
    }
}
