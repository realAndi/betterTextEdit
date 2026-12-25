import AppKit
import ImageCaptureCore
import Quartz
import SwiftUI

/// The sheet a scanner is driven from.
///
/// Two frameworks, because the two halves of this are not the same problem.
/// Finding the hardware is `ImageCaptureCore` — a browser that reports scanners
/// plugged into the Mac and shared on the network as they appear, which is the
/// only way to say "no scanner found" and mean it. Driving one is Image Kit's
/// `IKScannerDeviceView`: the overview pass, the selection rectangles, the
/// resolution and colour-mode controls, the flatbed-or-feeder choice. That view
/// is old and it is what every scanning app on the Mac is showing, and
/// rebuilding it would take a month to arrive somewhere worse.
///
/// Scanned pages come back in memory rather than through the downloads folder,
/// so a scan that is never kept never lands on disk.
struct ScannerSheet: View {
    let onScan: ([Data]) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = ScannerBrowser()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Scanner")
                    .font(.headline)
                Spacer()
                if browser.scanners.count > 1 {
                    Picker("", selection: $browser.selected) {
                        ForEach(browser.scanners, id: \.self) { scanner in
                            Text(scanner.name ?? "Scanner").tag(scanner as ICScannerDevice?)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240)
                }
            }

            if let scanner = browser.selected {
                ScannerDeviceView(device: scanner) { page in
                    onScan([page])
                }
                .frame(minWidth: 620, minHeight: 440)
            } else {
                waiting
                    .frame(minWidth: 480, minHeight: 260)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let failure = browser.failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Scanned pages go into the review sheet behind this one, "
                    + "where they can be looked over before they become a PDF.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    /// What is shown while nothing has been found — and what stays on screen
    /// when nothing ever is.
    ///
    /// Said as a search rather than as a verdict for the first few seconds,
    /// because a network scanner takes that long to answer and "No scanner
    /// found" that turns into a scanner is worse than a spinner.
    private var waiting: some View {
        VStack(spacing: 10) {
            if browser.isSearching {
                ProgressView()
                    .controlSize(.small)
                Text("Looking for a scanner…")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "scanner")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("No scanner found.")
                    .font(.headline)
            }
            Text("betterTextEdit looks for scanners connected to this Mac and shared on the "
                + "network. A scanner that is switched off, asleep, or on another network "
                + "won’t appear.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 360)
        }
    }
}

// MARK: - What hardware there is

/// The scanners this Mac can see, as they come and go.
///
/// Not `@MainActor`, alone among the models here: `ICDeviceBrowser` calls its
/// delegate on the thread that started it, which is the main thread, and
/// isolating the class would mean the callbacks it makes could no longer
/// satisfy the protocol without hopping through a task each — which is a lot of
/// ceremony for a list of two devices.
final class ScannerBrowser: NSObject, ObservableObject, ICDeviceBrowserDelegate {
    @Published private(set) var scanners: [ICScannerDevice] = []
    @Published var selected: ICScannerDevice?
    @Published private(set) var isSearching = false
    /// Why there is nothing to look at, where the reason is not simply that
    /// nothing answered. The browser reports devices and their comings and
    /// goings and has no error to report, so the one thing that can be said
    /// here is that the search never started.
    @Published private(set) var failure: String?

    private let browser = ICDeviceBrowser()
    private var searchTimer: Timer?

    /// How long a search runs before it is allowed to say it found nothing.
    private static let patience: TimeInterval = 4

    func start() {
        guard !isSearching, scanners.isEmpty else { return }
        // Local, shared and network scanners alike. Most scanners sold now are
        // on the network rather than on a cable, and a browse that only looked
        // at USB would report "no scanner found" in a house with one.
        guard let mask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.scanner.rawValue
                | ICDeviceLocationTypeMask.local.rawValue
                | ICDeviceLocationTypeMask.shared.rawValue
                | ICDeviceLocationTypeMask.bonjour.rawValue
        ) else {
            failure = "Scanners couldn’t be looked for on this Mac."
            return
        }

        failure = nil
        isSearching = true
        browser.delegate = self
        browser.browsedDeviceTypeMask = mask
        browser.start()

        searchTimer?.invalidate()
        searchTimer = Timer.scheduledTimer(withTimeInterval: Self.patience, repeats: false) { _ in
            DispatchQueue.main.async { self.isSearching = false }
        }
    }

    func stop() {
        searchTimer?.invalidate()
        searchTimer = nil
        isSearching = false
        browser.stop()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let scanner = device as? ICScannerDevice else { return }
        if !scanners.contains(scanner) { scanners.append(scanner) }
        if selected == nil { selected = scanner }
        isSearching = moreComing
    }

    func deviceBrowser(
        _ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool
    ) {
        scanners.removeAll { $0 == device }
        if let selected, !scanners.contains(selected) { self.selected = scanners.first }
    }
}

// MARK: - Driving one

/// Image Kit's own scanning controls, wired to hand each page back in memory.
private struct ScannerDeviceView: NSViewRepresentable {
    let device: ICScannerDevice
    let onScan: (Data) -> Void

    func makeNSView(context: Context) -> IKScannerDeviceView {
        let view = IKScannerDeviceView()
        view.delegate = context.coordinator
        view.hasDisplayModeSimple = true
        view.hasDisplayModeAdvanced = true
        view.mode = .advanced
        // In memory rather than to a folder: the pages are on their way into a
        // document that hasn't been saved anywhere yet, and leaving a copy of
        // every scan in Pictures is not what anyone asked for.
        view.transferMode = .memoryBased
        view.displaysDownloadsDirectoryControl = false
        view.displaysPostProcessApplicationControl = false
        view.scannerDevice = device
        return view
    }

    func updateNSView(_ view: IKScannerDeviceView, context: Context) {
        context.coordinator.onScan = onScan
        if view.scannerDevice !== device { view.scannerDevice = device }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    final class Coordinator: NSObject, IKScannerDeviceViewDelegate {
        var onScan: (Data) -> Void

        init(onScan: @escaping (Data) -> Void) {
            self.onScan = onScan
        }

        /// One page, as the TIFF a memory-based transfer produces.
        ///
        /// Only this one of the delegate's two shapes is implemented, and
        /// deliberately: implementing the band-by-band pair as well would mean
        /// those get called *instead*, and reassembling a page out of bands is
        /// work the framework has already done.
        func scannerDeviceView(
            _ scannerDeviceView: IKScannerDeviceView!,
            didScanTo url: URL!,
            fileData data: Data!,
            error: (any Error)!
        ) {
            guard error == nil else { return }
            if let data, !data.isEmpty {
                onScan(data)
            } else if let url, let read = try? Data(contentsOf: url) {
                onScan(read)
            }
        }
    }
}
