import Foundation
import MinMaxCalData
import MinMaxCalDomain
@testable import MinMaxCalFeatures
import Testing

@Test
func `an expiring takeover cannot hide the next event at its start`() throws {
    let presenter = FakePresenter()
    let model = try TakeoverModel(
        source: FakeCalendarSource(),
        opener: FakeLinkOpener(),
        ledger: Fixtures.ledgerStore(),
        settings: Fixtures.settingsStore(),
        presenter: presenter,
        clock: Fixtures.clock,
    )
    var previous = Fixtures.event("previous", startingIn: -1)
    previous.end = Fixtures.now.addingTimeInterval(60)
    let next = Fixtures.event("next", startingIn: 1)
    let horizon = DateInterval(start: Fixtures.now, duration: 86_400)
    let previousTakeover = Takeover(entries: [.init(item: previous, trigger: .start)], moment: previous.start)
    model.present(previousTakeover)
    model.schedule(agenda: Agenda(items: [previous, next], horizon: horizon), now: Fixtures.now)
    #expect(model.planned == previousTakeover)

    let due = Agenda(items: [next], horizon: horizon)
    model.tick(agenda: due, now: next.start)
    #expect(model.current?.primary?.item.id == next.id)
    #expect(presenter.shown == 2)
    model.tick(agenda: due, now: next.start.addingTimeInterval(60))
    #expect(presenter.shown == 2)
}

@Test
func `scheduling clears expired takeover records on disk and keeps a future snooze`() throws {
    let file = Fixtures.scratchDirectory().appending(path: "takeovers.json")
    let ledger = TakeoverLedgerStore(file: file)
    let old = Fixtures.now.addingTimeInterval(-2 * TakeoverLedger.retention)
    let item = Fixtures.reminder("later")
    let due = Takeover(entries: [.init(item: item, trigger: .due)], moment: old)
    let until = Fixtures.now.addingTimeInterval(600)
    ledger.save(TakeoverLedger.empty.snoozing(due, until: until, at: old), at: old)
    let model = try TakeoverModel(
        source: FakeCalendarSource(),
        opener: FakeLinkOpener(),
        ledger: ledger,
        settings: Fixtures.settingsStore(),
        presenter: FakePresenter(),
        clock: Fixtures.clock,
    )
    model.schedule(agenda: .empty, now: Fixtures.now)
    let reopened = TakeoverLedgerStore(file: file).load()
    #expect(reopened.dismissals.isEmpty)
    #expect(reopened.snoozeTime(for: item) == until)
}
