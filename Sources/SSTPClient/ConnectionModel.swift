import Foundation
import Observation
import ServiceManagement
import SSTPCore

/// Injectable network boundary for deterministic connection and cancellation tests.
@MainActor
struct ConnectionServices {
    var run: (HelperClient.Command) async -> CommandResult = { await HelperClient.run($0) }
    var status: () async -> HelperStatus? = { await HelperClient.status() }
    var readTraffic: (String) -> TrafficCounters? = InterfaceStats.read
    var installed: () -> Bool = { HelperClient.isInstalled }
    var bundledVersion: Int? = HelperPaths.bundledHelperVersion
    var notify: (ConnectionNotice) -> Void = { Notifier.post($0) }
}

/// App state: helper status, connect/disconnect, automatic reconnection and
/// the settings shown in the Settings window.
@MainActor
@Observable
final class ConnectionModel {
    enum Setup: Equatable {
        /// No helper or no server yet — the user has to open Settings.
        case needsSettings
        /// The installed helper is older than the one in this app.
        case needsUpdate
        case ready
    }

    private(set) var status = HelperStatus()
    private(set) var isBusy = false
    private(set) var setup: Setup = .needsSettings
    var lastError = ""
    var log = ""

    // The settings the helper has (the password is never stored by the app).
    // They change only when saving through the administrator prompt worked;
    // the Settings window edits a draft.
    private(set) var host: String { didSet { defaults.set(host, forKey: Keys.host) } }
    private(set) var login: String { didSet { defaults.set(login, forKey: Keys.login) } }
    private(set) var verifyCertificate: Bool { didSet { defaults.set(verifyCertificate, forKey: Keys.verify) } }
    private(set) var blockIPv6: Bool { didSet { defaults.set(blockIPv6, forKey: Keys.block6) } }
    /// App-only, apply at once.
    var autoReconnect: Bool {
        didSet {
            defaults.set(autoReconnect, forKey: Keys.reconnect)
            // a retry already scheduled must not happen after all
            if !autoReconnect { cancelReconnect() }
        }
    }
    var showNotifications: Bool { didSet { defaults.set(showNotifications, forKey: Keys.notify) } }
    private(set) var hasSavedServer: Bool { didSet { defaults.set(hasSavedServer, forKey: Keys.saved) } }
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// Bytes through the current tunnel, sampled only for the open panel.
    private(set) var traffic: TrafficCounters?
    /// The panel is open: poll often so it stays current.
    var isPanelVisible = false {
        didSet {
            guard isPanelVisible != oldValue else { return }
            if !isPanelVisible { traffic = nil }
            pokePolling(pollNow: isPanelVisible)
        }
    }

    /// The user asked to be connected; drives automatic reconnection.
    private var wantsConnection = false
    private var reconnectAttempt = 0
    private var consecutiveFailures = 0
    private var reconnectTask: Task<Void, Never>?
    /// Bumped by every helper command, so a status read before or during a
    /// command (a slow poll) cannot overwrite what the command did.
    private var commandGeneration = 0
    private var hasStatus = false
    private var pollTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    /// The tunnel dropped and is being brought back (for the "restored" notice).
    private var isRecovering = false
    private var isNetworkAvailable = true
    private let systemEvents = SystemEvents()
    private let policy = ReconnectPolicy()
    private let defaults: UserDefaults
    private let services: ConnectionServices
    private let monitoring: Bool
    private var operation: Task<Void, Never>?
    private var cancellation: Task<CommandResult, Never>?

    private enum Keys {
        static let host = "host", login = "login", verify = "verifyCertificate"
        static let block6 = "blockIPv6", reconnect = "autoReconnect", saved = "hasSavedServer"
        static let notify = "showNotifications"
    }

    init(defaults: UserDefaults = .standard, services: ConnectionServices = ConnectionServices(), monitoring: Bool = true) {
        self.defaults = defaults
        self.services = services
        self.monitoring = monitoring
        host = defaults.string(forKey: Keys.host) ?? ""
        login = defaults.string(forKey: Keys.login) ?? ""
        verifyCertificate = defaults.object(forKey: Keys.verify) as? Bool ?? true
        blockIPv6 = defaults.object(forKey: Keys.block6) as? Bool ?? true
        autoReconnect = defaults.object(forKey: Keys.reconnect) as? Bool ?? true
        hasSavedServer = defaults.bool(forKey: Keys.saved)
        showNotifications = defaults.object(forKey: Keys.notify) as? Bool ?? true
        guard monitoring else { return }
        startPolling()
        systemEvents.start(
            onNetworkChange: { [weak self] isAvailable in self?.networkChanged(isAvailable) },
            onWake: { [weak self] in Task { await self?.reconnectNow() } }
        )
    }

    var canConnect: Bool {
        setup == .ready && !isBusy && !status.cleanupPending &&
            (status.state == .dropped || status.state == .disconnected)
    }

    // Always offer down, even when an update or reconfiguration is required.
    var canDisconnect: Bool {
        !isBusy && (status.state == .connected || status.state == .connecting || status.state == .dropped)
    }

    var primaryDisconnects: Bool {
        status.state == .connected || status.state == .connecting || isReconnecting ||
            status.cleanupPending || (status.state == .dropped && setup != .ready)
    }

    var canToggle: Bool { canCancel || (primaryDisconnects ? canDisconnect : canConnect) }

    /// The helper command in flight, if any.
    private(set) var runningCommand: HelperClient.Command?
    var isCancelling: Bool { cancellation != nil }
    var canCancel: Bool { runningCommand == .up && !isCancelling }
    var isDisconnecting: Bool { runningCommand == .down || isCancelling }
    var isBlocked: Bool { status.state == .dropped && status.firewall == .active && blockIPv6 && !status.cleanupPending }
    var isReconnecting: Bool {
        status.state == .dropped && wantsConnection && autoReconnect && setup == .ready && !status.cleanupPending
    }

    // MARK: - Status

    /// Polls at the pace PollingPolicy picks for the current situation.
    /// - Parameter pollFirst: false when the status was just read.
    private func startPolling(pollFirst: Bool = true) {
        pollTask = Task { [weak self] in
            var shouldPoll = pollFirst
            while !Task.isCancelled {
                if shouldPoll { await self?.refresh() }
                shouldPoll = true
                guard let interval = self?.pollInterval else { return }
                // cancelled by pokePolling: the loop restarts with a fresh poll
                try? await Task.sleep(for: interval)
            }
        }
    }

    private var pollInterval: Duration {
        PollingPolicy.interval(
            state: status.state, isBusy: isBusy,
            isReconnecting: isReconnecting || reconnectTask != nil,
            isPanelVisible: isPanelVisible
        )
    }

    /// Something changed (the panel opened, the network, a command ended):
    /// poll now and pick the pace again, instead of finishing a long sleep.
    private func pokePolling(pollNow: Bool = true) {
        guard monitoring else { return }
        pollTask?.cancel()
        startPolling(pollFirst: pollNow)
    }

    /// One status read at a time: a second caller (the panel opened while the
    /// poll was reading) waits for the read in flight instead of starting
    /// another sudo.
    func refresh() async {
        if let refreshTask { return await refreshTask.value }
        let task = Task { await readStatus() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func readStatus() async {
        guard !isBusy else { return }
        let generation = commandGeneration
        let next = await services.status()
        // a command started while the status was being read: it is stale
        guard !isBusy, generation == commandGeneration else { return }
        guard let next else {
            // A timeout cannot certify that the previous pf state is still current.
            status.firewall = .unknown
            traffic = nil
            return
        }
        apply(next)
    }

    // MARK: - Network and wake

    private func networkChanged(_ isAvailable: Bool) {
        let cameBack = isAvailable && !isNetworkAvailable
        isNetworkAvailable = isAvailable
        if cameBack {
            Task { await reconnectNow() }
        } else {
            // a lost network or a new interface: a drop shows at once even
            // while polling is slow
            pokePolling()
        }
    }

    /// The network came back or the Mac woke up: a dropped tunnel is tried
    /// now, not after the back-off (traffic is blocked meanwhile).
    func reconnectNow() async {
        // after sleep the last status may still say "connected"
        await refresh()
        // Repeated wake / path events must not bypass the retry delay
        // after consecutive failures (e.g. a persistent route conflict).
        guard isNetworkAvailable, canConnect, consecutiveFailures < 2 || reconnectTask == nil,
              StatusPolicy.reconnectsNow(state: status.state, wantsConnection: wantsConnection, autoReconnect: autoReconnect)
        else { return }
        cancelReconnect()
        await connect()
    }

    private func apply(_ next: HelperStatus) {
        let previous = status
        setup = setupForStatus(next)
        if next.cleanupPending || setup != .ready {
            cancelReconnect()
            wantsConnection = false
        }
        let notice = NoticePolicy.notice(
            previous: status.state, next: next.state,
            wantsConnection: wantsConnection, recovering: isRecovering, willRetry: autoReconnect && setup == .ready
        )
        let reaction = StatusPolicy.reaction(
            previous: status.state, next: next.state, isFirstStatus: !hasStatus,
            wantsConnection: wantsConnection, autoReconnect: autoReconnect,
            helperVersion: next.helperVersion
        )
        hasStatus = true
        status = next
        if isPanelVisible, next.state == .connected, !next.interface.isEmpty {
            traffic = services.readTraffic(next.interface)
        } else {
            traffic = nil
        }

        if notice == .lost || notice == .lostRetrying { isRecovering = true }
        if next.state == .connected || !wantsConnection { isRecovering = false }
        if showNotifications {
            if next.protectionUnverified && next.firewall == .failed && previous.firewall != .failed {
                services.notify(.protectionFailed)
            } else if let notice, !(notice == .restored && next.protectionUnverified) {
                services.notify(notice)
            }
        }
        guard setup == .ready, !next.cleanupPending else { return }

        switch reaction {
        case .connected(let adopt):
            consecutiveFailures = 0
            reconnectAttempt = 0
            // a tunnel found at launch: keep it up
            if adopt { wantsConnection = true }
        case .reconnect:
            // a dropped session keeps its kill-switch until `up` succeeds
            scheduleReconnect()
        case .cleanUp:
            Task { await self.cleanUpDroppedSession() }
        case .cleanUpAndReconnect:
            Task {
                await self.cleanUpDroppedSession()
                self.scheduleReconnect()
            }
        case .none:
            break
        }
    }

    private func setupForStatus(_ status: HelperStatus) -> Setup {
        guard services.installed(), hasSavedServer, status.state != .unavailable else { return .needsSettings }
        // A missing bundle resource must not enable a legacy helper.
        guard let required = services.bundledVersion, let installed = status.helperVersion,
              installed >= required else { return .needsUpdate }
        return .ready
    }

    // MARK: - Connect / disconnect

    func toggleConnection() async {
        if primaryDisconnects {
            await unblock()
        } else if canConnect {
            wantsConnection = true
            consecutiveFailures = 0
            reconnectAttempt = 0
            cancelReconnect()
            await connect()
        }
    }

    func unblock() async {
        guard canDisconnect else { return }
        wantsConnection = false
        cancelReconnect()
        await perform(.down)
    }

    /// Down interrupts up in the helper. The original operation owns both
    /// completions and the final status read, in either completion order.
    func cancelConnect() async {
        guard canCancel, let operation else { return }
        wantsConnection = false
        cancelReconnect()
        cancellation = Task { await services.run(.down) }
        await operation.value
    }

    private func connect() async {
        guard canConnect else { return }
        await perform(.up)
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func perform(_ command: HelperClient.Command) async {
        guard !isBusy else { return }
        beginCommand()
        lastError = ""
        let task = Task { await execute(command) }
        operation = task
        await task.value
    }

    private func execute(_ command: HelperClient.Command) async {
        runningCommand = command
        if command == .up {
            status.state = .connecting
            status.firewall = .unknown
        }
        var result = await services.run(command)
        let cancelled = cancellation != nil
        if let cancellation {
            runningCommand = .down
            result = await cancellation.value
        } else if command == .up {
            // The process has exited, so Cancel can no longer interrupt it.
            runningCommand = nil
        }

        var next = await services.status()
        // A very early Cancel can reach sudo before up has taken its lock.
        if cancelled, result.succeeded, let state = next?.state,
           state == .connected || state == .connecting || state == .dropped {
            result = await services.run(.down)
            next = await services.status()
        }

        let rejected = !cancelled && command == .up && !result.succeeded &&
            HelperClient.isAuthenticationFailure(result.output)
        if rejected {
            wantsConnection = false
            isRecovering = false
            cancelReconnect()
            if showNotifications { services.notify(.loginRejected) }
        }
        if !result.succeeded { lastError = HelperClient.explain(result.output) }
        if let next {
            apply(next)
        } else {
            // Prefer a complete command reply over an indefinitely stale
            // "connecting". After a failed down keep the retry action.
            var fallback = HelperStatus.parse(result.output)
            if fallback.state == .unavailable {
                fallback = HelperStatus(state: .dropped, cleanupPending: cancelled || command == .down,
                                        helperVersion: status.helperVersion)
            }
            fallback.firewall = .unknown
            apply(fallback)
        }
        if !result.succeeded && !cancelled && command == .up && !rejected && status.state != .connected {
            consecutiveFailures += 1
            scheduleReconnect()
        }
        runningCommand = nil
        cancellation = nil
        operation = nil
        isBusy = false
        pokePolling(pollNow: next == nil)
    }

    private func beginCommand() {
        isBusy = true
        commandGeneration += 1
    }

    private func cleanUpDroppedSession() async {
        guard !isBusy else { return }
        await perform(.down)
    }

    private func scheduleReconnect() {
        guard setup == .ready, !status.cleanupPending, autoReconnect, wantsConnection,
              reconnectTask == nil else { return }
        let delay = policy.delay(forAttempt: reconnectAttempt)
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            guard self.wantsConnection, self.autoReconnect,
                  self.status.state != .connected, self.status.state != .connecting else { return }
            // another command is running, or there is no network yet (its
            // return reconnects at once): try again later instead of giving up
            guard !self.isBusy, self.isNetworkAvailable else { return self.scheduleReconnect() }
            await self.connect()
        }
    }

    func loadLog() async {
        log = await services.run(.log).output
    }

    // MARK: - Settings

    /// The settings as saved, for the Settings window to start its draft from.
    var savedSettings: ServerSettings {
        ServerSettings(host: host, login: login, password: "", verifyCertificate: verifyCertificate, blockIPv6: blockIPv6)
    }

    /// Saves the server through the administrator prompt (also installs or
    /// updates the helper). Returns an error message, or nil on success.
    func saveSettings(_ draft: ServerSettings) async -> String? {
        let settings = draft.normalized
        let canKeepPassword = hasSavedServer && services.installed()
        if let problem = settings.problems(hasSavedPassword: canKeepPassword).first {
            return Self.describe(problem)
        }
        guard !isBusy else { return String(localized: "Wait until the current operation finishes.") }
        // A late install error may occur after down. Refresh the actual
        // session before resuming any previous reconnect intent.
        let wanted = wantsConnection
        wantsConnection = false
        cancelReconnect()
        beginCommand()
        defer { isBusy = false }
        do {
            try await PrivilegedInstaller.install(settings, hasSavedPassword: canKeepPassword)
        } catch {
            wantsConnection = wanted
            if let next = await services.status() { apply(next) }
            return error.localizedDescription
        }
        host = settings.host
        login = settings.login
        verifyCertificate = settings.verifyCertificate
        blockIPv6 = settings.blockIPv6
        hasSavedServer = true
        if let next = await services.status() { apply(next) }
        return nil
    }

    func uninstallHelper() async -> String? {
        guard !isBusy else { return String(localized: "Wait until the current operation finishes.") }
        let wanted = wantsConnection
        wantsConnection = false
        cancelReconnect()
        beginCommand()
        defer { isBusy = false }
        do {
            try await PrivilegedInstaller.uninstall()
        } catch {
            wantsConnection = wanted
            if let next = await services.status() { apply(next) }
            return error.localizedDescription
        }
        hasSavedServer = false
        if let next = await services.status() { apply(next) }
        return nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = String(localized: "Launch at login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    static func describe(_ problem: ServerSettings.Problem) -> String {
        switch problem {
        case .hostEmpty: String(localized: "Enter the server address.")
        case .hostInvalidCharacters: String(localized: "Enter a valid hostname or IPv4 address, optionally followed by :port.")
        case .portInvalid: String(localized: "The port must be a number from 1 to 65535.")
        case .loginEmpty: String(localized: "Enter the login.")
        case .passwordEmpty: String(localized: "Enter the password.")
        case .passwordTooLong: String(localized: "The password is too long: at most 128 bytes (64 Cyrillic letters).")
        case .passwordHasUnsupportedCharacter: String(localized: "The password cannot contain a double quote (\") or a backslash (\\).")
        case .containsNewline: String(localized: "Fields cannot contain line breaks.")
        case .credentialControlCharacter: String(localized: "Login and password cannot contain control characters.")
        }
    }
}
