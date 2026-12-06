import Foundation
import MinMaxCalData
import MinMaxCalDomain
import MinMaxCalFeatures
import Synchronization
import Testing

struct CalendarSyncRefreshTests {
    @Test(arguments: [SyncSettings.Mode.off, .sync])
    func `inactive mirroring expires ended links locally`(mode: SyncSettings.Mode) async throws {
        let settings: SettingsStore = try Fixtures.settingsStore()
        settings.sync = SyncSettings(mode: mode, policies: [])
        let file = Fixtures.scratchDirectory().appending(path: "sync.json")
        let ledger = SyncLedgerStore(file: file)
        let expired = SyncLink(
            policy: Fixtures.syncPolicy.id,
            source: Fixtures.syncOriginal.identity,
            destination: "work",
            end: Fixtures.now,
            isManaged: true,
        )
        var active = expired
        active.id = UUID()
        active.end = Fixtures.syncOriginal.content.end
        try ledger.save([expired, active])
        let source = FakeCalendarSyncSource(events: [], calendars: [])
        let model = CalendarSyncModel(source: source, settings: settings, ledger: ledger, clock: Fixtures.clock)
        await model.refresh()
        #expect(model.links == [active])
        #expect(try SyncLedgerStore(file: file).load() == [active])
        #expect(source.fetches == 0)
        #expect(source.writes == 0)
    }

    @Test
    func `sync forgets an ended link and keeps the destination event as history`() async throws {
        let settings: SettingsStore = try Fixtures.settingsStore()
        settings.sync = SyncSettings(mode: .sync, policies: [Fixtures.syncPolicy])
        var copy = Fixtures.syncOriginal
        copy.identity = SyncIdentity(calendar: "work", item: "past-copy", event: "past-copy")
        copy.content.start = Fixtures.now.addingTimeInterval(-600)
        copy.content.end = Fixtures.now
        let link = SyncLink(
            policy: Fixtures.syncPolicy.id,
            source: Fixtures.syncOriginal.identity,
            destination: "work",
            end: copy.content.end,
            copy: copy.identity,
            isManaged: true,
        )
        copy.content.notes = SyncMarker.footer(link.id)
        let file = Fixtures.scratchDirectory().appending(path: "sync.json")
        let ledger = SyncLedgerStore(file: file)
        try ledger.save([link])
        let source = FakeCalendarSyncSource(events: [copy], calendars: Fixtures.syncCalendars)
        let model = CalendarSyncModel(source: source, settings: settings, ledger: ledger, clock: Fixtures.clock)
        await model.refresh()
        #expect(model.links.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) == false)
        #expect(source.fetches == 1)
        #expect(source.writes == 0)
    }

    @Test
    func `checking again keeps the completed report visible while fetching`() async throws {
        let settings: SettingsStore = try Fixtures.settingsStore()
        settings.sync = SyncSettings(mode: .compare, policies: [Fixtures.syncPolicy])
        let fetches = Mutex(0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        let source = FakeCalendarSyncSource(events: [Fixtures.syncOriginal], calendars: Fixtures.syncCalendars) {
            let count = fetches.withLock { value in
                value += 1
                return value
            }
            if count > 1 {
                signal.yield()
                for await _ in release {
                    break
                }
            }
        }
        let model = CalendarSyncModel(
            source: source,
            settings: settings,
            ledger: SyncLedgerStore(file: Fixtures.scratchDirectory().appending(path: "sync.json")),
            clock: Fixtures.clock,
        )
        await model.refresh()
        let checked = model.lastChecked
        let writes = model.report.writes.map(\.link.id)
        let refresh = Task {
            await model.refresh()
        }
        var iterator = started.makeAsyncIterator()
        await iterator.next()
        #expect(model.isRunning)
        #expect(model.lastChecked == checked)
        #expect(model.report.writes.map(\.link.id) == writes)
        gate.finish()
        await refresh.value
        signal.finish()
        #expect(model.isRunning == false)
    }
}
