import Foundation
import MinMaxCalData
import MinMaxCalDomain
@testable import MinMaxCalFeatures
import Testing

struct TakeoverModelTests {
    // MARK: Lifecycle

    init() throws {
        settings = try Fixtures.settingsStore()
        model = TakeoverModel(
            source: source,
            opener: opener,
            ledger: ledger,
            settings: settings,
            presenter: presenter,
            clock: Fixtures.clock,
        )
    }

    // MARK: Internal

    @Test
    func `schedules and shows a future takeover`() async throws {
        let event = Fixtures.event("event", startingIn: 1.0 / 60)
        model.schedule(agenda: agenda([event]), now: Fixtures.now)
        #expect(model.planned?.entries.first?.item == event)
        #expect(model.planned?.moment == event.start)
        #expect(model.current == nil)

        let deadline = ContinuousClock.now + .seconds(5)
        while model.current == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.current?.entries.first?.item == event)
        #expect(presenter.shown == 1)
    }

    @Test(arguments: [
        Fixtures.event("event", startingIn: -20),
        Fixtures.reminder("reminder", dueIn: -20),
        Fixtures.event("event", startingIn: -5),
        Fixtures.reminder("reminder", dueIn: -5),
    ])
    func `successive wake refreshes show an overdue takeover only once`(item: AgendaItem) async throws {
        model.schedule(agenda: agenda([item]), now: Fixtures.now.addingTimeInterval(-60 * 60))

        model.schedule(agenda: agenda([item]), now: Fixtures.now)
        model.schedule(agenda: agenda([item]), now: Fixtures.now)

        let deadline = ContinuousClock.now + .seconds(5)
        while model.current == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.current?.entries.first?.item == item)
        #expect(presenter.shown == 1)
        #expect(ledger.load() == .empty)
    }

    @Test(arguments: [false, true])
    func `the first agenda after sleep checks due snoozes before pruning`(available: Bool) {
        let beforeSleep = Fixtures.now.addingTimeInterval(-2 * TakeoverLedger.retention)
        var item = Fixtures.reminder("snoozed")
        item.start = beforeSleep
        let due = Takeover(entries: [.init(item: item, trigger: .due)], moment: item.start)
        let until = Fixtures.now.addingTimeInterval(-TakeoverLedger.retention)
        ledger.save(TakeoverLedger.empty.snoozing(due, until: until, at: beforeSleep), at: beforeSleep)
        model.schedule(agenda: agenda([]), now: beforeSleep)

        model.schedule(agenda: agenda(available ? [item] : []), now: Fixtures.now)
        #expect(model.current?.primary?.trigger == (available ? .snooze : nil))
        #expect(ledger.load() == .empty)

        model.schedule(agenda: agenda([item]), now: Fixtures.now)
        #expect(presenter.shown == (available ? 1 : 0))
    }

    @Test
    func `a rebuild hides a reminder completed in another app`() {
        let reminder = Fixtures.reminder("reminder", dueIn: 0)
        model.present(Takeover(entries: [Takeover.Entry(item: reminder, trigger: .due)], moment: reminder.start))

        model.schedule(agenda: agenda([]), now: Fixtures.now)

        #expect(model.current == nil)
        #expect(presenter.focusReturns == [true])
        #expect(ledger.load() == .empty)
        #expect(source.completed.isEmpty)
    }

    @Test
    func `a completed reminder kept for undo no longer takes over`() {
        var reminder = Fixtures.reminder("reminder", dueIn: 0)
        model.present(Takeover(entries: [Takeover.Entry(item: reminder, trigger: .due)], moment: reminder.start))
        reminder.isCompleted = true

        model.schedule(agenda: agenda([reminder]), now: Fixtures.now)

        #expect(model.current == nil)
        #expect(presenter.focusReturns == [true])
        #expect(model.planned == nil)
    }

    @Test
    func `a rebuild hides an ended event`() {
        let event = Fixtures.event("event", startingIn: -30)
        model.present(Takeover(entries: [Takeover.Entry(item: event, trigger: .start)], moment: event.start))

        model.schedule(agenda: agenda([]), now: Fixtures.now)

        #expect(model.current == nil)
        #expect(presenter.focusReturns == [true])
        #expect(ledger.load() == .empty)
    }

    @Test
    func `a rebuild keeps a live item and a preview visible`() {
        let reminder = Fixtures.reminder("reminder", dueIn: 0)
        let takeover = Takeover(entries: [Takeover.Entry(item: reminder, trigger: .due)], moment: reminder.start)
        model.present(takeover)

        model.schedule(agenda: agenda([reminder]), now: Fixtures.now)

        #expect(model.current == takeover)
        #expect(presenter.hidden == 0)
        model.dismiss()
        model.preview(reminder)

        model.schedule(agenda: agenda([]), now: Fixtures.now)

        #expect(model.current?.isPreview == true)
        #expect(presenter.hidden == 1)
    }

    @Test
    func `dismiss records the ledger hides and notifies`() throws {
        let event = Fixtures.event("event", startingIn: 0)
        model.schedule(agenda: agenda([event]), now: Fixtures.now)
        let takeover = try #require(model.planned)
        var notified = 0
        model.onAction = { notified += 1 }

        #expect(presenter.announcements == ["Event is starting"])
        #expect(model.current == takeover)

        model.dismiss()

        #expect(model.current == nil)
        #expect(presenter.focusReturns == [true])
        #expect(notified == 1)
        #expect(ledger.load().isDismissed(event, trigger: .start, moment: event.start))
        model.schedule(agenda: agenda([event]), now: Fixtures.now)
        #expect(model.planned == nil)
    }

    @Test
    func `join hides without returning focus then opens the link`() throws {
        let link = try JoinLink(service: .zoom, url: #require(URL(string: "zoommtg://zoom.us/join?confno=1")))
        let event = Fixtures.event("event", startingIn: 0, link: link)
        model.present(Takeover(entries: [Takeover.Entry(item: event, trigger: .start)], moment: event.start))

        model.join(link)

        #expect(presenter.focusReturns == [false], "the call's app takes the front, not the app that was there")
        #expect(opener.opened == [link])
        #expect(opener.openedIn == [JoinApp.zoom.bundleIdentifier])
    }

    @Test
    func `complete writes to reminders then dismisses`() async {
        let reminder = Fixtures.reminder("reminder", dueIn: 0)
        model.present(Takeover(entries: [Takeover.Entry(item: reminder, trigger: .due)], moment: reminder.start))

        await model.complete()

        #expect(source.completed == reminder.members)
        #expect(model.current == nil)
        #expect(presenter.hidden == 1)
    }

    @Test
    func `a failed completion keeps the panel with the error`() async {
        let reminder = Fixtures.reminder("reminder", dueIn: 0)
        source.completionError = FakeError()
        model.present(Takeover(entries: [Takeover.Entry(item: reminder, trigger: .due)], moment: reminder.start))

        await model.complete()

        #expect(model.current != nil)
        #expect(model.errorMessage == "Could not save.")
    }

    @Test
    func `snooze brings the reminder back later`() throws {
        let reminder = Fixtures.reminder("reminder", dueIn: 0)
        model.present(Takeover(entries: [Takeover.Entry(item: reminder, trigger: .due)], moment: reminder.start))
        #expect(presenter.announcements == ["Reminder is due"])

        model.snooze(minutes: 15)

        #expect(model.current == nil)
        model.schedule(agenda: agenda([reminder]), now: Fixtures.now)
        #expect(model.planned?.entries.first?.trigger == .snooze)
        #expect(model.planned?.moment == Fixtures.now.addingTimeInterval(15 * 60))

        try model.present(#require(model.planned))
        #expect(presenter.announcements.last == "Reminder is due again")
    }

    @Test
    func `previews never touch the ledger or reminders`() async {
        model.preview(AgendaItem.Sample.reminder.item(now: Fixtures.now))
        #expect(model.current?.isPreview == true)
        #expect(presenter.shown == 1)

        await model.complete()

        #expect(source.completed.isEmpty)
        #expect(ledger.load() == .empty)
        #expect(model.current == nil)
    }

    @Test
    func `shows with the sound from settings`() {
        let reminder = Fixtures.reminder("reminder", dueIn: 0)
        model.preview(reminder)
        settings.takeover.sound = nil

        model.preview(reminder)

        #expect(presenter.sounds == [.default, nil])
    }

    @Test
    func `announces an untitled item as such`() {
        model.preview(Fixtures.reminder("reminder", title: "", dueIn: 0))
        #expect(presenter.announcements == ["Untitled is due"])
    }

    @Test
    func `previews a real item as its own takeover`() {
        let reminder = Fixtures.reminder("reminder", dueIn: 30)

        model.preview(reminder)

        #expect(model.current?.isPreview == true)
        #expect(model.current?.entries.first?.trigger == .due)
        #expect(model.current?.moment == reminder.start)
    }

    @Test
    func `a live takeover is never replaced by a preview`() {
        let event = Fixtures.event("event", startingIn: 0)
        let live = Takeover(entries: [Takeover.Entry(item: event, trigger: .start)], moment: event.start)
        model.present(live)

        model.preview(AgendaItem.Sample.zoomEvent.item(now: Fixtures.now))

        #expect(model.current == live)
    }

    // MARK: Private

    private let source: FakeCalendarSource = .init()
    private let opener: FakeLinkOpener = .init()
    private let presenter: FakePresenter = .init()
    private let ledger: TakeoverLedgerStore = Fixtures.ledgerStore()
    private let settings: SettingsStore
    private let model: TakeoverModel

    private func agenda(_ items: [AgendaItem]) -> Agenda {
        Agenda(items: items, horizon: DateInterval(start: Fixtures.now, duration: 60 * 60))
    }
}
