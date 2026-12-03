// The account sheet, email first as on the web (`Login.tsx`) and the
// Mac: an opening page with the alpha warning that asks for the email,
// then the password, as a sign-in when the server knows the address and
// as a new account when it does not (`MonoplanCore.accountExists`, the
// prelogin round trip). Creating an account adopts the local workspace
// the app has been running (`spec/auth.md` §Device pairing) and then
// shows the recovery code once, in place of the form; signing in
// replaces that workspace, which the form says. Recovery stays on the
// web client and the CLI for now. The server is behind the gear in the
// top right of the opening page, as on the Mac, since almost nobody
// changes it: Monoplan's own (the default) or a custom address. The device is named by
// the system (`UIDevice.current.name`, "iPhone" without the
// user-assigned-name entitlement), not asked for.

import MonoplanCore
import SwiftUI
import UIKit

struct SignInView: View {
    enum Mode { case signIn, signUp }

    /// `spec/auth.md`: 10 characters, enforced by every client since
    /// the server never sees the password (`MIN_PASSWORD_LEN` in the CLI).
    static let minPasswordLength = 10

    /// Nil on the opening page; set by the lookup of the email.
    @State private var mode: Mode?
    /// The lookup of the email is in flight.
    @State private var checking = false
    /// A signup's recovery code, held only while the sheet shows it.
    @State private var recoveryCode: String?
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var selfHosted = false
    /// The self-hosted server's URL; read only while `selfHosted`.
    @State private var server = ""
    @State private var showAdvanced = false
    @FocusState private var passwordFocused: Bool

    static let defaultServer = "https://alpha.monoplan.app"

    private var serverText: String { server.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var emailText: String { email.trimmingCharacters(in: .whitespaces) }

    private var resolvedServer: String { selfHosted ? Self.normalise(server) : Self.defaultServer }

    private var busy: Bool { checking || model.signingIn }

    private var canContinue: Bool {
        !busy && !emailText.isEmpty && (!selfHosted || !serverText.isEmpty)
    }

    private var passwordOK: Bool {
        mode == .signUp ? password.count >= Self.minPasswordLength : !password.isEmpty
    }

    private var canSubmit: Bool { canContinue && passwordOK }

    private var title: String { mode == .signUp ? String(localized: "Create Account") : String(localized: "Sign In") }

    var body: some View {
        NavigationStack {
            Group {
                if let code = recoveryCode {
                    RecoveryCodeView(code: code) {
                        recoveryCode = nil
                        dismiss()
                    }
                } else if let mode {
                    passwordForm(mode)
                } else {
                    emailForm
                }
            }
            .toolbar {
                if recoveryCode == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .disabled(busy)
                    }
                }
                // The gear is there while the server can still be chosen:
                // the password page already asked it about the address.
                if recoveryCode == nil, mode == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showAdvanced = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Advanced")
                        .disabled(busy)
                        .popover(isPresented: $showAdvanced) {
                            AdvancedPopover(custom: $selfHosted, address: $server)
                                .presentationCompactAdaptation(.popover)
                        }
                    }
                }
            }
        }
        // The recovery code is shown once: the only way on is Continue.
        .interactiveDismissDisabled(recoveryCode != nil || busy)
        .onDisappear { model.signInError = nil }
    }

    /// The opening page: the welcome with the alpha warning, the email
    /// and Continue. The server is behind the gear in the toolbar.
    private var emailForm: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Welcome to Monoplan")
                        .font(.title2.weight(.semibold))
                    AlphaWarning()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            Section {
                TextField("Email", text: $email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .onSubmit { if canContinue { lookUp() } }
            }
            errorSection
            Section {
                Button {
                    lookUp()
                } label: {
                    HStack {
                        Text("Continue")
                        if checking {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(!canContinue)
            } footer: {
                serverNote
            }
        }
        .authGround()
        .disabled(checking)
        .navigationTitle(Text(verbatim: "Monoplan"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The password page for the address the opening page took: the
    /// email with Change beside it, then the password, with the title
    /// and the footer saying which of the two this is.
    private func passwordForm(_ mode: Mode) -> some View {
        Form {
            Section {
                HStack {
                    Text(verbatim: emailText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change") { changeEmail() }
                }
                SecureField("Password", text: $password)
                    .textContentType(mode == .signUp ? .newPassword : .password)
                    .focused($passwordFocused)
                    .onSubmit { if canSubmit { submit() } }
            } footer: {
                if mode == .signUp {
                    Text("No account uses this email yet. Choose a password of at least \(Self.minPasswordLength) characters to create one. You will get a 12-word recovery code. It is the only way back in if you forget your password: Monoplan cannot reset it for you.")
                } else if model.session?.localOnly == true {
                    Text("Signing in replaces the local workspace on this iPhone with the account's.")
                }
            }
            errorSection
            Section {
                Button {
                    submit()
                } label: {
                    HStack {
                        Text(title)
                        if model.signingIn {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(!canSubmit)
            } footer: {
                serverNote
            }
        }
        .authGround()
        .disabled(model.signingIn)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { passwordFocused = true }
    }

    /// Which server, said only when it is not the usual one.
    @ViewBuilder private var serverNote: some View {
        if resolvedServer != Self.defaultServer {
            Text("Using server \(resolvedServer)")
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder private var errorSection: some View {
        if let error = model.signInError {
            Section {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    /// Continue on the opening page: ask the server whether the address
    /// is an account, and show the password page as a sign-in or as a
    /// new account accordingly. No profile is touched and the engine
    /// keeps running.
    private func lookUp() {
        let server = resolvedServer, address = emailText
        email = address
        checking = true
        model.signInError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try MonoplanCore.accountExists(server: server, email: address) }
            DispatchQueue.main.async {
                checking = false
                switch result {
                case .success(let exists): mode = exists ? .signIn : .signUp
                case .failure(let error): model.signInError = engineErrorMessage(error)
                }
            }
        }
    }

    private func changeEmail() {
        model.signInError = nil
        password = ""
        mode = nil
    }

    private func submit() {
        let creds = SignInCredentials(
            server: resolvedServer, email: emailText,
            password: password, deviceName: UIDevice.current.name)
        switch mode {
        case .signIn:
            model.signIn(creds) { ok in
                if ok { dismiss() }
            }
        case .signUp:
            model.signUp(creds) { code in
                if let code { recoveryCode = code }
            }
        case nil:
            break
        }
    }

    /// A bare host becomes https; a trailing slash would double up
    /// against the `/api/…` paths the client appends.
    static func normalise(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

/// The one time the recovery code is ever shown (the Mac sheet's pane,
/// the web's `Login.tsx`): the twelve words, Copy, and a toggle that
/// gates Continue, so the only way on is to confirm they are written
/// down. There is no Cancel and the sheet cannot be swiped away.
struct RecoveryCodeView: View {
    let code: String
    let onContinue: () -> Void
    @State private var saved = false
    @State private var copied = false

    private var words: [String] { code.split(separator: " ").map(String.init) }

    var body: some View {
        Form {
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2), spacing: 10) {
                    ForEach(Array(words.enumerated()), id: \.offset) { i, word in
                        HStack(spacing: 6) {
                            Text(verbatim: "\(i + 1).").foregroundStyle(.secondary).monospacedDigit()
                            Text(word)
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(code)
                Button(copied ? String(localized: "Copied") : String(localized: "Copy")) {
                    UIPasteboard.general.string = code
                    copied = true
                }
            } footer: {
                Text("Write these 12 words down and keep them somewhere safe. They are shown only once and are the only way to reset a forgotten password.")
            }
            Section {
                Toggle("I have written down these 12 words", isOn: $saved)
            }
            Section {
                Button("Continue") { onContinue() }
                    .disabled(!saved)
            }
        }
        .authGround()
        .navigationTitle("Your Recovery Code")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The server, for both paths: Monoplan's own or a custom address,
/// which is kept while Monoplan's is selected so switching back and
/// forth loses nothing.
private struct AdvancedPopover: View {
    @Binding var custom: Bool
    @Binding var address: String
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Advanced").font(.headline)
            Text("Server").font(.subheadline).foregroundStyle(.secondary)
            Picker("Server", selection: $custom) {
                Text(verbatim: "Monoplan").tag(false)
                Text("Custom").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if custom {
                TextField("Server", text: $address, prompt: Text(verbatim: "https://example.com"))
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($addressFocused)
            }
            Text("The server your account lives on. Leave it alone unless you host your own.")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 300)
        .onChange(of: custom) { _, isCustom in
            if isCustom { addressFocused = true }
        }
    }
}

/// The alpha warning on the opening page: a pale yellow slip with a
/// warning sign in its top left, as on the web (`.auth-screen-welcome`),
/// dimmed in dark mode so it does not glare off the neutral ground.
private struct AlphaWarning: View {
    private static let fill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x3a / 255, green: 0x38 / 255, blue: 0x23 / 255, alpha: 1)
            : UIColor(red: 1, green: 1, blue: 0xcb / 255, alpha: 1)
    })

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "⚠️").accessibilityHidden(true)
            Text("You’re trying an alpha build. This means you might run into some bugs, and all data is deleted once a week.")
        }
        .font(.subheadline)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.fill, in: RoundedRectangle(cornerRadius: 4))
    }
}

private extension View {
    /// The ground of the account sheet's pages: the website hero's
    /// blue-tinted grey in light mode, neutral in dark (the web's
    /// `--brand-bg`).
    func authGround() -> some View {
        scrollContentBackground(.hidden)
            .background(Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0x1c / 255, green: 0x1c / 255, blue: 0x1e / 255, alpha: 1)
                    : UIColor(red: 0xe9 / 255, green: 0xea / 255, blue: 0xf5 / 255, alpha: 1)
            }))
    }
}
