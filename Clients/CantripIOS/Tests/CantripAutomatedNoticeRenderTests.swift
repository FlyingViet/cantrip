import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// Layout, Dynamic Type, and visual render checks for `CantripAutomatedNoticeRow` across iPhone compact,
/// iPhone Duo unfolded, Dark Mode, and Light Mode.
@MainActor
final class CantripAutomatedNoticeRenderTests: XCTestCase {
    private let bloatedWaitPrompt = """
    (Automated: your wait “Waits for nightly build to finish” ended: process 77469 exited with status 0 after 23 min.)

    Its last output (/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log):
    ```
    1390.83 real   4544.44 user   1168.60 sys
         17215143936 maximum resident set size
                   0 average shared memory size
                   0 average unshared data size
                   0 average unshared stack size
            14797392 page reclaims
                2591 page faults
                   0 swaps
                   0 block input operations
                   0 block output operations
                   0 messages sent
                   0 messages received
                   0 signals received
              842103 voluntary context switches
              191204 involuntary context switches
    benchmark_done=1
    ```

    Do the step it was waiting for now, or say why not.
    """

    private let warningWaitPrompt = """
    (Automated: your wait “Wait for Release archive upload” ended: process 8112 exited with status 1 after 4 min.)

    Its last output (/Users/example/.cache/Cantrip/home/waits/ARCHIVE.log):
    ```
    error: exportArchive failed with exit code 1
    ```

    Do the step it was waiting for now, or say why not.
    """

    private func fittingSize(
        _ view: some View,
        width: CGFloat,
        size: DynamicTypeSize = .large,
        colorScheme: ColorScheme = .dark,
        sizeClass: UserInterfaceSizeClass = .compact
    ) -> CGSize {
        let wrapped = view
            .dynamicTypeSize(size)
            .environment(\.colorScheme, colorScheme)
            .environment(\.horizontalSizeClass, sizeClass)
        let host = UIHostingController(rootView: wrapped)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    private func renderPNG(
        _ view: some View,
        width: CGFloat,
        height: CGFloat,
        colorScheme: ColorScheme,
        sizeClass: UserInterfaceSizeClass,
        filename: String
    ) {
        guard let outputDir = ProcessInfo.processInfo.environment["AUTOMATED_NOTICE_ARTIFACT_DIR"],
              !outputDir.isEmpty else { return }
        let dir = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let root = view
            .environment(\.colorScheme, colorScheme)
            .environment(\.horizontalSizeClass, sizeClass)
            .frame(width: width, height: height, alignment: .top)
            .background(CantripHomeTheme.canvasSurface(for: colorScheme))
        let host = UIHostingController(rootView: root)
        host.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        host.view.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        host.view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        let image = renderer.image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        if let data = image.pngData() {
            try? data.write(to: dir.appendingPathComponent(filename))
        }
    }

    func testCollapsedNoticeReplacesFullScreenBubbleAndExpandsCleanly() throws {
        let notice = try XCTUnwrap(CantripAutomatedNotice.parse(bloatedWaitPrompt))
        let collapsed = CantripAutomatedNoticeRow(notice: notice, messageID: "wait-1", clock: "8:45 AM")
        let expanded = CantripAutomatedNoticeRow(notice: notice, messageID: "wait-1", clock: "8:45 AM", initiallyExpanded: true)

        let compactCollapsed = fittingSize(collapsed, width: 358, sizeClass: .compact)
        let compactExpanded = fittingSize(expanded, width: 358, sizeClass: .compact)
        XCTAssertLessThan(compactCollapsed.height, 90, "Collapsed notice must stay compact on iPhone")
        XCTAssertGreaterThan(compactExpanded.height, compactCollapsed.height + 160,
                             "Expanded notice reveals the full raw prompt & log output")

        let duoCollapsed = fittingSize(collapsed, width: 700, sizeClass: .regular)
        XCTAssertLessThan(duoCollapsed.height, 60, "Collapsed notice fits on one quiet row on unfolded Duo / iPad")

        let ax5 = fittingSize(collapsed, width: 320, size: .accessibility5, sizeClass: .compact)
        XCTAssertLessThanOrEqual(ax5.width, 320.5, "Accessibility Dynamic Type must wrap without horizontal overflow")
        XCTAssertGreaterThan(ax5.height, compactCollapsed.height * 1.6, "Accessibility Dynamic Type wraps cleanly")

        // Render verification snapshots across Dark/Light + iPhone Compact / Duo Unfolded + Collapsed/Expanded.
        let warnNotice = try XCTUnwrap(CantripAutomatedNotice.parse(warningWaitPrompt))
        let sampleColumn = VStack(alignment: .leading, spacing: 14) {
            CantripAutomatedNoticeRow(notice: notice, messageID: "wait-ok", clock: "8:45 AM")
            CantripAutomatedNoticeRow(notice: warnNotice, messageID: "wait-warn", clock: "8:49 AM")
            Text("Checked the nightly build log: 1390.83s real, exit 0, benchmark_done=1.")
                .font(.callout)
                .foregroundStyle(.primary)
        }
        .padding(16)

        renderPNG(sampleColumn, width: 390, height: 280, colorScheme: .dark, sizeClass: .compact, filename: "iphone-dark-collapsed.png")
        renderPNG(sampleColumn, width: 390, height: 280, colorScheme: .light, sizeClass: .compact, filename: "iphone-light-collapsed.png")
        renderPNG(
            VStack(alignment: .leading, spacing: 14) {
                CantripAutomatedNoticeRow(notice: notice, messageID: "wait-ok-open", clock: "8:45 AM", initiallyExpanded: true)
            }.padding(16),
            width: 390, height: 420, colorScheme: .dark, sizeClass: .compact, filename: "iphone-dark-expanded.png"
        )
        renderPNG(sampleColumn, width: 760, height: 230, colorScheme: .dark, sizeClass: .regular, filename: "duo-dark-collapsed.png")
    }
}
