import Foundation
import Testing
@testable import PranaBar
@testable import PranaKit

/// `PranaStore` against a `FakeUnit`: what it sends, in what order, and what it
/// reports. These show the store does the right thing with a unit that behaves as
/// the API notes say. They can't show a real unit still behaves that way.
@MainActor
struct PranaStoreTests {
    /// A store connected to `unit`, with its first reading in.
    private func store(for unit: FakeUnit) async throws -> PranaStore {
        let store = PranaStore(host: unit.host, newClient: FakeUnit.client)
        store.settleDelay = .milliseconds(20)
        try await wait { store.state != nil }
        return store
    }

    private func wait(_ what: String = "condition", _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "timed out waiting for \(what)")
    }

    // Auto+ blocks power-off, so the mode goes first; it comes back with the unit.
    @Test func powerOffUnderAutoPlusEndsTheModeFirst() async throws {
        let unit = FakeUnit()
        unit.set("auto_plus", true)
        unit.set("bound", false)
        let store = try await store(for: unit)

        store.setPower(false)
        await store.settled()
        #expect(unit.commands == ["/setSwitch auto=false", "/setSpeedIsOn bounded=false"])
        #expect(store.state?.isOn == false)
        #expect(store.commandError == nil)

        store.setPower(true)
        await store.settled()
        #expect(unit.commands.suffix(2) == ["/setSpeedIsOn bounded=true", "/setSwitch auto_plus=true"])
        #expect(store.state?.isOn == true)
        #expect(store.state?.autoPlus == true)
        #expect(store.commandError == nil)
    }

    // The unit answers "ok" to bound=true under Auto and stays unlinked.
    @Test func ignoredCommandIsReported() async throws {
        let unit = FakeUnit()
        unit.set("auto", true)
        unit.set("bound", false)
        let store = try await store(for: unit)

        store.set(.bound, true)
        await store.settled()
        #expect(unit.commands == ["/setSwitch bound=true"])
        #expect(store.commandError == "The unit didn't link the fans")
        #expect(store.state?.bound == false)
    }

    // A second click on a switch that toggles must not flip it back.
    @Test func repeatedToggleIsSentOnce() async throws {
        let unit = FakeUnit()
        let store = try await store(for: unit)

        store.set(.winter, true)
        store.set(.winter, true)
        await store.settled()
        #expect(unit.commands == ["/setSwitch winter=true"])
        #expect(unit.flag("winter"))
        #expect(store.commandError == nil)
    }

    // On then off, clicked faster than the unit is re-read: each command reads the
    // unit fresh, so the second sees the first and toggles it back.
    @Test func queuedCommandsRunInOrder() async throws {
        let unit = FakeUnit()
        let store = try await store(for: unit)

        store.set(.winter, true)
        store.set(.winter, false)
        await store.settled()
        #expect(unit.commands.count == 2)
        #expect(!unit.flag("winter"))
        #expect(store.state?.winter == false)
        #expect(store.commandError == nil)
    }

    // Only the last of a run of commands re-reads the unit: a reading taken with
    // another command waiting is thrown away, so it would only hold that one up.
    @Test func onlyTheLastQueuedCommandRereads() async throws {
        let unit = FakeUnit()
        unit.set("auto", true)
        unit.set("bound", false)
        let store = try await store(for: unit)
        let before = unit.reads

        store.setBrightness(level: 5)
        store.setBrightness(level: 6)
        store.set(.bound, true) // reads the unit before sending, and is ignored
        await store.settled()
        #expect(unit.commands == ["/setBrightness 16", "/setBrightness 32", "/setSwitch bound=true"])
        #expect(unit.reads - before == 2) // the switch's fresh read, then one re-read
        #expect(store.state?.brightness == 6)
        #expect(store.commandError == "The unit didn't link the fans")
    }

    // boost=false is ignored, so Boost ends with a speed change: back to the level
    // and the Auto mode from before.
    @Test func leavingBoostRestoresSpeedAndMode() async throws {
        let unit = FakeUnit()
        unit.setSpeed(3)
        unit.set("auto", true)
        let store = try await store(for: unit)

        store.set(.boost, true)
        await store.settled()
        #expect(unit.flag("boost") && unit.speed("bounded") == 6)

        store.set(.boost, false)
        await store.settled()
        #expect(unit.commands.suffix(2) == ["/setSpeed bounded=30", "/setSwitch auto=true"])
        #expect(store.state?.boost == false)
        #expect(store.state?.auto == true)
        #expect(store.commandError == nil)
    }

    // Three failures in a row mean unreachable. At a new address the count starts
    // again, so one dropped read there is only "reconnecting".
    @Test func newAddressStartsWithNoFailures() async throws {
        let old = FakeUnit()
        let store = try await store(for: old)
        old.setOffline(true)
        for _ in 0..<3 { await store.refresh() }
        #expect(store.connection == .unreachable)

        let new = FakeUnit()
        new.drop(next: 2) // one read: the client retries once
        store.host = new.host
        try await wait("the first read at the new address") { store.connection != .connecting }
        #expect(store.connection == .stale)
    }
}

/// `PranaClient` over HTTP, against a `FakeUnit`.
struct PranaClientHTTPTests {
    @Test func droppedReadIsRetriedOnce() async throws {
        let unit = FakeUnit()
        unit.drop(next: 1)
        let state = try await FakeUnit.client(host: unit.host).state()
        #expect(state.bound)
        #expect(unit.reads == 2)
    }

    @Test func readFailsAfterTwoDrops() async throws {
        let unit = FakeUnit()
        unit.drop(next: 2)
        await #expect(throws: PranaError.self) {
            _ = try await FakeUnit.client(host: unit.host).state()
        }
        #expect(unit.reads == 2)
    }

    // The unit answers 400 to a malformed command.
    @Test func http400IsAnError() async throws {
        let unit = FakeUnit()
        do {
            try await FakeUnit.client(host: unit.host).setSpeed(level: 9, fan: .bounded)
            Issue.record("expected HTTP 400")
        } catch PranaError.http(let code) {
            #expect(code == 400)
        }
    }

    @Test func commandsUseTheUnitsEncodings() async throws {
        let unit = FakeUnit()
        let client = try FakeUnit.client(host: unit.host)
        try await client.setSpeed(level: 4, fan: .supply)
        try await client.setBrightness(level: 4)
        try await client.setSwitch(.autoPlus, true)
        #expect(unit.commands == ["/setSpeed supply=40", "/setBrightness 8", "/setSwitch auto_plus=true"])
    }
}

@MainActor
struct UnitsTests {
    /// Runs `body` with defaults of its own, removed again afterwards.
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "PranaBarTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            // Emptying the suite still leaves its file behind, so remove that too.
            defaults.removePersistentDomain(forName: name)
            CFPreferencesAppSynchronize(name as CFString)
            let file = URL.libraryDirectory.appending(path: "Preferences/\(name).plist")
            try? FileManager.default.removeItem(at: file)
        }
        // Not a first launch, so nothing searches the network.
        defaults.set(true, forKey: "initialDiscoveryDone")
        try body(defaults)
    }

    // Saved units that can't be read are set aside, not overwritten with nothing.
    @Test func unreadableUnitsAreKept() throws {
        try withDefaults { defaults in
            let garbage = Data(#"[{"id":"not a uuid"}]"#.utf8)
            defaults.set(garbage, forKey: "units")

            let units = Units(defaults: defaults)
            #expect(units.saved.isEmpty)
            #expect(defaults.data(forKey: "unitsUnreadable") == garbage)
        }
    }

    @Test func noUnitsIsNotUnreadable() throws {
        try withDefaults { defaults in
            _ = Units(defaults: defaults)
            #expect(defaults.data(forKey: "unitsUnreadable") == nil)
        }
    }
}
