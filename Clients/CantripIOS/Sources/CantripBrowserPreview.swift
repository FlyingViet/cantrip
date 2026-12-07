import SwiftUI

/// A frame from the Mac's agent-only Chrome (`GET /api/v1/browser/frame`).
struct CantripBrowserFrame: Decodable, Equatable {
    let data: Data
    let width: Int
    let height: Int
    let url: String
    let title: String
    let active: Bool
    let capturedAt: String
    /// Grows with each new picture; older Macs leave it out (then clients poll).
    let seq: Int?
}

/// Pure presentation rules shared across Familiar, Cantrip iOS, Gateway Mac, and unit tests.
enum CantripBrowserPreviewLogic {
    /// Show the browser preview only while the assistant reply is actively streaming and has used browser tools.
    static func showsPreview(for activities: [CantripRemoteActivity], live: Bool) -> Bool {
        live && activities.contains(where: { $0.browser == true })
    }

    /// Stable key for the latest browser tool call in a reply, used to re-arm the preview if browsing resumes mid-turn.
    static func latestActivityKey(in activities: [CantripRemoteActivity]) -> String {
        activities.last(where: { $0.browser == true })?.id ?? ""
    }

    /// True when the Mac reports the browser is no longer active (HTTP 404).
    static func isInactiveError(_ error: Error) -> Bool {
        if case CantripRemoteError.http(404, _) = error { return true }
        return false
    }

    /// True when a frame or state should hide the inline preview card.
    static func shouldDisplayCard(live: Bool, inactive: Bool, hasImage: Bool, hasError: Bool) -> Bool {
        guard live, !inactive else { return false }
        return hasImage || hasError
    }
}

/// Live picture of the agent-only Chrome under an active reply while it is using browser tools
/// (`activity.browser`). Follows the page while browsing is active and hides automatically once
/// the agent finishes browsing or the reply ends. Tap for a larger view. View only.
struct CantripBrowserPreviewCard: View {
    @ObservedObject var remote: CantripRemoteModel
    let live: Bool
    var activityKey: String = ""
    @State private var image: UIImage?
    @State private var frame: CantripBrowserFrame?
    @State private var error: String?
    @State private var inactive = false
    @State private var expanded = false

    private var showsCard: Bool {
        CantripBrowserPreviewLogic.shouldDisplayCard(
            live: live,
            inactive: inactive,
            hasImage: image != nil,
            hasError: error != nil
        )
    }

    var body: some View {
        Group {
            if showsCard {
                Button { expanded = true } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        ZStack(alignment: .topLeading) {
                            Rectangle().fill(Color.black.opacity(0.85))
                            if let image {
                                Image(uiImage: image).resizable().scaledToFit()
                            } else if let error {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            CantripBrowserBadge(live: live && !inactive)
                                .padding(8)
                        }
                        .aspectRatio(16 / 10, contentMode: .fit)
                        .frame(maxWidth: 520)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.3)))
                        if let caption = frame.map({ $0.title.isEmpty ? $0.url : $0.title }) {
                            Text(caption)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 520, alignment: .leading)
                        }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if let image {
                        Button {
                            ChatImageClipboard.copy(image)
                            CantripAccessibility.announce("Copied image")
                        } label: {
                            Label("Copy Image", systemImage: "doc.on.doc")
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(live ? "Agent browser, live" : "Agent browser")
                .accessibilityValue(frame?.title ?? "")
                .accessibilityHint("Opens a larger live view")
                .accessibilityAddTraits(.isButton)
            }
        }
        .task(id: "\(live)-\(activityKey)") { await poll() }
        #if os(iOS)
        .fullScreenCover(isPresented: $expanded) { CantripBrowserViewer(remote: remote) }
        #else
        .sheet(isPresented: $expanded) {
            CantripBrowserViewer(remote: remote).frame(minWidth: 900, minHeight: 640)
        }
        #endif
    }

    /// Runs while the reply is live and the card is on screen (SwiftUI cancels it when it scrolls away or finishes).
    private func poll() async {
        guard live else {
            inactive = true
            return
        }
        inactive = false
        var seq: Int?
        repeat {
            var delay: Duration = .milliseconds(900)
            if !expanded && CantripBrowserViewer.openCount == 0 {
                do {
                    let result = try await remote.browserFrame(width: 960, after: image == nil ? nil : seq)
                    if !result.frame.active {
                        inactive = true
                        image = nil
                        frame = nil
                        error = nil
                        return
                    }
                    if let next = result.image { image = next }
                    frame = result.frame
                    error = nil
                    seq = result.frame.seq
                    if seq != nil { delay = .zero }
                } catch is CancellationError {
                    return
                } catch {
                    seq = nil
                    if CantripBrowserPreviewLogic.isInactiveError(error) {
                        inactive = true
                        image = nil
                        frame = nil
                        self.error = nil
                        return
                    }
                    if image == nil { self.error = error.localizedDescription }
                }
            }
            if delay > .zero { try? await Task.sleep(for: delay) }
        } while !Task.isCancelled
    }
}

private struct CantripBrowserBadge: View {
    let live: Bool
    var body: some View {
        HStack(spacing: 4) {
            if live { Circle().fill(.red).frame(width: 6, height: 6) }
            Text(live ? "Live" : "Agent Chrome")
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(.black.opacity(0.65), in: Capsule())
    }
}

/// Larger live view of the agent-only Chrome that follows the page as it changes, with
/// the page title and address. Pinch or double-tap to zoom on iPhone.
struct CantripBrowserViewer: View {
    /// Open viewers. Every card pauses while one is open (it shows the same tab).
    static var openCount = 0

    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var frame: CantripBrowserFrame?
    @State private var error: String?
    @State private var ended = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(zoom * pinch)
                        .gesture(MagnificationGesture()
                            .updating($pinch) { value, state, _ in state = value }
                            .onEnded { zoom = min(max(zoom * $0, 1), 4) })
                        .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2 } }
                        .accessibilityLabel("Live view of the agent browser")
                } else if let error {
                    Text(error).foregroundStyle(.secondary).padding()
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(frame.map { $0.title.isEmpty ? "Agent Chrome" : $0.title } ?? "Agent Chrome")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                if let frame {
                    HStack(spacing: 6) {
                        CantripBrowserBadge(live: !ended && frame.active)
                        Text(ended ? "Browser session ended" : frame.url)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
                }
            }
        }
        .onAppear { Self.openCount += 1 }
        .onDisappear { Self.openCount -= 1 }
        .task {
            var seq: Int?
            while !Task.isCancelled {
                var delay: Duration = .seconds(1)
                do {
                    let result = try await remote.browserFrame(width: 1600, after: image == nil ? nil : seq)
                    if let next = result.image { image = next }
                    frame = result.frame
                    error = nil
                    if !result.frame.active {
                        ended = true
                        return
                    }
                    seq = result.frame.seq
                    delay = seq == nil ? .milliseconds(350) : .zero
                } catch is CancellationError {
                    return
                } catch {
                    seq = nil
                    if CantripBrowserPreviewLogic.isInactiveError(error) {
                        ended = true
                        if image == nil { self.error = "The agent browser session has ended." }
                        return
                    }
                    self.error = error.localizedDescription
                }
                if delay > .zero { try? await Task.sleep(for: delay) }
            }
        }
    }
}
