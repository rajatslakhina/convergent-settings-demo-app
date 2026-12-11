import ConvergentSettings
import Foundation
import Observation

/// The two ways the demo can sync the same three devices through the same simulated
/// iCloud key-value store.
enum SyncMode: String, CaseIterable, Identifiable {
    /// ConvergentSettings: one key per install, join on read.
    case sharded
    /// The simplest approach: the whole settings document under one key, replaced on read.
    case naive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sharded: return "ConvergentSettings"
        case .naive: return "One shared key"
        }
    }
}

enum DemoField {
    static let appearance = make("appearance")
    static let tags = make("notify.tags")
    static let launches = make("launches")

    /// Every call site passes a string literal made of ASCII letters and dots, which
    /// `FieldKey` always accepts, so the failure branch is unreachable.
    private static func make(_ raw: String) -> FieldKey {
        guard let key = FieldKey(raw) else { preconditionFailure("\(raw) is not a valid FieldKey") }
        return key
    }
}

struct DeviceCard: Identifiable, Equatable {
    let name: String
    var online: Bool
    var appearance: String
    var tags: [String]
    var launches: Int64

    var id: String { name }
}

struct Verdict: Equatable {
    let success: Bool
    let headline: String
    let detail: String
    let footnote: String
}

struct CloudKey: Identifiable, Equatable {
    let key: String
    let bytes: Int
    var id: String { key }
}

/// A device in "one shared key" mode: it writes its whole document on every edit and replaces
/// its local copy with whatever the store holds when it syncs.
private struct NaiveDevice {
    let node: NodeID
    var clock: HybridLogicalClock
    var state = SettingsState.empty

    init(node: NodeID) {
        self.node = node
        clock = HybridLogicalClock(node: node)
    }
}

@MainActor
@Observable
final class DemoModel {
    static let deviceNames = ["iPhone", "iPad", "Mac"]
    static let documentKey = "settings.document"

    private(set) var mode: SyncMode
    private(set) var cards: [DeviceCard] = []
    private(set) var cloudKeys: [CloudKey] = []
    private(set) var log: [String] = []
    private(set) var verdict: Verdict?
    private(set) var isBusy = false

    private var cloud = SimulatedKeyValueCloud()
    private var engines: [String: SettingsSyncEngine] = [:]
    private var naive: [String: NaiveDevice] = [:]
    private var online: [String: Bool] = [:]
    /// Bumped by `rebuild()`, so work that started before a rebuild drops its results.
    private var epoch = 0
    /// Every `overridden` event since the last rebuild, by device.
    private var overrides: [(device: String, field: FieldKey)] = []

    init(mode: SyncMode) {
        self.mode = mode
        rebuild()
    }

    // MARK: Setup

    private func rebuild() {
        epoch += 1
        cloud = SimulatedKeyValueCloud()
        engines = [:]
        naive = [:]
        online = [:]
        log = []
        overrides = []
        verdict = nil
        for name in Self.deviceNames {
            let node = NodeID(name) ?? NodeID.makeRandom()
            online[name] = true
            switch mode {
            case .sharded:
                engines[name] = SettingsSyncEngine(node: node, store: cloud.store(for: name),
                                                   now: { DemoClock.shared.now })
            case .naive:
                naive[name] = NaiveDevice(node: node)
            }
        }
        cards = Self.deviceNames.map { DeviceCard(name: $0, online: true, appearance: "system", tags: [], launches: 0) }
        cloudKeys = []
    }

    func select(_ newMode: SyncMode) {
        guard newMode != mode, !isBusy else { return }
        mode = newMode
        rebuild()
    }

    func reset() {
        guard !isBusy else { return }
        rebuild()
    }

    // MARK: Edits (each is written to the store at once; queued while offline)

    func toggleDark(on device: String) async {
        let current = cards.first { $0.name == device }?.appearance ?? "system"
        await setAppearance(current == "dark" ? "light" : "dark", on: device)
    }

    func setAppearance(_ next: String, on device: String) async {
        await edit(device, field: DemoField.appearance, description: "appearance = \(next)") { engine in
            try await engine.set(.text(next), for: DemoField.appearance)
        } naiveEdit: { device in
            let stamp = device.clock.tick(now: DemoClock.shared.now)
            return .register(LWWRegister(value: .text(next), stamp: stamp))
        }
    }

    func toggleTag(_ tag: String, on device: String) async {
        let present = cards.first { $0.name == device }?.tags.contains(tag) ?? false
        await edit(device, field: DemoField.tags, description: present ? "remove \(tag)" : "add \(tag)") { engine in
            if present {
                try await engine.remove(tag, from: DemoField.tags)
            } else {
                try await engine.insert(tag, into: DemoField.tags)
            }
        } naiveEdit: { device in
            let stamp = device.clock.tick(now: DemoClock.shared.now)
            let empty = LWWElementSet()
            return .set(present ? empty.removing(tag, at: stamp) : empty.inserting(tag, at: stamp))
        }
    }

    func recordLaunch(on device: String) async {
        await edit(device, field: DemoField.launches, description: "launches + 1") { engine in
            try await engine.increment(DemoField.launches)
        } naiveEdit: { device in
            let current: PNCounter
            if case let .counter(existing)? = device.state[DemoField.launches] { current = existing } else { current = PNCounter() }
            return .counter(current.adding(1, by: device.node))
        }
    }

    private func edit(
        _ name: String,
        field: FieldKey,
        description: String,
        sharded: (SettingsSyncEngine) async throws -> Void,
        naiveEdit: (inout NaiveDevice) -> FieldState
    ) async {
        DemoClock.shared.advance()
        let startEpoch = epoch
        switch mode {
        case .sharded:
            guard let engine = engines[name] else { return }
            do {
                try await engine.load()  // no-op once loaded; edits are refused before it
                try await sharded(engine)
                _ = try await engine.push()
            } catch {
                guard epoch == startEpoch else { return }
                appendLog("\(name): \(description) failed: \(error)")
                await refresh()
                return
            }
            guard epoch == startEpoch else { return }  // a reset or scenario started meanwhile
        case .naive:
            guard var device = naive[name] else { return }
            let change = naiveEdit(&device)
            device.state = device.state.joined(with: SettingsState(fields: [field: change]))
            naive[name] = device
            await writeDocument(from: name)
            guard epoch == startEpoch else { return }
        }
        appendLog("\(name)\(online[name] == false ? " (offline)" : ""): \(description)")
        await refresh()
    }

    /// Keeps the on-screen log bounded.
    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    private func writeDocument(from name: String) async {
        guard let device = naive[name] else { return }
        let envelope = ShardEnvelope(node: device.node, writtenAtMillis: DemoClock.shared.now, state: device.state)
        guard let data = try? ShardCodec.encode(envelope) else { return }
        await cloud.store(for: name).setData(data, forKey: Self.documentKey)
    }

    // MARK: Connectivity and sync

    func setOnline(_ value: Bool, device name: String) async {
        online[name] = value
        await cloud.setOnline(value, device: name)
        appendLog("\(name) is \(value ? "online" : "offline")")
        await refresh()
    }

    /// "Sync all" button: ignored while a scenario or another sync is running.
    func syncAllFromButton() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await syncAll()
    }

    /// Two rounds of sync over every online device.
    private func syncAll() async {
        for _ in 0..<2 {
            for name in Self.deviceNames where online[name] == true {
                await cloud.sync(device: name)
                switch mode {
                case .sharded:
                    guard let engine = engines[name] else { continue }
                    let report = await engine.sync()
                    for event in report.pull.events {
                        appendLog("\(name): \(Self.describe(event))")
                        if case let .overridden(field, _, _, _) = event { overrides.append((name, field)) }
                    }
                    if case let .failure(error) = report.push { appendLog("\(name): push failed: \(error)") }
                case .naive:
                    await readDocument(into: name)
                }
            }
        }
        appendLog("Synced every online device")
        await refresh()
    }

    private func readDocument(into name: String) async {
        guard var device = naive[name],
              let data = await cloud.store(for: name).data(forKey: Self.documentKey),
              let document = try? JSONDecoder().decode(ShardEnvelope.self, from: data) else { return }
        if document.node != device.node, document.state != device.state {
            appendLog("\(name): replaced its settings with the copy \(document.node) wrote")
        }
        device.state = document.state
        naive[name] = device
    }

    // MARK: The scripted scenario

    /// All three devices go offline, each changes a different setting, then they reconnect and sync.
    func runOfflineScenario() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        rebuild()
        appendLog("Scenario: three devices, offline, three different edits")
        for name in Self.deviceNames { await setOnline(false, device: name) }
        await toggleDark(on: "iPhone")
        await toggleTag("mentions", on: "iPad")
        await recordLaunch(on: "Mac")
        for name in Self.deviceNames { await setOnline(true, device: name) }
        await syncAll()

        let states = await currentStates()
        let survived = states.map { state in
            var count = 0
            if state.value(of: DemoField.appearance) == .text("dark") { count += 1 }
            if state.members(of: DemoField.tags)?.contains("mentions") == true { count += 1 }
            if state.count(of: DemoField.launches) == 1 { count += 1 }
            return count
        }.min() ?? 0
        let converged = states.dropFirst().allSatisfy { $0 == states.first }
        let success = converged && survived == 3
        verdict = Verdict(
            success: success,
            headline: "\(survived) of 3 offline edits survived",
            detail: converged ? "All three devices show identical settings." : "The devices disagree.",
            footnote: success
                ? "Each install wrote only its own key; every device joined all three."
                : "Every device wrote the same key; the last upload replaced the other two.")
    }

    /// Two offline devices change the *same* setting to different values, then reconnect.
    func runConflictScenario() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        rebuild()
        appendLog("Scenario: two devices, offline, same setting")
        for name in ["iPhone", "iPad"] { await setOnline(false, device: name) }
        await setAppearance("dark", on: "iPhone")
        await setAppearance("light", on: "iPad")  // made later, so it is the newer edit
        for name in ["iPhone", "iPad"] { await setOnline(true, device: name) }
        await syncAll()

        let states = await currentStates()
        let converged = states.dropFirst().allSatisfy { $0 == states.first }
        let winner = states.first?.value(of: DemoField.appearance)
        let reported = overrides.contains { $0.device == "iPhone" && $0.field == DemoField.appearance }
        let success = converged && winner == .text("light") && reported
        verdict = Verdict(
            success: success,
            headline: converged ? "Every device shows \(winner?.description ?? "nothing")" : "The devices disagree",
            detail: mode == .sharded
                ? "The iPad's later edit (light) beat the iPhone's (dark)."
                : "The iPad's upload arrived last and replaced the iPhone's.",
            footnote: reported
                ? "The iPhone's engine reported that its value was overridden, so the loss is visible in telemetry."
                : "No sync event says which edit lost. The log line below is the demo's own instrumentation.")
    }

    // MARK: Display

    private func currentStates() async -> [SettingsState] {
        var states: [SettingsState] = []
        for name in Self.deviceNames {
            switch mode {
            case .sharded:
                if let engine = engines[name] { states.append(await engine.snapshot) }
            case .naive:
                if let device = naive[name] { states.append(device.state) }
            }
        }
        return states
    }

    private func refresh() async {
        let states = await currentStates()
        cards = zip(Self.deviceNames, states).map { name, state in
            let appearance: String
            if case let .text(value)? = state.value(of: DemoField.appearance) { appearance = value } else { appearance = "system" }
            return DeviceCard(name: name, online: online[name] ?? true, appearance: appearance,
                              tags: state.members(of: DemoField.tags) ?? [],
                              launches: state.count(of: DemoField.launches) ?? 0)
        }
        let server = await cloud.serverSnapshot()
        cloudKeys = server.map { CloudKey(key: $0.key, bytes: $0.value.count) }.sorted { $0.key < $1.key }
    }

    static func describe(_ event: SyncEvent) -> String {
        switch event {
        case let .overridden(field, previous, current, by):
            return "\(field) \(previous) → \(current) (newer edit from \(by))"
        case let .kindConflict(field, winner):
            return "\(field) kind conflict, \(winner) kept"
        case let .clockSkew(node, ahead):
            return "\(node)'s clock is \(ahead) ms ahead"
        case let .unreadableShard(key, reason):
            return "left \(key) untouched (\(reason))"
        case let .retiredShard(node, dominatedBy):
            return "retired \(node)'s key (contained in \(dominatedBy)'s)"
        }
    }
}

/// A shared, monotonically advancing demo clock, readable from any isolation domain.
final class DemoClock: @unchecked Sendable {
    static let shared = DemoClock()
    private let lock = NSLock()
    private var millis: Int64 = 1_000_000

    var now: Int64 {
        lock.lock(); defer { lock.unlock() }
        return millis
    }

    func advance() {
        lock.lock(); defer { lock.unlock() }
        if millis < Int64.max - 1_000 { millis += 1_000 }
    }
}
