import AppKit
import Network
import Observation
import SwiftUI
import UserNotifications
import VraiCore
import VraiGit

enum SyncKind: String, Sendable {
    case fetch
    case pull
    case push
}

struct SyncRun {
    var cancel: @MainActor () -> Void
    var progress: GitProgress?
    var toast: UUID?
}

struct SyncAlert: Identifiable {
    let id = UUID()
    var icon: String
    var title: String
    var message: String?
    var toggle: String?
    var toggleDefault = false
    var actions: [AlertAction]
    var notifyButtons = true
}

struct SignInAnswer: Sendable {
    var username: String
    var token: String
}

@MainActor
final class PromptReply {
    private var continuation: CheckedContinuation<SignInAnswer?, Never>?

    init(_ continuation: CheckedContinuation<SignInAnswer?, Never>) {
        self.continuation = continuation
    }

    func finish(_ answer: SignInAnswer?) {
        continuation?.resume(returning: answer)
        continuation = nil
    }
}

@MainActor
@Observable
final class SyncModel {
    let window: WindowModel
    var running: [SyncKind: SyncRun] = [:]
    /// The window is gone, but an operation it started is still finishing.
    @ObservationIgnored var closed = false
    var surfaced = false
    var alert: SyncAlert? {
        didSet {
            guard alert?.id != oldValue?.id else { return }
            if let alert {
                NotificationHub.shared.alertShown(title: alert.title, message: alert.message, actions: alert.actions, buttons: alert.notifyButtons, slot: "sync", window: window) { [weak self] in self?.closeAlert(then: nil) }
            } else {
                NotificationHub.shared.alertClosed(slot: "sync", window: window)
            }
        }
    }
    var toggleOn = false
    var isKey = true
    var unfocusedSince: Date?
    var windowHeight: CGFloat = 0
    var windowWidth: CGFloat = 0
    var userNetwork = 0
    @ObservationIgnored var fetcher: BackgroundFetcher?
    @ObservationIgnored var retryWhenOnline: (@MainActor () -> Void)?
    @ObservationIgnored var monitor: NWPathMonitor?
    @ObservationIgnored var lastPathSatisfied: Bool?
    @ObservationIgnored var alertClosed = Date.distantPast

    init(window: WindowModel) {
        self.window = window
    }

    var store: RepositoryStore { window.store }
    var snapshot: RepositorySnapshot? { store.snapshot }
    var toasts: ToastCenter { window.toasts }
    var preferences: Preferences { window.preferences }
    var headName: String { window.headName }
    var currentBranch: Branch? { snapshot?.currentBranch }
    var defaultRemote: String? {
        let names = snapshot?.remotes.map(\.name) ?? []
        return names.contains("origin") ? "origin" : names.first
    }

    func isBusy(_ kind: SyncKind) -> Bool {
        running[kind] != nil || store.busy.contains(kind.rawValue)
    }

    func matches(context: String?) -> Bool {
        guard let context else { return false }
        return Self.normalized(context) == Self.normalized(window.reference.path)
    }

    static func normalized(_ path: String) -> String {
        var value = URL(filePath: path).standardizedFileURL.path(percentEncoded: false)
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    func present(_ alert: SyncAlert) {
        let delay = window.sheets.current != nil
        window.sheets.dismiss()
        if delay {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                self?.show(alert)
            }
        } else {
            show(alert)
        }
    }

    @discardableResult
    func island(_ alert: SyncAlert, tone: Tone = .danger) -> Bool {
        let island = IslandCenter.shared
        guard island.isActive, island.attentionOpens, !NotificationHub.shared.delivers(.needsYou, window: window) else { return false }
        let actions = alert.actions.filter { $0.role != .cancel }.enumerated().map { index, action in
            IslandAction(title: action.title, prominent: index == 0, activates: action.title.hasSuffix("\u{2026}")) { action.action?() }
        }
        island.show(IslandActivity(phase: tone == .danger ? .failure : .warning, title: alert.title, detail: alert.message, icon: alert.icon, source: window.repositoryName, actions: actions, linger: 14, attention: true))
        return true
    }

    private func show(_ alert: SyncAlert) {
        toggleOn = alert.toggleDefault
        self.alert = alert
    }

    func closeAlert(then action: (@MainActor () -> Void)?) {
        alert = nil
        alertClosed = Date()
        action?()
    }

    func showSheet<Content: View>(@ViewBuilder _ content: @escaping () -> Content) {
        let request = SheetRequest(content)
        let wait = Date().timeIntervalSince(alertClosed) < 0.5 || window.alerts.current != nil
        if wait {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.window.sheets.present(request)
            }
        } else {
            window.sheets.present(request)
        }
    }

    func toast(_ summary: ActionSummary, icon: String, action: String? = nil, category: VraiNotification.Category? = nil, target: VraiNotification.Target? = nil, notifyButton: Bool = true, onAction: (@MainActor () -> Void)? = nil) {
        toasts.show(Toast(message: summary.message, detail: summary.detail, icon: icon, action: action, category: category, target: target, notifyButton: notifyButton, onAction: onAction))
    }

    func run<Value: Sendable>(_ kind: SyncKind, _ handle: OperationHandle<Value>, busy: String, retry: (@MainActor () -> Void)?, done: @escaping @MainActor (Value) -> Void) {
        running[kind] = SyncRun(cancel: { handle.cancel() })
        userNetwork += 1
        if preferences.notify { NotificationHub.shared.permission.askOnce() }
        Task { [weak self] in
            for await progress in handle.progress {
                self?.running[kind]?.progress = progress
                self?.window.router.progress(self?.running[kind]?.toast, progress)
            }
        }
        let notice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(IslandCenter.shared.allows(.sync) ? 0 : 0.8))
            guard !Task.isCancelled, let self, self.running[kind] != nil else { return }
            let icon = switch kind {
            case .fetch: "arrow.triangle.2.circlepath"
            case .pull: "arrow.down.to.line"
            case .push: "arrow.up.to.line"
            }
            self.running[kind]?.toast = self.toasts.show(Toast(message: busy, icon: icon, action: String(localized: "Cancel", bundle: .module), timeout: 3600, busy: true) { [weak self] in
                self?.running[kind]?.cancel()
            })
        }
        Task { [weak self] in
            let outcome: Result<Value, any Error>
            do {
                outcome = .success(try await handle.value)
            } catch {
                outcome = .failure(error)
            }
            notice.cancel()
            guard let self else { return }
            let toastID = self.running[kind]?.toast
            if case .failure(let error) = outcome { self.window.router.failed(toastID, error) }
            if let id = toastID { self.toasts.dismiss(id) }
            self.running[kind] = nil
            self.userNetwork -= 1
            switch outcome {
            case .success(let value):
                self.surfaced = false
                done(value)
            case .failure(let error):
                self.failed(error, kind: kind, retry: retry)
            }
            if self.closed { SyncHub.shared.remove(self.window) }
        }
    }

    func perform(network: Bool = false, _ body: @escaping @MainActor () async throws -> Void, retry: (@MainActor () -> Void)? = nil, kind: SyncKind? = nil) {
        if network { userNetwork += 1 }
        Task { [weak self] in
            do {
                try await body()
                if network { self?.surfaced = false }
            } catch {
                self?.failed(error, kind: kind, retry: retry)
            }
            if network { self?.userNetwork -= 1 }
        }
    }
}

@MainActor
final class SyncHub: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SyncHub()
    private var models: [ObjectIdentifier: SyncModel] = [:]
    private var secrets: [String: (answer: SignInAnswer, expires: Date)] = [:]
    private(set) weak var app: AppModel?
    private var installed = false

    var allModels: [SyncModel] { models.values.filter { !$0.closed } }

    func holds(_ window: WindowModel) -> Bool { models[ObjectIdentifier(window)] != nil }

    func model(for window: WindowModel) -> SyncModel {
        let key = ObjectIdentifier(window)
        if let existing = models[key] { return existing }
        let created = SyncModel(window: window)
        models[key] = created
        return created
    }

    func remove(_ window: WindowModel) {
        let key = ObjectIdentifier(window)
        guard let model = models[key] else { return }
        model.stop()
        if model.running.isEmpty {
            models.removeValue(forKey: key)
        } else {
            model.closed = true
            model.isKey = false
            model.unfocusedSince = model.unfocusedSince ?? Date()
        }
        DockBadge.refresh()
    }

    func install(app: AppModel) {
        guard !installed else { return }
        installed = true
        self.app = app
        Authenticator.configure(launch: app.launch)
        if app.launch.isSandboxed, app.launch.island == Preferences.Island.everything.rawValue { IslandCenter.shared.notchOverride = true }
        app.askpass?.setHandler { request in
            await SyncHub.answer(request)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SyncHub.shared.app?.askpass?.close() }
        }
        NotificationHub.shared.configure(launch: app.launch)
        NotificationHub.shared.start()
        Task { await NotificationHub.shared.permission.refresh() }
    }

    var sandbox: URL? { app?.launch.sandbox }

    var credentialHelper: String? {
        sandbox.map { CredentialStore.storeHelper(file: $0.appending(path: "git-credentials")) }
    }

    var notifier: any Notifier {
        if let sandbox { return LogNotifier(log: sandbox.appending(path: "notifications.log")) }
        return SystemNotifier()
    }

    static func answer(_ request: AskpassRequest) async -> String? {
        await shared.respond(request)
    }

    func respond(_ request: AskpassRequest) async -> String? {
        guard let model = allModels.first(where: { $0.matches(context: request.context) }), model.userNetwork > 0 else { return nil }
        let host = request.host ?? ""
        switch request.kind {
        case .password:
            if let pending = secrets[host], pending.expires > Date(), request.username == nil || request.username == pending.answer.username {
                secrets[host] = nil
                return pending.answer.token
            }
            return await model.askCredentials(request)?.token
        case .username:
            guard let answer = await model.askCredentials(request) else { return nil }
            secrets[host] = (answer, Date().addingTimeInterval(60))
            return answer.username
        case .passphrase, .other:
            return await model.askCredentials(request)?.token
        case .confirm:
            return await model.askConfirm(request) ? "yes" : nil
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        let id = request.identifier
        let action = response.actionIdentifier
        let repository = request.content.userInfo["repository"] as? String
        let target = request.content.userInfo["target"] as? String
        await MainActor.run {
            NotificationHub.shared.respond(id: id, action: action, repository: repository, target: target)
        }
    }
}

extension WindowModel {
    var sync: SyncModel { SyncHub.shared.model(for: self) }
}

extension SyncModel {
    func start(app: AppModel) {
        closed = false
        restartFetcher()
    }

    func stop() {
        fetcher?.stop()
        fetcher = nil
        monitor?.cancel()
        monitor = nil
    }

    func restartFetcher() {
        fetcher?.stop()
        fetcher = nil
        guard preferences.backgroundFetch else { return }
        let fetcher = BackgroundFetcher(
            store: store,
            notifier: FetchAnnouncer(),
            interval: BackgroundFetcher.interval(minutes: preferences.fetchInterval),
            notifyAboutNewCommits: preferences.notifications,
            isWindowKey: { [weak self] in self?.isKey ?? false }
        )
        fetcher.start()
        self.fetcher = fetcher
    }

    func askCredentials(_ request: AskpassRequest) async -> SignInAnswer? {
        NotificationHub.shared.promptShown(request, window: window)
        let answer = await withCheckedContinuation { continuation in
            let reply = PromptReply(continuation)
            showSheet { SignInSheet(prompt: request, reply: reply) }
        }
        NotificationHub.shared.promptAnswered(window: window)
        return answer
    }

    func askConfirm(_ request: AskpassRequest) async -> Bool {
        await withCheckedContinuation { continuation in
            let reply = PromptReply(continuation)
            present(SyncAlert(
                icon: "key",
                title: String(localized: "git is asking to continue", bundle: .module),
                message: request.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                actions: [
                    AlertAction(title: String(localized: "Continue", bundle: .module)) { reply.finish(SignInAnswer(username: "", token: "yes")) },
                    AlertAction(title: String(localized: "Cancel", bundle: .module), role: .cancel) { reply.finish(nil) }
                ],
                notifyButtons: false
            ))
        } != nil
    }

    func watchConnection() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.pathChanged(satisfied) }
        }
        monitor.start(queue: .main)
        self.monitor = monitor
    }

    func pathChanged(_ satisfied: Bool) {
        defer { lastPathSatisfied = satisfied }
        guard satisfied, lastPathSatisfied == false, let retry = retryWhenOnline else { return }
        retryWhenOnline = nil
        retry()
    }
}

struct SyncWiring: ViewModifier {
    let window: WindowModel
    @Environment(AppModel.self) private var app
    @Environment(\.appearsActive) private var active
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        let sync = window.sync
        content
            .background { SyncAlertHosts(sync: sync) }
            .onAppear {
                SyncHub.shared.install(app: app)
                NotificationHub.shared.openWindow = openWindow
                sync.start(app: app)
                NotificationHub.shared.appeared(window)
            }
            .onDisappear { SyncHub.shared.remove(window) }
            .onChange(of: active, initial: true) { _, value in
                sync.isKey = value
                sync.unfocusedSince = value ? nil : (sync.unfocusedSince ?? Date())
                if value { NotificationHub.shared.focused(window) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sync.windowHeight = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sync.windowWidth = $0 }
            .onChange(of: window.preferences.backgroundFetch) { _, _ in sync.restartFetcher() }
            .onChange(of: window.preferences.fetchInterval) { _, _ in sync.restartFetcher() }
            .onChange(of: window.preferences.notifications) { _, value in sync.fetcher?.notifyAboutNewCommits = value }
            .onChange(of: window.store.snapshot?.network) { _, value in
                if value == .ok { sync.surfaced = false }
            }
    }
}

struct SyncAlertHosts: View {
    @Bindable var sync: SyncModel

    var body: some View {
        ZStack {
            Color.clear
                .alert(sync.alert?.title ?? "", isPresented: binding(toggle: false), presenting: sync.alert) { request in
                    actions(request)
                } message: { request in
                    if let message = request.message { Text(message) }
                }
                .dialogIcon(sync.alert.map { Image(systemName: $0.icon) })
            Color.clear
                .alert(sync.alert?.title ?? "", isPresented: binding(toggle: true), presenting: sync.alert) { request in
                    actions(request)
                } message: { request in
                    if let message = request.message { Text(message) }
                }
                .dialogIcon(sync.alert.map { Image(systemName: $0.icon) })
                .dialogSuppressionToggle(Text(sync.alert?.toggle ?? ""), isSuppressed: $sync.toggleOn)
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    func binding(toggle: Bool) -> Binding<Bool> {
        Binding(
            get: { sync.alert != nil && (sync.alert?.toggle != nil) == toggle },
            set: { if !$0, (sync.alert?.toggle != nil) == toggle { sync.alert = nil } }
        )
    }

    @ViewBuilder func actions(_ request: SyncAlert) -> some View {
        ForEach(request.actions) { action in
            Button(role: action.role.buttonRole) {
                sync.closeAlert(then: action.action)
            } label: {
                Text(action.title)
            }
            .disabled(!action.enabled)
        }
    }
}
