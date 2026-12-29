import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// `GET/POST /api/v1/backends`: whether each agent CLI on the Mac (Copilot, Claude Code,
/// Antigravity, Codex) is installed and signed in, its account, limits and last real run. Never a
/// token. A signed-out backend is skipped by the Mac's routing until it's signed in again.
struct CantripBackendsSnapshot: Decodable, Equatable {
    var backends: [CantripBackendStatus]
    var checkInterval: Int?
    /// What a Sign In, Cancel or Update Now did ("Finish signing in in Terminal on the Mac.", "Updating Codex…").
    var message: String?
    /// Whether the Mac updates the CLIs by itself (Macs from 1.1.23).
    var autoUpdate: Bool?
    /// The Mac's GitHub CLI sign-in; absent from Macs before it was reported.
    var github: CantripGitHubAuth?
}

/// The Mac's GitHub CLI (`gh`) sign-in on github.com (`GitHubAuthMonitor` on the Mac): who's signed
/// in, whether that's the active account and its scopes. Never a token.
struct CantripGitHubAuth: Decodable, Equatable {
    struct Account: Decodable, Equatable {
        var login: String
        var active: Bool
        var valid: Bool?
        var scopes: [String]?
    }

    /// signedIn, needsSignIn, signedOut, notInstalled or unknown (anything newer reads as unknown).
    var state: String
    var host: String?
    var login: String?
    var scopes: [String]?
    var accounts: [Account]?
    var checkedAt: String?
    var checking: Bool?
}

/// What Settings' "GitHub on your Mac" row says for the Mac's gh sign-in.
struct CantripGitHubPresentation: Equatable {
    var detail: String
    var warning = false
    var button: String
    /// Signed in: Sign In Again is the quieter of the two.
    var prominent = true
    var buttonEnabled = true

    static let neutral = "GitHub CLI (gh), shared by every backend"

    /// `loaded` is false until the Mac's backends have answered once.
    static func make(_ github: CantripGitHubAuth?, loaded: Bool) -> CantripGitHubPresentation {
        guard loaded else { return .init(detail: "Checking GitHub on your Mac…", button: "Sign In…", prominent: false) }
        // An older Mac doesn't say; that isn't the same as signed out.
        guard let github else {
            return .init(detail: "\(neutral). Update Cantrip on your Mac to see who's signed in.", button: "Sign In…",
                         prominent: false)
        }
        let others = (github.accounts?.count ?? 0) - 1
        switch github.state {
        case "signedIn" where github.login != nil:
            let more = others > 0 ? " (\(others) more account\(others == 1 ? "" : "s"))" : ""
            return .init(detail: "Signed in as \(github.login!)\(more)", button: "Sign In Again…", prominent: false)
        case "needsSignIn":
            let who = github.login.map { "\($0)'s" } ?? "The"
            return .init(detail: "\(who) GitHub sign-in on your Mac has expired. Sign in again.", warning: true,
                         button: "Sign In…")
        case "signedOut":
            return .init(detail: "Not signed in. Pushes, pull requests and GitHub Builds need it.", warning: true,
                         button: "Sign In…")
        case "notInstalled":
            return .init(detail: "The GitHub CLI (gh) isn't installed on your Mac. Install it there (brew install gh), then sign in.",
                         warning: true, button: "Sign In…", buttonEnabled: false)
        default:
            if github.checking == true { return .init(detail: "Checking GitHub on your Mac…", button: "Sign In…", prominent: false) }
            return .init(detail: "Couldn't check GitHub on your Mac just now. \(neutral).", button: "Sign In…",
                         prominent: false)
        }
    }
}

struct CantripBackendStatus: Decodable, Equatable, Identifiable {
    struct Quota: Decodable, Equatable {
        var name: String
        var usedPercent: Double?
        var resetsAt: String?
    }

    struct Event: Decodable, Equatable {
        var message: String
        var at: String
    }

    /// Keeping its CLI current (Macs from 1.1.23); nil from older Macs.
    struct Update: Decodable, Equatable {
        /// `idle`, `waiting` or `updating`.
        var state: String
        var message: String?
        var at: String?
        /// `updated`, `upToDate`, `rolledBack` or `failed`.
        var outcome: String?
        var auto: Bool
        var canUpdate: Bool
    }

    struct SignIn: Decodable, Equatable {
        /// `deviceCode` (a link and a code to enter on its page), `pasteCode` (a link whose page gives
        /// a code to paste here) or `terminal` (only on the Mac).
        var mode: String
        var command: String
        var hint: String
        var url: String?
        var code: String?
        var startedAt: String?
        var message: String?
        /// A pasted-code sign-in in progress: `starting`, `waiting` (for the code) or `checking` it.
        var codeEntry: String?
        /// It ended without signing in: Terminal on the Mac is the other way.
        var offersTerminal: Bool?

        /// Asks a Mac that takes pasted codes for that; an older one keeps its own way.
        var startFields: [String: String] { mode == "pasteCode" ? ["method": "code"] : [:] }
    }

    var id: String
    var name: String
    /// `ready`, `signedOut`, `outOfQuota`, `notInstalled` or `unknown`.
    var state: String
    var summary: String
    var path: String?
    var version: String?
    var signedIn: Bool?
    var account: String?
    var authMethod: String?
    var plan: String?
    var quota: [Quota]?
    var limitedUntil: String?
    var lastSuccessAt: String?
    var lastAuthError: Event?
    var checkedAt: String?
    var checking: Bool?
    var unavailable: Bool?
    var problem: String?
    var signIn: SignIn
    var update: Update?

    var isChecking: Bool { checking == true }
    var isUpdating: Bool { update?.state == "updating" }
    var isSigningIn: Bool { signIn.code != nil || signIn.codeEntry != nil }
}

/// The words every Cantrip client uses for a backend's status (Cantrip's own Settings says the same).
enum CantripBackendText {
    struct Line: Equatable, Hashable {
        var text: String
        var warning = false
    }

    static func stateLabel(_ status: CantripBackendStatus) -> String {
        if status.isChecking { return "Checking…" }
        let label: String
        switch status.state {
        case "ready": label = "Ready"
        case "signedOut": label = "Signed out"
        case "outOfQuota": label = "Out of quota"
        case "notInstalled": label = "Not installed"
        default: label = "Unknown"
        }
        return label
    }

    static func isProblem(_ status: CantripBackendStatus) -> Bool {
        status.state == "signedOut" || status.state == "outOfQuota"
    }

    static func offersSignIn(_ status: CantripBackendStatus) -> Bool {
        status.state != "notInstalled" && (status.state == "signedOut" || status.signedIn != true)
    }

    static func signInNote(_ status: CantripBackendStatus) -> String? {
        if let message = status.signIn.message { return message }
        return status.signIn.mode == "terminal" && offersSignIn(status) ? status.signIn.hint : nil
    }

    /// The row's one line under the state: who's signed in and the limit closest to full, or why not.
    static func brief(_ status: CantripBackendStatus) -> String {
        guard status.state == "ready" else { return status.summary }
        let top = (status.quota ?? []).max { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) }
        let quota = top.flatMap { quota in quota.usedPercent.map { "\(quota.name) \(Int($0.rounded()))% used" } }
        let parts = [status.account ?? status.authMethod, status.plan, quota].compactMap { $0 }
        return parts.isEmpty ? status.summary : parts.joined(separator: " · ")
    }

    static func lines(_ status: CantripBackendStatus, now: Date = Date()) -> [Line] {
        var lines = [Line(text: status.summary)]
        if status.state == "notInstalled" { lines.append(Line(text: "Install \(status.name) on the Mac to use it.")) }
        if let path = status.path {
            lines.append(Line(text: "Installed: \(path)" + (status.version.map { " · \($0)" } ?? "")))
        }
        let account = [status.account, status.authMethod, status.plan].compactMap { $0 }
        if !account.isEmpty { lines.append(Line(text: "Account: " + account.joined(separator: " · "))) }
        for quota in status.quota ?? [] {
            let used = quota.usedPercent.map { "\(Int(min(100, max(0, $0)).rounded()))% used" } ?? "usage unknown"
            lines.append(Line(text: "\(quota.name): \(used)" + (time(quota.resetsAt, now: now).map { " · resets \($0)" } ?? "")))
        }
        if let success = time(status.lastSuccessAt, now: now) { lines.append(Line(text: "Last successful run: \(success)")) }
        if let error = status.lastAuthError {
            lines.append(Line(text: "Last sign-in error: \(error.message)" + (time(error.at, now: now).map { " (\($0))" } ?? ""),
                              warning: true))
        }
        if status.state == "unknown", let problem = status.problem, problem != status.summary {
            lines.append(Line(text: problem, warning: true))
        }
        if let update = status.update.flatMap({ updateLine($0, now: now) }) { lines.append(update) }
        lines.append(Line(text: status.isChecking ? "Checking now…"
                          : time(status.checkedAt, now: now).map { "Checked \($0)" } ?? "Not checked yet"))
        return lines
    }

    /// What keeping the CLI current did last, or is waiting for.
    static func updateLine(_ update: CantripBackendStatus.Update, now: Date = Date()) -> Line? {
        switch update.state {
        case "updating": return Line(text: "Updating the CLI now…")
        case "waiting": return update.message.map { Line(text: $0) }
        default:
            guard let message = update.message else { return update.auto ? nil : Line(text: "Automatic updates are off") }
            return Line(text: "Last update: \(message)" + (time(update.at, now: now).map { " (\($0))" } ?? ""),
                        warning: update.outcome == "rolledBack" || update.outcome == "failed")
        }
    }

    static func time(_ iso: String?, now: Date = Date()) -> String? {
        guard let iso else { return nil }
        let formatter = ISO8601DateFormatter()
        var date = formatter.date(from: iso)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = formatter.date(from: iso)
        }
        guard let date else { return nil }
        let style: Date.FormatStyle = Calendar.current.isDate(date, inSameDayAs: now)
            ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute()
        return date.formatted(style)
    }

    static let unsupported = "Update and reopen Cantrip on your Mac to see its backends."
}

/// The snapshot, kept current while a Backends screen is open: every 8 seconds, every 1.5
/// while a check or a sign-in is moving.
@MainActor
final class CantripBackendsStore: ObservableObject {
    @Published var snapshot: CantripBackendsSnapshot?
    @Published var error: String?
    @Published var message: String?
    @Published var working: String?
    let remote: CantripRemoteModel

    init(remote: CantripRemoteModel, snapshot: CantripBackendsSnapshot? = nil) {
        self.remote = remote
        self.snapshot = snapshot
    }

    func status(_ id: String) -> CantripBackendStatus? { snapshot?.backends.first { $0.id == id } }

    var isBusy: Bool {
        (snapshot?.backends.contains { $0.isChecking || $0.isSigningIn || $0.isUpdating } ?? false) || snapshot?.github?.checking == true
    }

    func load() async {
        do {
            snapshot = try await remote.backends()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func poll() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: .milliseconds(isBusy ? 1_500 : 8_000))
        }
    }

    /// Check now (one backend, or all with `id` nil), Sign In, Submit a pasted code, Cancel or Update Now.
    func act(_ action: String, id: String? = nil, fields: [String: String] = [:]) {
        working = action
        if action == "check" { message = "Checking…" }
        Task {
            defer { working = nil }
            var body: [String: Any] = fields
            body["action"] = action
            if let id { body["id"] = id }
            if let updated = await remote.backendsAction(body) {
                snapshot = updated
                error = nil
                // A sign-in's next step shows in its row (the code, or where to finish).
                message = action == "check" ? "Checking…" : action == "update" ? updated.message : nil
            } else {
                error = remote.errorMessage ?? "That didn't go through."
            }
            try? await Task.sleep(for: .milliseconds(800))
            await load()
            if message == "Checking…", !isBusy { message = nil }
        }
    }
}

/// Settings' Backends section (Tools & sign-ins): one row per backend CLI on the Mac.
struct CantripBackendsSection: View {
    @StateObject private var store: CantripBackendsStore

    init(remote: CantripRemoteModel, snapshot: CantripBackendsSnapshot? = nil) {
        _store = StateObject(wrappedValue: CantripBackendsStore(remote: remote, snapshot: snapshot))
    }

    var body: some View {
        CantripBackendsList(store: store)
    }

    static let explanation = CantripBackendsList.explanation
}

/// The Backends section on a store kept by its page (Settings' Tools & sign-ins shares it with
/// the GitHub row), polling while it shows.
struct CantripBackendsList: View {
    @ObservedObject var store: CantripBackendsStore

    var body: some View {
        Section {
            if let error = store.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if let message = store.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            ForEach(store.snapshot?.backends ?? []) { status in
                #if os(macOS)
                CantripBackendRow(status: status, store: store)
                #else
                NavigationLink { CantripBackendDetail(id: status.id, store: store) } label: {
                    CantripBackendSummary(status: status, store: store)
                }
                .accessibilityIdentifier("backends.\(status.id)")
                #endif
            }
            if store.snapshot != nil {
                Button("Check All Now") { store.act("check") }
                    .disabled(store.working != nil)
                    .accessibilityLabel("Check every backend now")
                    .accessibilityIdentifier("backends.checkAll")
            }
            #if os(macOS)
            Text(Self.explanation).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
        } header: {
            Text("Backends")
        } footer: {
            #if os(iOS)
            Text(Self.explanation)
            #endif
        }
        .task { await store.poll() }
    }

    static let explanation = "Whether each agent CLI on your Mac is installed and signed in. Cantrip checks on launch, every 30 minutes and after a sign-in error; a signed-out backend is skipped and your backups run instead."
}

/// A whole sheet of backends, for the alert that one went signed out or came back.
struct CantripBackendsView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CantripSheetStack(embedded: false) {
            List { CantripBackendsSection(remote: remote) }
                .navigationTitle("Backends")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

/// iPhone's row: name, state and the line that matters; Sign In when it needs one.
struct CantripBackendSummary: View {
    let status: CantripBackendStatus
    @ObservedObject var store: CantripBackendsStore

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(status.name)
                Text(CantripBackendText.stateLabel(status)).font(.caption).foregroundStyle(stateColor(status))
                Text(CantripBackendText.brief(status)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if let code = status.signIn.code {
                Text(code).font(.callout.monospaced().weight(.semibold))
                    .accessibilityLabel("Sign-in code waiting")
            } else if let step = status.signIn.codeEntry {
                // The row opens the page with the link and the field.
                Text(step == "waiting" ? "Waiting for code" : step == "checking" ? "Checking code…" : "Starting…")
                    .font(.callout).foregroundStyle(.secondary)
            } else if CantripBackendText.offersSignIn(status), status.signIn.mode == "pasteCode" {
                // Signing in goes on on the backend's page (a link, then a field), so the row just opens it.
                Text("Sign In…").foregroundStyle(.tint).fixedSize()
            } else if CantripBackendText.offersSignIn(status) {
                Button("Sign In…") { store.act("signIn", id: status.id, fields: status.signIn.startFields) }
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .disabled(store.working != nil)
                    .accessibilityLabel("Sign in to \(status.name)")
            }
        }
    }
}

/// One backend's page: everything Cantrip knows, Check Now and Sign In, and the device code.
struct CantripBackendDetail: View {
    let id: String
    @ObservedObject var store: CantripBackendsStore

    var body: some View {
        List {
            if let status = store.status(id) {
                // What's next comes first while there's a sign-in to do.
                let signsIn = status.isSigningIn || CantripBackendText.offersSignIn(status)
                if signsIn { Section { CantripBackendSignIn(status: status, store: store) } }
                Section {
                    ForEach(CantripBackendText.lines(status), id: \.self) { line in
                        Text(line.text).font(.subheadline)
                            .foregroundStyle(line.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                            .textSelection(.enabled)
                    }
                } header: {
                    Text(CantripBackendText.stateLabel(status))
                }
                Section {
                    if !signsIn { CantripBackendSignIn(status: status, store: store) }
                    Button("Check Now") { store.act("check", id: id) }
                        .disabled(store.working != nil || status.isChecking)
                        .accessibilityLabel("Check \(status.name) now")
                    if status.update?.canUpdate == true {
                        Button("Update Now") { store.act("update", id: id) }
                            .disabled(store.working != nil)
                            .accessibilityLabel("Update \(status.name) now")
                            .accessibilityIdentifier("backends.update.\(status.id)")
                    }
                }
            }
            if let message = store.message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            if let error = store.error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
        }
        .navigationTitle(store.status(id)?.name ?? "Backend")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.poll() }
    }
}

/// Sign In, its device code or the field for a pasted one (with the link and Copy), Cancel, or why it
/// has to happen on the Mac.
struct CantripBackendSignIn: View {
    let status: CantripBackendStatus
    @ObservedObject var store: CantripBackendsStore
    @Environment(\.openURL) private var openURL

    var body: some View {
        content.onChange(of: status.signIn.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    /// A pasted-code attempt that ended without signing in.
    private var failed: Bool { status.signIn.offersTerminal == true }

    @ViewBuilder private var content: some View {
        if let code = status.signIn.code {
            VStack(alignment: .leading, spacing: 8) {
                Text(status.signIn.message ?? "Open the link on any device and enter the code.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(code).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled)
                    .accessibilityLabel("Sign-in code \(code.map(String.init).joined(separator: " "))")
                HStack(spacing: 12) {
                    if let link = status.signIn.url.flatMap(URL.init(string:)) {
                        Button("Open Link") { openURL(link) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel("Open the \(status.name) sign-in page")
                    }
                    Button("Copy Code") { copy(code) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Copy the \(status.name) sign-in code")
                    Spacer(minLength: 0)
                    Button("Cancel", role: .cancel) { store.act("cancelSignIn", id: status.id) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Cancel the \(status.name) sign-in")
                }
            }
            .padding(.vertical, 4)
        } else if let step = status.signIn.codeEntry {
            CantripPasteCodeSignIn(status: status, step: step, store: store)
        } else {
            if failed, let note = status.signIn.message {
                Label(note, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if CantripBackendText.offersSignIn(status) {
                Button("Sign In…") { store.act("signIn", id: status.id, fields: status.signIn.startFields) }
                    .disabled(store.working != nil)
                    .accessibilityLabel("Sign in to \(status.name)")
                    .accessibilityIdentifier("backends.signIn.\(status.id)")
                if failed {
                    Button("Use Terminal on the Mac") { store.act("signIn", id: status.id, fields: ["method": "terminal"]) }
                        .disabled(store.working != nil)
                        .accessibilityLabel("Use Terminal on the Mac, \(status.name) sign-in")
                        .accessibilityIdentifier("backends.terminal.\(status.id)")
                }
            }
            if !failed, let note = CantripBackendText.signInNote(status) {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func copy(_ code: String) {
        copyText(code)
        store.message = "Code copied."
    }
}

/// A sign-in whose page gives a code to paste back: the link, then the field. The code lives only
/// here until it's sent, and the Mac never sends it back.
struct CantripPasteCodeSignIn: View {
    let status: CantripBackendStatus
    /// `starting`, `waiting` or `checking`.
    let step: String
    @ObservedObject var store: CantripBackendsStore
    @State private var code = ""
    @FocusState private var editing: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if step != "waiting" { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(status.signIn.message ?? "Open the link on any device and sign in. Copy the code on that page and paste it here.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let address = status.signIn.url, let link = URL(string: address) {
                HStack(spacing: 12) {
                    openButton(link)
                    Button("Copy Link") {
                        copyText(address)
                        store.message = "Link copied."
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Copy Link, \(status.name) sign-in")
                }
            }
            if step != "starting" { field.disabled(step != "waiting") }
            HStack(spacing: 12) {
                if step != "starting" { submitButton.disabled(step != "waiting") }
                Spacer(minLength: 0)
                Button(role: .cancel) {
                    code = ""
                    store.act("cancelSignIn", id: status.id)
                } label: {
                    Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel, \(status.name) sign-in")
                .accessibilityIdentifier("backends.cancel.\(status.id)")
            }
        }
        .padding(.vertical, 4)
        .onChange(of: step) { before, now in
            // Asked for again: ready to paste into.
            if before == "checking", now == "waiting" { editing = true }
        }
    }

    /// The next step is the filled button: the link first, then Submit once there's a code.
    @ViewBuilder private func openButton(_ link: URL) -> some View {
        let button = Button("Open Link") { openURL(link) }
            .accessibilityLabel("Open Link, \(status.name) sign-in")
            .accessibilityIdentifier("backends.openLink.\(status.id)")
        if isEmpty { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }

    private var submitButton: some View {
        Button("Submit Code", action: submit)
            .buttonStyle(.borderedProminent)
            .disabled(isEmpty || store.working != nil)
            .accessibilityLabel("Submit Code, \(status.name) sign-in")
            .accessibilityIdentifier("backends.submitCode.\(status.id)")
    }

    private var field: some View {
        HStack(spacing: 8) {
            TextField("Paste the code", text: $code)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.send)
                #endif
                .onSubmit(submit)
                .focused($editing)
                .accessibilityLabel("\(status.name) sign-in code")
                .accessibilityIdentifier("backends.code.\(status.id)")
            #if os(iOS)
            PasteButton(payloadType: String.self) { pasted in
                Task { @MainActor in code = pasted.first ?? "" }
            }
            .labelStyle(.iconOnly)
            .tint(.secondary)
            .accessibilityLabel("Paste the \(status.name) sign-in code")
            #endif
        }
    }

    private var isEmpty: Bool { code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard !isEmpty, store.working == nil else { return }
        let sent = code
        code = ""
        store.act("submitSignInCode", id: status.id, fields: ["code": sent])
    }
}

private func copyText(_ text: String) {
    #if os(iOS)
    UIPasteboard.general.string = text
    #else
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #endif
}

#if os(macOS)
/// The Mac Home window's row, as Cantrip's own Settings shows it: name, state and actions, then the details.
struct CantripBackendRow: View {
    let status: CantripBackendStatus
    @ObservedObject var store: CantripBackendsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(status.name).fontWeight(.medium)
                Text(CantripBackendText.stateLabel(status)).font(.caption).foregroundStyle(stateColor(status))
                Spacer(minLength: 8)
                Button("Check Now") { store.act("check", id: status.id) }
                    .disabled(store.working != nil || status.isChecking)
                    .accessibilityLabel("Check \(status.name) now")
                    .fixedSize()
                if status.update?.canUpdate == true {
                    Button("Update Now") { store.act("update", id: status.id) }
                        .disabled(store.working != nil)
                        .accessibilityLabel("Update \(status.name) now")
                        .fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                ForEach(CantripBackendText.lines(status), id: \.self) { line in
                    Text(line.text).foregroundStyle(line.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .textSelection(.enabled)
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            CantripBackendSignIn(status: status, store: store)
                .font(.caption)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(status.name): \(CantripBackendText.stateLabel(status))")
    }
}
#endif

private func stateColor(_ status: CantripBackendStatus) -> Color {
    if status.isChecking { return .secondary }
    if CantripBackendText.isProblem(status) { return .orange }
    return .secondary
}

#if DEBUG
/// Claude Code's page during a sign-in (`waiting` for the code, or `failed`), for previews and
/// `Scripts/cantrip-verify`.
struct CantripPasteSignInFixtureScreen: View {
    @StateObject private var store: CantripBackendsStore

    @MainActor init(screen: String, remote: CantripRemoteModel) {
        let signIn = screen == "failed" ? """
        "offersTerminal": true,
        "message": "Claude Code couldn't sign in with that code. Sign in again for a new link, or use Terminal on the Mac."
        """ : """
        "codeEntry": "waiting", "url": "https://claude.example/oauth/authorize?client_id=preview",
        "message": "Open the link on any device and sign in. Copy the code on that page and paste it here."
        """
        let json = """
        {"backends": [{"id": "claude", "name": "Claude Code", "state": "signedOut", "signedIn": false,
          "summary": "Skipped by routing: your backups run until you sign in.",
          "signIn": {"mode": "pasteCode", "command": "claude auth login", "hint": "", \(signIn)}}]}
        """
        _store = StateObject(wrappedValue: CantripBackendsStore(
            remote: remote, snapshot: try? JSONDecoder().decode(CantripBackendsSnapshot.self, from: Data(json.utf8))))
    }

    var body: some View {
        NavigationStack { CantripBackendDetail(id: "claude", store: store) }
    }
}

#Preview("Paste a sign-in code") { CantripPasteSignInFixtureScreen(screen: "waiting", remote: CantripRemoteModel()) }

#Preview("Sign-in ended, Terminal offered") { CantripPasteSignInFixtureScreen(screen: "failed", remote: CantripRemoteModel()) }
#endif
