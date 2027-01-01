// The Settings window: the standard macOS preferences layout, a
// toolbar of icon-over-label panes over the selected pane's form, the
// whole window one flat surface (no bar behind the toolbar, no line
// under it) on the main window's own ground (`PaneGround`), so the
// Theme picker shows what it does in the window it is in. Five panes: General (what the app does: startup, the menu
// bar, reminders, sounds), Appearance (how it looks), Account (what a
// user looks at), Devices (the account's devices over the server API)
// and Advanced (the engine process, the profile on disk and its size).
// Panes are SwiftUI views hosted in an AppKit tab view controller, so
// adding one is a view and a `SettingsPane` case.
//
// The app stays an accessory (no Dock icon) even while this window is
// open: an accessory app can activate and give a window key focus, and
// a settings panel does not warrant a Dock presence. The policy flip to
// a regular app is reserved for a real window later.

import AppKit
import ServiceManagement
import SwiftUI
import MonoplanCore
import MonoplanMacKit

/// What the Devices pane calls the server with: the engine's session and
/// device token (never shown, never stored here).
struct APICredential {
    let serverURL: String
    let token: String
    /// This Mac's device id, to mark its row and keep it unrevokable.
    let deviceId: String
}

final class SettingsWindowController: NSWindowController {
    private let model: SettingsModel

    init(
        location: ProfileLocation, engine: EngineController,
        onSignIn: @escaping () -> Void,
        signOut: @escaping (@escaping (Error?) -> Void) -> Void,
        deleteAccount: @escaping (String, @escaping (Error?) -> Void) -> Void,
        credential: @escaping () -> APICredential?
    ) {
        model = SettingsModel(
            location: location, engine: engine, onSignIn: onSignIn, signOut: signOut,
            deleteAccount: deleteAccount, credential: credential)
        // The toolbar tab style: AppKit builds the toolbar from the tab
        // items (one icon + label each). On a tab switch the controller
        // retitles the window from the selected *view controller's*
        // title (not the tab label), and an untitled one reads
        // "Untitled"; so each pane names itself.
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for pane in SettingsPane.allCases {
            let host = NSHostingController(rootView: SettingsPaneView(pane: pane, model: model))
            host.title = pane.label
            let item = NSTabViewItem(viewController: host)
            item.label = pane.label
            item.image = pane.image
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.title = SettingsPane.general.label
        // The content view takes the whole frame, as the main window's:
        // the pane's ground runs to the top edge, under the toolbar.
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .preference
        // One flat surface: the toolbar draws no bar of its own and no
        // line under it, so the pane's ground (`SettingsPaneView`) is
        // what shows behind it.
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .surface1
        window.isReleasedWhenClosed = false
        // A fixed width: only the height is the user's, and a pane
        // taller than the window scrolls. The heights are the pane's,
        // so the toolbar's, which the content runs under, is added.
        let bar = window.frame.height - window.contentLayoutRect.height
        window.setContentSize(NSSize(width: Self.width, height: 360 + bar))
        window.contentMinSize = NSSize(width: Self.width, height: 280 + bar)
        window.contentMaxSize = NSSize(width: Self.width, height: 2000)
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let width: CGFloat = 480

    /// The tray forwards engine state and change events here; the
    /// window does not hook the engine controller itself, so the tray's
    /// own callbacks stay intact.
    func refresh() {
        model.refresh()
    }

    func show() {
        model.refresh()
        model.readStorage()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Open on the Account pane.
    func showAccount() {
        (contentViewController as? NSTabViewController)?.selectedTabViewItemIndex =
            SettingsPane.allCases.firstIndex(of: .account) ?? 0
        show()
    }
}

/// The toolbar's panes, in order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, appearance, account, devices, advanced

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general: return String(localized: "General")
        case .appearance: return String(localized: "Appearance")
        case .account: return String(localized: "Account")
        case .devices: return String(localized: "Devices")
        case .advanced: return String(localized: "Advanced")
        }
    }

    /// The toolbar's glyph. The toolbar scales an image that is not a
    /// symbol to a 32 pt box whatever its size, so the art is drawn in
    /// one with a margin: at 25 pt it is the size a symbol would be.
    var image: NSImage {
        let art: NSImage
        switch self {
        case .general: art = NavArt.settingsGeneral
        case .appearance: art = NavArt.settingsAppearance
        case .account: art = NavArt.settingsAccount
        case .devices: art = NavArt.settingsDevices
        case .advanced: art = NavArt.settingsAdvanced
        }
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { box in
            art.draw(in: box.insetBy(dx: 3.5, dy: 3.5))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label
        return image
    }
}

/// One pane's content.
struct SettingsPaneView: View {
    let pane: SettingsPane
    @ObservedObject var model: SettingsModel
    /// The pane's ground goes by it, as the main window's panes' do.
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial

    var body: some View {
        Group {
            switch pane {
            case .general: GeneralPane(model: model)
            case .appearance: AppearancePane(model: model)
            case .account: AccountPane(model: model)
            case .devices: DevicesPane(model: model)
            case .advanced: AdvancedPane(model: model)
            }
        }
        // A grouped form paints its own backdrop behind the sections (a
        // grey that in dark is lighter than the window's): hidden, so
        // the pane sits on the same ground as the toolbar above it.
        .scrollContentBackground(.hidden)
        // Rows stop at the toolbar: the form scrolls the whole window's
        // height, and the toolbar has no bar of its own to cover them.
        .clipped()
        .background(PaneGround(theme: theme))
    }
}

/// What the panes show: read from the profile files and the engine.
final class SettingsModel: ObservableObject {
    @Published var serverURL: String = "—"
    @Published var signedIn = false
    /// From the engine's account row; nil until it answers.
    @Published var email: String?
    @Published var profilePath: String
    @Published var engineLine: String = String(localized: "Not running")
    /// The package version. The engine's own once it runs (`buildId`
    /// is `version:mtime`, the mtime being the CLI's staleness check,
    /// not something to show); the bundle's until then. Either way the
    /// bundle's commit follows it when the build script recorded one.
    @Published var buildLine: String = SettingsModel.withCommit(SettingsModel.bundleVersion)
    @Published var syncLine: String = "—"
    /// Settings › Appearance. Saved and applied app-wide on change.
    @Published var appearance: AppearancePreference = .load()
    /// Settings › General, read by the tray at the next launch
    /// (`LaunchPreference`).
    @Published var openWindowAtLaunch: Bool = LaunchPreference.openWindow()
    @Published var openAtLogin = false
    @Published var loginError: String?
    @Published var signingOut = false
    @Published var signOutError: String?
    @Published var showDeleteAccount = false
    @Published var deletingAccount = false
    @Published var deleteAccountError: String?
    /// Settings › Devices. Nil until the first load (or without a
    /// signed-in engine); reloaded when the pane appears and after every
    /// rename or revoke, never on doc events (it is server state).
    @Published var devices: [DeviceRow]?
    @Published var devicesError: String?
    @Published var devicesBusy = false
    /// Whether the Devices pane is showing: an engine that comes up (a
    /// sign-in, a start) reloads the list only while it is.
    var devicesVisible = false
    @Published var thisDeviceId: String?
    /// The row the rename sheet is up for.
    @Published var renaming: DeviceRow?
    /// Settings › General: this Mac's image cache, its limit and what
    /// it holds (spec/attachments.md "Image cache"). Nil with no engine
    /// to ask.
    @Published var imageCache: ImageCacheInfo?
    /// Settings › Account: what the account's files use of its limit
    /// (`Engine.storage`). Nil until the server first answers; the last
    /// answer stands while offline.
    @Published var storage: StorageUsage?
    private var storageBusy = false
    /// Whether the Account pane is showing: an engine that comes up
    /// reads the storage only while it is.
    var accountVisible = false

    private let location: ProfileLocation
    private let engine: EngineController
    /// Opens the account window (`Onboarding.swift`), which offers
    /// both signing in and creating an account.
    let onSignIn: () -> Void
    private let signOutAction: (@escaping (Error?) -> Void) -> Void
    private let deleteAccountAction: (String, @escaping (Error?) -> Void) -> Void
    private let credential: () -> APICredential?
    private let api: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()

    init(
        location: ProfileLocation, engine: EngineController,
        onSignIn: @escaping () -> Void,
        signOut: @escaping (@escaping (Error?) -> Void) -> Void,
        deleteAccount: @escaping (String, @escaping (Error?) -> Void) -> Void,
        credential: @escaping () -> APICredential?
    ) {
        self.location = location
        self.deleteAccountAction = deleteAccount
        self.engine = engine
        self.onSignIn = onSignIn
        self.signOutAction = signOut
        self.credential = credential
        profilePath = location.dir.path
        refresh()
    }

    /// Ask the server for the account's storage, off the main thread.
    func readStorage() {
        guard signedIn, !storageBusy, let engine = engine.calls?.engine else { return }
        storageBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let usage = try? engine.storage()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.storageBusy = false
                // Signed out meanwhile: it was that account's.
                if self.signedIn, let usage { self.storage = usage }
            }
        }
    }

    /// Read the image cache's limit and size, off the main thread: the
    /// size is a walk of its files.
    func readImageCache() {
        imageCacheCall { _ in }
    }

    /// Set the image cache's limit, in bytes; 0 turns it off. What is
    /// over it goes at once.
    func setImageCacheLimit(_ bytes: UInt64) {
        imageCache?.limitBytes = bytes
        imageCacheCall { try? $0.setImageCacheLimit(bytes: bytes) }
    }

    func clearImageCache() {
        imageCache?.usedBytes = 0
        imageCacheCall { $0.clearImageCache() }
    }

    private func imageCacheCall(_ change: @escaping (Engine) -> Void) {
        guard let engine = engine.calls?.engine else {
            imageCache = nil
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            change(engine)
            let info = engine.imageCache()
            DispatchQueue.main.async { [weak self] in self?.imageCache = info }
        }
    }

    /// Confirm, then stop the engine and wipe the profile. Local state
    /// only: everything is on the server, and signing in again pulls
    /// it back; a fresh local workspace takes its place meanwhile.
    func signOut() {
        guard Self.confirmSignOut() else { return }
        signingOut = true
        signOutError = nil
        signOutAction { [weak self] error in
            guard let self else { return }
            self.signingOut = false
            self.signOutError = error?.localizedDescription
            self.email = nil
            self.refresh()
        }
    }

    /// The question Sign Out… asks first: true when the user went
    /// ahead.
    static func confirmSignOut() -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Sign out of Monoplan?")
        alert.informativeText = String(localized: "Signing out removes this device's local copy of your data.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Sign Out"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The delete sheet's submit.
    /// The password goes straight to Rust. On success the profile is
    /// wiped, as after Sign Out, and the sheet closes itself.
    func deleteAccount(password: String, done: @escaping (Bool) -> Void) {
        deletingAccount = true
        deleteAccountError = nil
        deleteAccountAction(password) { [weak self] error in
            guard let self else { return }
            self.deletingAccount = false
            self.deleteAccountError = error?.localizedDescription
            if error == nil { self.email = nil }
            self.refresh()
            done(error == nil)
        }
    }

    func refresh() {
        serverURL = location.serverURL ?? "—"
        signedIn = location.hasAccount
        openAtLogin = SMAppService.mainApp.status == .enabled
        // Devices are the account's: nothing to show once signed out,
        // and the pane's own load again once an engine serves (the
        // credential needs one).
        if !signedIn {
            devices = nil
            devicesError = nil
            storage = nil
        }
        switch engine.state {
        case .connecting(let reason):
            engineLine = String(localized: "Not running · \(reason)")
            syncLine = "—"
            buildLine = Self.withCommit(Self.bundleVersion)
        case .connected(let sync):
            if signedIn, devicesVisible, devices == nil, devicesError == nil, !devicesBusy { loadDevices() }
            if accountVisible, storage == nil { readStorage() }
            engineLine = String(localized: "Running")
            buildLine = Self.withCommit(String(MonoplanCore.buildId().split(separator: ":", maxSplits: 1).first ?? ""))
            syncLine = sync.line()
            engine.calls?.run({ try $0.account() }) { [weak self] result in
                if case .success(let account) = result {
                    self?.email = account?.email
                }
            }
        }
    }

    static var bundleVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    /// The short commit `build-app.sh` wrote into Info.plist (a trailing
    /// "+" means the tree was dirty); nil under `swift run`, which has
    /// no bundle.
    static var bundleCommit: String? {
        guard let s = Bundle.main.infoDictionary?["MonoplanGitCommit"] as? String, !s.isEmpty else { return nil }
        return s
    }

    /// "0.0.1-alpha.15 (96e2b3f3a1c0)", or just the version when the
    /// commit is unknown.
    static func withCommit(_ version: String) -> String {
        guard let commit = bundleCommit else { return version }
        return "\(version) (\(commit))"
    }

    /// "Signed in (you@example.com)", or just the state while the
    /// engine has not answered; "Local workspace (no account)" for an
    /// accountless install, which is what a fresh app runs as.
    var statusLine: String {
        guard signedIn else { return String(localized: "Local workspace (no account)") }
        if let email { return String(localized: "Signed in (\(email))") }
        return String(localized: "Signed in")
    }

    func setAppearance(_ pref: AppearancePreference) {
        appearance = pref
        pref.activate()
    }

    func setOpenWindowAtLaunch(_ on: Bool) {
        openWindowAtLaunch = on
        LaunchPreference.setOpenWindow(on)
    }

    // MARK: Devices

    func loadDevices() {
        request({ cred in Devices.list(server: cred.serverURL, token: cred.token) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let data):
                do {
                    self.devices = try Devices.parse(data)
                    self.devicesError = nil
                } catch {
                    self.devicesError = String(localized: "Could not load devices: \(error.localizedDescription)")
                }
            case .failure(DevicesError.notSignedIn):
                // No signed-in engine to ask with: not an error, just
                // nothing to list until there is one.
                self.devices = nil
                self.devicesError = nil
            case .failure(let error):
                self.devices = nil
                self.devicesError = String(localized: "Could not load devices: \(error.localizedDescription)")
            }
        }
    }

    func renameDevice(_ device: DeviceRow, to name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != device.name else { return }
        request({ cred in Devices.rename(server: cred.serverURL, token: cred.token, id: device.id, name: name) }) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result { self.devicesError = error.localizedDescription }
            self.loadDevices()
        }
    }

    /// Confirm, then revoke. Never this Mac: that is Sign Out.
    func revokeDevice(_ device: DeviceRow) {
        guard device.id != thisDeviceId else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Revoke “\(device.name)”?")
        alert.informativeText = String(localized: "It will be signed out and will have to sign in again to reach your account.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Revoke"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        request({ cred in Devices.revoke(server: cred.serverURL, token: cred.token, id: device.id) }) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result { self.devicesError = error.localizedDescription }
            self.loadDevices()
        }
    }

    private enum DevicesError: LocalizedError {
        case notSignedIn
        case badRequest
        case server(String)

        var errorDescription: String? {
            switch self {
            case .notSignedIn: return String(localized: "Not signed in")
            case .badRequest: return String(localized: "The server address is not a URL")
            case .server(let message): return message
            }
        }
    }

    /// One API call: the credential off the main thread (the engine's
    /// `account()` blocks briefly), the request, the reply on main.
    private func request(_ build: @escaping (APICredential) -> URLRequest?,
                         completion: @escaping (Result<Data, Error>) -> Void) {
        devicesBusy = true
        let finish = { [weak self] (result: Result<Data, Error>) in
            DispatchQueue.main.async {
                self?.devicesBusy = false
                completion(result)
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, credential, api] in
            guard let cred = credential() else { return finish(.failure(DevicesError.notSignedIn)) }
            DispatchQueue.main.async { self?.thisDeviceId = cred.deviceId }
            guard let req = build(cred) else { return finish(.failure(DevicesError.badRequest)) }
            api.dataTask(with: req) { data, response, error in
                if let error { return finish(.failure(error)) }
                let data = data ?? Data()
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status) else {
                    return finish(.failure(DevicesError.server(Devices.errorMessage(status: status, body: data))))
                }
                finish(.success(data))
            }.resume()
        }
    }

    func revealProfile() {
        NSWorkspace.shared.activateFileViewerSelecting([location.dir])
    }

    /// System Settings › Login Items, through the app's own identity:
    /// no launchd plist. Only works from an .app bundle.
    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        refresh()
    }
}

/// What the app does on this Mac. Open at login is the system's login
/// item; the launch toggle is the tray's (`LaunchPreference`); the
/// reminder is this Mac's one setting (spec/reminders.md), applied by
/// `ReminderScheduler`.
struct GeneralPane: View {
    @ObservedObject var model: SettingsModel
    @AppStorage(NowEvent.key) private var menuBarEvent = NowEvent.defaultOn
    @AppStorage(ReminderSetting.key) private var reminder = ReminderSetting.defaultValue
    /// Notifications are turned off for the app in System Settings: no
    /// reminder can be shown whatever is picked here.
    @State private var notificationsDenied = false

    var body: some View {
        Form {
            behaviour
            quickEntry
            pictures
            startup
        }
        .formStyle(.grouped)
        .onChange(of: reminder) { remindersChanged() }
        .onAppear {
            readDenied()
            model.readImageCache()
        }
        // Read again on the way back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            readDenied()
        }
    }

    private func readDenied() {
        ReminderScheduler.shared.readDenied { notificationsDenied = $0 }
    }

    /// Schedule by the new setting. Turning it on is when
    /// the system asks whether to allow notifications; a refusal is
    /// read back the next time the app comes forward.
    private func remindersChanged() {
        ReminderScheduler.shared.reschedule(settingsChanged: true)
        readDenied()
    }

    private var behaviour: some View {
        Section {
            Toggle("Show the current event in the menu bar", isOn: $menuBarEvent)
            Picker("Remind me", selection: $reminder) {
                Text("At the time").tag(ReminderSetting.atTime)
                Text("10 minutes before").tag(ReminderSetting.tenMinutes)
                Text("Off").tag(ReminderSetting.off)
            }
            if notificationsDenied {
                Button("Open Notification Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        } footer: {
            if notificationsDenied {
                Text("Notifications are turned off for Monoplan, so no reminders are shown.")
            }
        }
    }

    private var quickEntry: some View {
        Section {
            LabeledContent("Quick entry") { ShortcutRecorder() }
        } footer: {
            Text("Opens a bar over any app that adds what you type to the Inbox.")
        }
    }

    /// This Mac's image cache: how much of the pictures in the notes
    /// it keeps, and what it holds now. With no engine to ask (signed
    /// out) there is no section.
    @ViewBuilder
    private var pictures: some View {
        if let cache = model.imageCache {
            Section {
                Picker("Keep pictures on this Mac", selection: Binding(
                    get: { ImageCacheLimit.nearest(cache.limitBytes) },
                    set: { model.setImageCacheLimit($0.rawValue) }
                )) {
                    Text("Off").tag(ImageCacheLimit.off)
                    Text("Up to 100 MB").tag(ImageCacheLimit.small)
                    Text("Up to 500 MB").tag(ImageCacheLimit.medium)
                    Text("Up to 1 GB").tag(ImageCacheLimit.large)
                }
                LabeledContent("Kept now") {
                    HStack {
                        Text(ByteCountFormatter.string(
                            fromByteCount: Int64(clamping: cache.usedBytes), countStyle: .file))
                            .foregroundStyle(.textSecondary)
                        Button("Clear") { model.clearImageCache() }
                            .disabled(cache.usedBytes == 0)
                    }
                }
            } footer: {
                Text("Pictures in notes are kept encrypted on this Mac, so they show at once and offline. The ones not seen for longest go first.")
            }
        }
    }

    private var startup: some View {
        Section {
            Toggle("Open at login", isOn: Binding(
                get: { model.openAtLogin },
                set: { model.setOpenAtLogin($0) }
            ))
            Toggle("Open window at launch", isOn: Binding(
                get: { model.openWindowAtLaunch },
                set: { model.setOpenWindowAtLaunch($0) }
            ))
        } header: {
            Text("Start up")
        } footer: {
            if let error = model.loginError {
                Text(error).foregroundStyle(.danger)
            }
        }
    }
}

/// How the app looks on this Mac. Appearance drives `NSApp.appearance`;
/// the theme and what the sidebar shows are read by the main window.
struct AppearancePane: View {
    @ObservedObject var model: SettingsModel
    /// Read by the window's sidebar (`MainWindowView`).
    @AppStorage(listCountsKey) private var showListCounts = false
    @AppStorage(navAssignedShownKey) private var navAssignedShown = false
    @AppStorage(navFilesShownKey) private var navFilesShown = false
    @AppStorage(navMiniCalShownKey) private var navMiniCalShown = false
    /// Read by the main window and by this one (`SettingsPaneView`).
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: Binding(
                    get: { model.appearance },
                    set: { model.setAppearance($0) }
                )) {
                    Text("System").tag(AppearancePreference.system)
                    Text("Light").tag(AppearancePreference.light)
                    Text("Dark").tag(AppearancePreference.dark)
                }
                .pickerStyle(.segmented)
                Picker("Theme", selection: $theme) {
                    Text("Glass").tag(ThemePreference.glass)
                    Text("Paper").tag(ThemePreference.paper)
                }
                .pickerStyle(.segmented)
                LabeledContent("Tint") {
                    TintSlider(tint: Binding(
                        get: { TintStore.shared.tint },
                        set: { TintStore.shared.set($0) }))
                }
            }
            // The web's Settings › General › Sidebar.
            Section("Sidebar") {
                Toggle("List counts", isOn: $showListCounts)
                Toggle("Mini calendar", isOn: $navMiniCalShown)
                Toggle("Assigned", isOn: $navAssignedShown)
                Toggle("Files", isOn: $navFilesShown)
            }
        }
        .formStyle(.grouped)
    }
}

struct AccountPane: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            LabeledContent("Server", value: model.serverURL)
            LabeledContent("Status", value: model.statusLine)
            LabeledContent("Sync", value: model.syncLine)
            if model.signedIn {
                LabeledContent("Storage") {
                    if let storage = model.storage {
                        Text("\(AttachmentFiles.storageText(storage.usedBytes)) of \(AttachmentFiles.storageText(storage.limitBytes)) used")
                    } else {
                        Text(verbatim: "—")
                    }
                }
            }
            LabeledContent("") {
                if model.signedIn {
                    Button { model.signOut() } label: {
                        if model.signingOut { Text("Signing out…") } else { Text("Sign Out…") }
                    }
                    .disabled(model.signingOut)
                } else {
                    Button("Sign In…") { model.onSignIn() }
                }
            }
            if let error = model.signOutError {
                Text(error).font(.footnote).foregroundStyle(.danger)
            }
            if model.signedIn {
                Section {
                    LabeledContent("") {
                        Button("Delete Account…", role: .destructive) { model.showDeleteAccount = true }
                            .disabled(model.signingOut || model.email == nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.accountVisible = true
            model.readStorage()
        }
        .onDisappear { model.accountVisible = false }
        .sheet(isPresented: $model.showDeleteAccount) {
            if let email = model.email {
                DeleteAccountSheet(model: model, email: email)
            }
        }
    }
}

/// Settings › Account › Delete Account… (`spec/auth.md` §Account
/// deletion), the CLI's `auth delete-account` as a sheet: what goes,
/// then the password, which the server re-verifies.
/// No emailed confirmation: the password is the re-auth boundary, as
/// on the web and the CLI.
struct DeleteAccountSheet: View {
    @ObservedObject var model: SettingsModel
    let email: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""

    private var canSubmit: Bool {
        !model.deletingAccount && !password.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete your account?").font(.headline)
            Text("This deletes the account \(email) and cannot be undone.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Your Personal workspace and every workspace you own are erased from the server for everyone, including anyone they are shared with.")
                Text("You leave every workspace shared with you.")
                Text("All your devices are signed out, and the local copy on this Mac is wiped.")
            }
            .font(.footnote).foregroundStyle(.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            Form {
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .onSubmit { if canSubmit { submit() } }
            }
            .formStyle(.columns)
            .disabled(model.deletingAccount)
            if let error = model.deleteAccountError {
                Text(error).font(.footnote).foregroundStyle(.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if model.deletingAccount { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.deletingAccount)
                Button("Delete Account", role: .destructive) { submit() }
                    .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onDisappear { model.deleteAccountError = nil }
    }

    private func submit() {
        model.deleteAccount(password: password) { ok in
            if ok { dismiss() }
        }
    }
}

/// The account's devices (spec/auth.md "Devices"), as the browser's
/// Settings › Devices shows them: name, kind, last seen; rename any,
/// revoke any but this Mac. Loaded when the pane appears.
struct DevicesPane: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            if let devices = model.devices {
                ForEach(devices) { device in
                    DeviceRowView(model: model, device: device, isThisMac: device.id == model.thisDeviceId)
                }
            } else if model.devicesError == nil {
                if model.devicesBusy {
                    Text("Loading…").foregroundStyle(.textSecondary)
                } else if !model.signedIn {
                    Text("Not signed in").foregroundStyle(.textSecondary)
                } else {
                    // Signed in but no engine to ask with yet (starting);
                    // `refresh` loads once it serves.
                    Text("Waiting for the engine…").foregroundStyle(.textSecondary)
                }
            }
            if let error = model.devicesError {
                Text(error).font(.footnote).foregroundStyle(.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.devicesVisible = true
            model.loadDevices()
        }
        .onDisappear { model.devicesVisible = false }
        .sheet(item: $model.renaming) { device in
            RenameDeviceSheet(model: model, device: device)
        }
    }
}

struct DeviceRowView: View {
    @ObservedObject var model: SettingsModel
    let device: DeviceRow
    let isThisMac: Bool

    var body: some View {
        HStack(spacing: 10) {
            glyph
                .frame(width: 20)
                .foregroundStyle(.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name).lineLimit(1).truncationMode(.middle)
                    if isThisMac {
                        Text("This Mac")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accent.opacity(0.15), in: Capsule())
                    }
                }
                Text("Last seen \(Self.relative(device.lastSeenAt))")
                    .font(.footnote)
                    .foregroundStyle(.textSecondary)
            }
            Spacer()
            Menu {
                Button("Rename…") { model.renaming = device }
                if !isThisMac {
                    Button("Revoke…", role: .destructive) { model.revokeDevice(device) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.devicesBusy)
        }
    }

    @ViewBuilder
    private var glyph: some View {
        switch Devices.glyph(forKind: device.kind) {
        case .web: NavIcon(image: NavArt.deviceWeb)
        case .laptop: NavIcon(image: NavArt.deviceLaptop)
        case .cellphone: NavIcon(image: NavArt.deviceCellphone)
        case .unknown: Image(systemName: "questionmark.circle")
        }
    }

    static func relative(_ millis: Int64) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        let date = Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
        // "now" for anything within the last minute (this Mac is always
        // fresh: the list call itself bumps it).
        if Date().timeIntervalSince(date) < 60 { return String(localized: "just now") }
        return f.localizedString(for: date, relativeTo: Date())
    }
}

struct RenameDeviceSheet: View {
    @ObservedObject var model: SettingsModel
    let device: DeviceRow
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(model: SettingsModel, device: DeviceRow) {
        self.model = model
        self.device = device
        _name = State(initialValue: device.name)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename device").font(.headline)
            TextField("Name", text: $name)
                .onSubmit { if canSave { save() } }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func save() {
        model.renameDevice(device, to: name)
        dismiss()
    }
}

/// The process-level view: the in-app engine, its build, and
/// where the profile lives. Nothing here needs touching day to day.
struct AdvancedPane: View {
    @ObservedObject var model: SettingsModel
    @State private var localFiles: [(name: String, bytes: Int64)]?

    /// The profile's size on disc. The row is always present (a dash
    /// until measured) so the pane keeps its height; the file-by-file
    /// split is the row's tooltip.
    private var localDataLine: String {
        guard let files = localFiles else { return "—" }
        return Self.format(bytes: files.reduce(0) { $0 + $1.bytes })
    }

    private var localDataBreakdown: String {
        (localFiles ?? []).filter { $0.bytes > 0 }
            .map { "\($0.name)  \(Self.format(bytes: $0.bytes))" }
            .joined(separator: "\n")
    }

    private func measureLocalData() async {
        let dir = URL(fileURLWithPath: model.profilePath, isDirectory: true)
        localFiles = await Task.detached { Self.fileSizes(dir) }.value
    }

    /// Bytes allocated to every regular file under `dir`, largest
    /// first: the whole profile, not the sqlite file alone, since the
    /// WAL sidecar can hold a real share of it between checkpoints.
    /// Same measure as the iOS Debug page.
    private nonisolated static func fileSizes(_ dir: URL) -> [(name: String, bytes: Int64)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: Array(keys)
        ) else { return [] }
        var sizes: [(name: String, bytes: Int64)] = []
        let root = dir.standardizedFileURL.path + "/"
        for case let url as URL in files {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            let name = path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
            sizes.append((name, Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)))
        }
        return sizes.sorted { $0.bytes > $1.bytes }
    }

    private static func format(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        Form {
            LabeledContent("Engine", value: model.engineLine)
            LabeledContent("Build", value: model.buildLine)
            LabeledContent("Profile") {
                HStack {
                    Text(model.profilePath)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .foregroundStyle(.textSecondary)
                    Button("Reveal") { model.revealProfile() }
                }
            }
            LabeledContent("Local data", value: localDataLine)
                .help(localDataBreakdown)
        }
        .formStyle(.grouped)
        // Re-measured each time the pane comes up, and when the
        // profile moves (sign in / out).
        .task(id: model.profilePath) { await measureLocalData() }
    }
}
