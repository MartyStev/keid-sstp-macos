import Foundation
import SSTPCore
import Testing
@testable import SSTPClient

/// No system helper, process, timer or notification center is used here.
@MainActor
private final class Fixture {
    var status: HelperStatus? = HelperStatus(state: .disconnected, firewall: .inactive, helperVersion: 13)
    var commands: [HelperClient.Command] = []
    var notices: [ConnectionNotice] = []
    var reads = 0
    var bundledVersion: Int? = 13
    var trafficReads: [String] = []
    var counters: TrafficCounters? = TrafficCounters(received: 123, sent: 456)
    var handle: ((HelperClient.Command) async -> CommandResult)?
    let success = CommandResult(succeeded: true, output: "state=disconnected\nversion=13")

    func model(retry: Bool = true, blockIPv6: Bool = true) -> ConnectionModel {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "hasSavedServer")
        defaults.set(retry, forKey: "autoReconnect")
        defaults.set(blockIPv6, forKey: "blockIPv6")
        let services = ConnectionServices(
            run: { command in
                self.commands.append(command)
                if let handle = self.handle { return await handle(command) }
                self.status = HelperStatus.parse(self.success.output)
                return self.success
            },
            status: { self.reads += 1; return self.status },
            readTraffic: { self.trafficReads.append($0); return self.counters },
            installed: { true }, bundledVersion: bundledVersion,
            notify: { self.notices.append($0) }
        )
        return ConnectionModel(defaults: defaults, services: services, monitoring: false)
    }
}

@Suite("ConnectionModel")
@MainActor
struct ConnectionModelTests {
    @Test("helper 13 is required for connecting even with a saved server")
    func helperUpgrade() async {
        let f = Fixture()
        let model = f.model()
        for version in [nil, 11, 12] {
            f.status?.helperVersion = version
            await model.refresh()
            await model.toggleConnection()
            #expect(model.setup == .needsUpdate && !model.canConnect)
            #expect(f.commands.isEmpty)
        }
        for version in [13, 14] {
            f.status?.helperVersion = version
            await model.refresh()
            #expect(model.setup == .ready && model.canConnect)
        }
        f.bundledVersion = nil
        let missing = f.model()
        await missing.refresh()
        #expect(missing.setup == .needsUpdate && !missing.canConnect)
    }

    @Test("panel visibility controls only traffic sampling, including across reconnects")
    func trafficVisibility() async {
        let f = Fixture()
        let model = f.model(retry: false)
        f.status = HelperStatus(state: .connected, firewall: .active, interface: "ppp0", helperVersion: 13)
        await model.refresh()
        #expect(model.status.state == .connected && f.trafficReads.isEmpty && model.traffic == nil)
        model.isPanelVisible = true
        await model.refresh()
        #expect(model.traffic == f.counters && f.trafficReads == ["ppp0"])
        model.isPanelVisible = false
        #expect(model.traffic == nil)
        f.status?.state = .dropped
        await model.refresh()
        #expect(model.status.state == .dropped && f.notices == [.lost])
        f.status?.state = .connected
        f.status?.interface = "ppp1"
        await model.refresh()
        #expect(f.trafficReads == ["ppp0"])
        model.isPanelVisible = true
        await model.refresh()
        #expect(f.trafficReads == ["ppp0", "ppp1"] && model.traffic == f.counters)
        await model.toggleConnection()
        #expect(model.traffic == nil && f.commands == [.down])
    }

    @Test("failed, missing and stale interface readings never leave old totals on screen")
    func trafficUnavailable() async {
        let f = Fixture()
        let model = f.model(retry: false)
        model.isPanelVisible = true
        f.status = HelperStatus(state: .connected, firewall: .active, helperVersion: 13)
        await model.refresh()
        #expect(f.trafficReads.isEmpty && model.traffic == nil)
        f.status?.interface = "ppp9"
        await model.refresh()
        #expect(model.traffic != nil)
        f.counters = nil
        await model.refresh()
        #expect(model.traffic == nil)
        f.counters = TrafficCounters(received: 2, sent: 3)
        await model.refresh()
        #expect(model.traffic == f.counters)
        f.status = nil
        await model.refresh()
        #expect(model.traffic == nil && f.trafficReads.count == 3)
        f.status = HelperStatus(state: .dropped, interface: "ppp9", helperVersion: 13)
        await model.refresh()
        #expect(model.traffic == nil && f.trafficReads.count == 3)
    }

    @Test("old helper cannot connect or retry, but still disconnects")
    func updateRequired() async {
        let f = Fixture()
        let model = f.model()
        f.status = HelperStatus(state: .connected, helperVersion: 12)
        await model.refresh()
        #expect(model.setup == .needsUpdate)
        #expect(model.canToggle && model.primaryDisconnects)
        #expect(!model.canConnect)
        f.status?.state = .dropped
        await model.reconnectNow()
        #expect(f.commands.isEmpty)
        #expect(!model.isReconnecting && !model.isBlocked)
        #expect(model.canToggle && model.primaryDisconnects)
        await model.toggleConnection()
        #expect(f.commands == [.down])
    }

    @Test("verified protection cannot survive an unreadable or failed status")
    func protection() async {
        let f = Fixture()
        let model = f.model()
        f.status = HelperStatus(state: .connected, firewall: .active, helperVersion: 13)
        await model.refresh()
        #expect(!model.requiresAttention)
        f.status = nil
        await model.refresh()
        #expect(model.requiresAttention && model.canDisconnect)
        f.status = HelperStatus(state: .connected, firewall: .failed, helperVersion: 13)
        await model.refresh()
        await model.refresh()
        #expect(f.notices == [.protectionFailed])
        #expect(model.requiresAttention && !model.isBlocked)
        f.status?.firewall = .active
        await model.refresh()
        #expect(!model.requiresAttention)
    }

    @Test("a failed cleanup blocks up until down succeeds")
    func cleanupRetry() async {
        let f = Fixture()
        let model = f.model()
        f.status = HelperStatus(state: .connected, firewall: .active, helperVersion: 13)
        await model.refresh()
        f.handle = { [unowned f] _ in
            f.status = HelperStatus(state: .dropped, cleanupPending: true, helperVersion: 13)
            return CommandResult(succeeded: false, output: "error=cleanup")
        }
        await model.toggleConnection()
        #expect(!model.lastError.isEmpty && model.requiresAttention)
        #expect(!model.canConnect && !model.isReconnecting && !model.isBlocked)
        await model.reconnectNow()
        f.handle = nil
        await model.toggleConnection()
        #expect(f.commands == [.down, .down])
        #expect(model.status.state == .disconnected && model.canConnect)
    }

    @Test("drop with auto-reconnect and IPv6 blocking off")
    func manualReconnect() async {
        let f = Fixture()
        let model = f.model(retry: false, blockIPv6: false)
        f.status = HelperStatus(state: .connected, firewall: .active, helperVersion: 13)
        await model.refresh()
        #expect(model.trafficDescription.contains("IPv6"))
        f.status?.state = .dropped
        await model.reconnectNow()
        #expect(f.notices == [.lost])
        #expect(!model.isReconnecting && !model.isBlocked && model.canDisconnect)
        #expect(f.commands.isEmpty)
    }

    @Test("authentication rejection cancels retries even on network return")
    func loginRejected() async {
        let f = Fixture()
        let model = f.model()
        await model.refresh()
        f.handle = { [unowned f] _ in
            f.status = HelperStatus(state: .dropped, firewall: .active, helperVersion: 13)
            return CommandResult(succeeded: false, output: "error_code=auth")
        }
        await model.toggleConnection()
        await model.reconnectNow()
        #expect(f.notices == [.loginRejected])
        #expect(f.commands == [.up])
        #expect(!model.isReconnecting && model.isBlocked)
    }

    @Test("a burst of wake events respects back-off after repeated failures")
    func wakeAfterFailure() async {
        let f = Fixture()
        let model = f.model()
        await model.refresh()
        f.handle = { [unowned f] _ in
            f.status = HelperStatus(state: .dropped, firewall: .active, helperVersion: 13)
            return CommandResult(succeeded: false, output: "error=route conflict")
        }
        await model.toggleConnection()
        await model.reconnectNow()
        await model.reconnectNow()
        #expect(f.commands == [.up, .up])
        #expect(model.isReconnecting && model.canDisconnect)
        f.handle = nil
        await model.toggleConnection()
        #expect(f.commands == [.up, .up, .down])
    }

    @Test("failed cancel with an unreadable status keeps Disconnect available")
    func failedCancel() async {
        let f = Fixture()
        let model = f.model()
        await model.refresh()
        var pending: CheckedContinuation<CommandResult, Never>?
        f.handle = { [unowned f] command in
            if command == .up {
                return await withCheckedContinuation { pending = $0 }
            }
            pending?.resume(returning: CommandResult(succeeded: false, output: "error=cancelled"))
            f.status = nil
            return CommandResult(succeeded: false, output: "error=cleanup")
        }
        let connect = Task { await model.toggleConnection() }
        while pending == nil { await Task.yield() }
        await model.cancelConnect()
        await connect.value
        #expect(model.lastError == "cleanup")
        #expect(model.status.cleanupPending && model.canToggle && !model.canConnect)
        #expect(!model.isReconnecting && !model.isBusy)
    }

    @Test("Cancel waits for both commands in either completion order")
    func cancellation() async {
        for downFirst in [false, true] {
            let f = Fixture()
            let model = f.model()
            await model.refresh()
            var up: CheckedContinuation<CommandResult, Never>?
            var down: CheckedContinuation<CommandResult, Never>?
            f.handle = { command in
                await withCheckedContinuation { continuation in
                    if command == .up { up = continuation } else { down = continuation }
                }
            }
            let connect = Task { await model.toggleConnection() }
            while up == nil { await Task.yield() }
            let cancel = Task { await model.cancelConnect() }
            while down == nil { await Task.yield() }
            await model.cancelConnect()
            let cancelled = CommandResult(succeeded: false, output: "error=cancelled")
            if downFirst { down?.resume(returning: f.success) } else { up?.resume(returning: cancelled) }
            for _ in 0..<10 { await Task.yield() }
            #expect(model.isBusy && model.isCancelling && !model.canToggle)
            #expect(f.reads == 1)
            await model.toggleConnection()
            if downFirst { up?.resume(returning: cancelled) } else { down?.resume(returning: f.success) }
            await cancel.value
            await connect.value
            #expect(f.commands == [.up, .down] && f.reads == 2)
            #expect(!model.isBusy && !model.isCancelling && model.canConnect)
            #expect(model.status.state == .disconnected && model.lastError.isEmpty)
        }
    }
}
