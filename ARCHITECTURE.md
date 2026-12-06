# MinMaxCal Architecture

How MinMaxCal works under the hood. [README.md](README.md) owns what it
does and why; this document owns the system design. Glance, Agenda,
Takeover and Always there name the app's feature groups.

## Overview

MinMaxCal is a native SwiftUI macOS menu bar app (macOS 26 or later on
Apple silicon, Swift 6.4, AGPL-3.0) that shows the next calendar event or
reminder in the menu bar, lists the coming agenda on click and takes
over every display when something is due. It is developed readme-first:
behaviour is documented before the code that implements it.

The iOS 26 companion in `iOSApp/` composes the shared agenda and
settings views in an agenda screen and Settings sheet, built by the
`MinMaxCal-iOS` scheme. It only writes reminder completion or Undo and
has no mirroring ledger or background mode. Settings binds directly to
the observable `SettingsStore`; its existing change stream refreshes
the agenda after saved edits. Preferences remain local to each app.
The EventKit store is created lazily on the calendar source actor so
initialising it cannot block the main thread before the first screen.
The root view owns the agenda task and asks for a refresh when its
scene becomes active or the system reports a significant time change.
Each run creates a fresh refresh stream so a cancelled view task can
restart without losing updates. Rebuilds recheck permissions and lists,
including changes made while the app was away.
Event rows reuse the shared Join button. The iPhone screen passes
`JoinLink.url` directly to SwiftUI's `openURL`, leaving the app or browser
choice to iOS without consulting Mac app preferences or using deep links.

The watchOS 26 app in `watchOSApp/`, built by `MinMaxCal-watchOS`,
composes the same `AgendaModel` and `AgendaRow` into a read-only list.
Rows stack full titles above times and omit actions. All locally
available calendars and reminder lists are included, with default
matching rules. EventKit reads run on the watch; there is no app-level
phone synchronisation or persisted agenda. The refresh task runs only
while the scene is active, uses the battery fallback interval and
rechecks access on each activation. EventKit writes and the unused
desktop and phone detail views are excluded from watchOS. The watch
target is embedded in the iPhone app and can run independently.

The architectural thesis, referenced throughout: **EventKit owns calendar
content**. EventKit is the source of truth for every event,
reminder, attendee and calendar; the app reads it on demand, converts it
to its own value types and keeps nothing of it. What the app persists is
its own: which calendars are selected, the matching rules and a small
ledger of takeovers already dismissed or snoozed. Optional mirroring
also persists sync rules and the identities connecting originals to
managed copies, never a cache of event content.

## System context

```mermaid
flowchart LR
    subgraph mac["Mac"]
        app["MinMaxCal.app<br/>menu bar only"]
        ek["EventKit<br/>(calendars and reminders<br/>from every account)"]
        sm["launchd via SMAppService"]
        zoom["Zoom app"]
        teams["Microsoft Teams"]
        facetime["FaceTime"]
        edge["Microsoft Edge<br/>or the chosen browser"]
        browser["default browser"]
        defaults[("UserDefaults and<br/>takeover and sync ledgers")]
    end

    app -->|"read events and reminders,<br/>complete reminders,<br/>maintain enabled calendar copies"| ek
    ek -.->|"change notification"| app
    app -->|"register login item"| sm
    app -->|"zoommtg:// join"| zoom
    app -->|"msteams:// join"| teams
    app -->|"facetime.apple.com links"| facetime
    app -->|"Meet and Jitsi links"| edge
    app -->|"other links"| browser
    app <--> defaults
```

Boundary facts the design relies on:

- EventKit needs full access to events and to reminders, granted per app
  by the user through TCC. Full access is required: write-only access
  cannot list anything and completing a reminder is a write.
- The app runs as a UI element (`LSUIElement`), so it never shows in
  the Dock or the Cmd-Tab switcher and its only standing UI is the menu
  bar item. Settings and the takeover are windows the app activates
  itself to show.
- Network access is limited to explicit coaching model downloads;
  join links are handed to other apps.
  Enabled mirroring writes to EventKit and macOS synchronises those
  changes through the destination account.

## Guiding principles

1. **P1: Derive, don't own.** EventKit is the source of truth. The app
   re-reads it on every change notification and every wake, with a
   periodic fallback, and never caches event data across launches.
2. **P2: Pure rules.** Merging, truncation, countdowns, link detection,
   acceptance and takeover timing are pure functions over value types,
   unit tested without EventKit or a window.
3. **P3: Compiler-enforced boundaries.** Clean architecture mapped onto
   SPM targets; an illegal dependency is a build failure, not a review
   comment.
4. **P4: Approachable strict concurrency.** MainActor by default in UI
   targets, nonisolated core, one actor around EventKit, structured
   tasks everywhere.
5. **P5: System APIs only.** Anything the public frameworks do not
   expose is either computed from what they do expose by a rule written
   down in the README, or left out; private API is never called.
6. **P6: Calendar data is untrusted input.** Titles, notes and URLs come
   from invitations anyone can send. Link detection only ever produces
   URLs with known schemes and hosts, and notes render as text, HTML
   reduced to its characters and web anchors.

## Process model and lifecycles

The app process is the only process. It can start at login as a login item
(`SMAppService.mainApp`), stays resident as a menu bar item and quits
only from the agenda's footer. There is no helper, no daemon and no
notification spool: a takeover needs the app running, which is what
launch at login is for. A takeover whose moment passed while the app was
not running is still shown on launch when the moment is within the last
ten minutes (the README's rule), so a crash or an update during a
meeting's first minutes still surfaces it; while the app runs, anything
that fell due since the scheduler last ran fires on the next rebuild,
however long the Mac slept.

### Activation

`LSUIElement` is set in `Info.plist`, so the activation policy is
accessory from launch. The `MenuBarExtra` scene is the root; its window
style (`.menuBarExtraStyle(.window)`) hosts the agenda as SwiftUI rather
than as menu items, which is what allows checkboxes, join buttons and
colour marks in rows. Opening Settings or a takeover calls
`NSApp.activate()` first, since an accessory app's windows otherwise
open behind the frontmost app.

### Refresh cadence

One `AgendaModel` (MainActor) owns the current `Agenda` and rebuilds it
from the calendar port whenever any of these fire, merged into one
`AsyncStream` so there is exactly one consumer loop:

- `EKEventStoreChanged` (any calendar or reminder changed, in any app);
- a fallback every five minutes on mains power or fifteen minutes on
  battery, UPS power or in Low Power Mode;
- `NSWorkspace.didWakeNotification`, `screensDidWakeNotification`
  and `sessionDidBecomeActiveNotification` on the workspace's own
  notification centre, so returning to the Mac refreshes the agenda
  and reconciles any visible takeover even if only the displays slept
  or the user session was inactive;
- `NSSystemClockDidChange`, `NSSystemTimeZoneDidChange` and
  `NSCalendarDayChanged` (the clock was set, as NTP does after a wake,
  or the Mac landed in another time zone: every displayed time and the
  planned takeover moment are stale, and the minute timer and alarm are
  sleeping for a duration computed against the old clock, so the
  rebuild re-plans them at once);
- the selection or matching rules changing in Settings;
- a reminder completed or a takeover dismissed from the app's own UI;
- opening the agenda.

Each rebuild fetches today and tomorrow for the selected calendars
and lists, converts to Domain values inside the EventKit actor, runs the
pure merge and filter rules and publishes the new `Agenda`. The menu bar
title, the agenda list and the takeover scheduler all derive from that
one value.

Between fetches, minute ticks update countdowns, prune ended events and
expire completed rows from the current in-memory agenda. They neither
decode nor merge EventKit data and do not restart takeover alarms.
Rebuilds and minute ticks also reconcile the live takeover with the
agenda. When its item disappears, ends or is completed, the windows
close and return focus without recording a dismissal or fetching again.
Previews remain open until acted on.
An empty agenda sleeps until the next fallback refresh. Power-source
and Low Power Mode notifications adjust that deadline, fetching only
if the new fallback is already due. The power state is held in memory,
never polled on a tick. The Data adapter uses IOKit's
`kIOPSNotifyPowerSource`, which fires only when the active source
changes, and Foundation's Low Power Mode notification.

Three rules keep an idle minute cheap. The merged trigger stream keeps
only the newest pending element (`bufferingNewest(1)`), so a burst of
sync notifications during a rebuild costs one more rebuild, not one per
notification. The minute tick sleeps with a five-second tolerance so
the system can coalesce the wake-up with others; a tolerance only ever
lands late, never before the boundary. And a rebuild assigns only the
values that changed, so a minute in which nothing moved re-renders the
countdown alone. The title is published only when its text changes.
Change notifications still fetch immediately on battery; only the
fallback slows, so a missed notification may leave data stale for up
to fifteen minutes. Opening the agenda, waking or changing the clock
always fetches and re-plans the timers immediately.

## Package architecture

One root `Package.swift` defines every library target. The app shells
use the committed `MinMaxCal.xcodeproj/project.xcproj` in Xcode 27.2's
native JSON format, with shared schemes tracked alongside it.

```mermaid
flowchart TD
    App["MinMaxCalApp<br/>(composition root)"]
    iOS["MinMaxCal-iOS<br/>(single agenda screen)"]
    watchOS["MinMaxCal-watchOS<br/>(read-only agenda)"]
    Agenda["MinMaxCalAgenda<br/>(shared model, rows and buttons)"]
    Features["MinMaxCalFeatures<br/>(MenuBar, Takeover, Settings)"]
    Intents["MinMaxCalIntents<br/>(App Intents)"]
    Data["MinMaxCalData<br/>(ports and adapters)"]
    Domain["MinMaxCalDomain<br/>(pure)"]

    App --> Features & Agenda & Data & Intents
    iOS --> Agenda & Data
    watchOS --> Agenda & Data
    Intents --> Features & Agenda & Domain
    Features --> Agenda & Domain
    Agenda --> Data & Domain
    Features -.->|ports| Data
    Data --> Domain
```

- **MinMaxCalAgenda**: the shared `AgendaModel`, agenda rows, calendar
  marks, item details, calendar toggles, permission labels, matching
  fields, About links and action buttons. `AgendaRow` shares layout,
  time columns and title truncation; platform dimensions, time fonts
  and supported focus shapes live in separate files. `AgendaEntry`
  shares expansion, full titles, details, hover, keyboard and
  accessibility behaviour. The iOS shell defaults to all available
  lists without changing the Mac's persisted selection. Its rows retain
  larger touch targets and scaled dimensions.
  Passing no join or takeover preview action omits those controls.
  Mac-only presentation, settings and takeovers remain in
  `MinMaxCalFeatures`. `LinkedText` shares HTML sanitisation and
  attributed text, importing AppKit or UIKit as needed. It converts
  each notes string once and caches the result because the HTML
  importer is slow and main-thread bound.
- **MinMaxCalDomain**: entities and pure logic. Entities: `CalendarList`
  (identifier, title, colour, kind event or reminder, account name),
  `AgendaItem` (an event or a reminder: the set of member identifiers
  and occurrence dates it merged from, title, start, end, all-day, the
  calendars it is in, location, notes, URL, organiser, attendees with
  their responses, the current user's response, acceptance and the
  detected `JoinLink`), `JoinLink` (Zoom, Teams, Meet, Jitsi, FaceTime or other
  with the web URL to open and, for Zoom and Teams, the `zoommtg://`
  or `msteams://` deep link built from its meeting id and passcode as
  well), `JoinApp` (an installed
  app's bundle identifier and name), `Agenda` (items in time order
  with a horizon), `Takeover` (an item, its trigger and the moment it
  fires), `MatchingRules`, `Selection` and `JoinSettings` (which app,
  by bundle identifier, opens each service's links, nil being the
  default browser; value types Settings edits). Logic: `AgendaMerger`,
  `AgendaFilter`
  (past, declined, cancelled, completed, all-day and undated rules),
  `Acceptance`, `MenuBarTitle` (middle truncation by grapheme cluster),
  `Countdown` (two largest units, `<1m`, `now`, to the start or to the
  end of whatever is in progress), `JoinLinkDetector` (holding its
  `NSDataDetector` as a static, since every event's fields pass
  through it on every rebuild)
  and `TakeoverPlanner` (the next `Takeover` given an agenda, the
  ledger, the clock and the settings). `TakeoverLedger` and
  `TakeoverSettings` (the switches, the `TakeoverSound`, a name for
  `NSSound` that is Glass by default, or none, and the snooze
  durations) are Domain values too, so the planner is pure.
  Foundation value types (Date, URL and Data) are allowed; EventKit,
  AppKit, process, file and network APIs are banned.
- **MinMaxCalData**: protocol ports with adapter implementations.
  `CalendarSource` (`requestAccess`, `accessStatus`, `lists`,
  `agenda(from:to:selection:)`, `complete(reminder:)`, `changes`)
  with `EventKitCalendarSource`, whose decoder runs `JoinLinkDetector`
  over every item; `LoginItem` with `SMAppServiceLoginItem`;
  `LinkOpener` with
  `WorkspaceLinkOpener` (`open(_:in:)` opens a link in the app with a
  bundle identifier, the deep link when that app is the service's
  own, falling back to the default handler when the choice is nil or
  the app is not installed; `apps(for:)` lists the service's own app
  when installed, then the installed handlers of `https://` through
  `NSWorkspace.urlsForApplications(toOpen:)`);
  `SettingsStore` over `UserDefaults`, MainActor-isolated because
  `UserDefaults` is not `Sendable` on the macOS 27 SDK, holding the
  decoded values in memory and writing through so a read never decodes
  JSON; and `TakeoverLedgerStore`, which reads the `TakeoverLedger`
  JSON file once, serves it from memory behind a `Mutex` (it is the
  file's only writer) and prunes expired records when planning or saving.
  A snooze expires a day after the later of its recording and due times.
  Planning checks the ledger before pruning it. A damaged ledger is
  cleared on the next save. One module, split only if boundary violations
  appear.
- **MinMaxCalFeatures**: SwiftUI views and `@Observable` view models,
  MainActor by default, given ports via injection. Three folders, one
  per surface: `MenuBar` (the label and agenda list),
  `Takeover` (`TakeoverModel`, the panel view and the AppKit window
  controller that puts one borderless window on each screen) and
  `Settings` (the tabs and `SettingsModel`, which lists the
  takeover sounds by reading the audio files, by `UTType`, of the
  account's `~/Library/Sounds` rather than the sandbox container's,
  which the app sandbox lets it read, then `/Library/Sounds` and
  `/System/Library/Sounds`, and lists per service the apps
  `LinkOpener` finds, keeping a chosen app that is no longer installed
  in the list so the picker never goes blank; the list fields are
  `TextField`s over `ListField`'s `ParseableFormatStyle`s, so they
  commit when editing ends rather than on every keystroke). Split into
  targets if one surface grows a dependency the others must not see.
- **MinMaxCalIntents**: the App Intents and the `AgendaItemEntity`
  they return, reaching `AgendaModel` and `TakeoverModel` through
  `AppDependencyManager`. Its own target because `AppIntent` is
  `Sendable` and `perform()` nonisolated, so an intent cannot be a
  MainActor type, and `nonisolated` on a struct rejects the `@Property`
  and `@Dependency` wrappers it needs: the target is nonisolated by
  default and each intent hops to the main actor to call one model
  method. Every rule it needs, which item is next, which has a call,
  which reminder is first, lives on the models where the tests reach
  it. The entity carries the title, kind, times, countdown and
  detector-vetted join link and nothing else the invitation wrote
  (P6).
- **MinMaxCalApp**: builds adapters, injects ports, declares the
  `MenuBarExtra` and `Settings` scenes, registers the models with
  `AppDependencyManager`, names the Features intents package and the
  App Shortcuts phrases (which must sit in the app bundle) and owns
  the single refresh loop. No logic.

Coaching alone imports FluidAudio 0.18.0, with only the `Diarizer` trait
enabled. Its macOS-only targets are absent from the iPhone and Watch
dependency graphs. System frameworks are confined (P3):

| Framework | Only importable in |
|---|---|
| EventKit, ServiceManagement | MinMaxCalData |
| IOKit (power-source notifications) | MinMaxCalData |
| CoreGraphics (calendar colours) | MinMaxCalData |
| AppKit | MinMaxCalData (`NSWorkspace`), MinMaxCalAgenda (notes), Features and CoachingFeatures (UI) |
| AudioToolbox, UniformTypeIdentifiers | MinMaxCalFeatures (the takeover sound) |
| Core Audio, AVFoundation, Speech, CoreML, FluidAudio | MinMaxCalCoachingData (macOS only) |
| UserNotifications | MinMaxCalCoachingData (the shared notification delegate) |
| SwiftUI | MinMaxCalAgenda, MinMaxCalFeatures, MinMaxCalCoachingFeatures and the app shells |
| UIKit | the iOS app shell and shared notes importer on iOS |
| AppIntents | MinMaxCalIntents and MinMaxCalApp (App Shortcuts) |

## Concurrency model

| Target | Default isolation | Notes |
|---|---|---|
| MinMaxCalDomain | nonisolated | Sendable value types by construction |
| MinMaxCalData | nonisolated | one actor, `EventKitCalendarSource` |
| MinMaxCalAgenda | MainActor | shared agenda model and views |
| MinMaxCalFeatures | MainActor | `@Observable` MainActor view models |
| MinMaxCalIntents | nonisolated | `Sendable` intents hopping to the main actor |
| MinMaxCalApp | MainActor | wiring only |
| MinMaxCal-iOS | MainActor | agenda screen and scene lifecycle |
| MinMaxCal-watchOS | MainActor | read-only agenda and scene lifecycle |

All targets build with `SWIFT_DEFAULT_ACTOR_ISOLATION` set per the table,
`SWIFT_APPROACHABLE_CONCURRENCY=YES` and the Swift 6 language mode.

The calendar port has one actor: `EventKitCalendarSource`. Optional
coaching actors and their isolation are justified in its section below.
`EKEventStore` may be used from any thread but `EKEvent`, `EKReminder` and `EKCalendar`
objects must not cross threads, so the actor owns the store, performs
every fetch and write, and converts to Domain values before returning;
no EventKit object ever leaves it. Any further actor needs a written
justification here. `TakeoverLedgerStore` and `SyncLedgerStore` guard
their in-memory ledgers with a `Mutex` from `Synchronization`,
because its callers are synchronous and the critical section is a
copy. `@unchecked Sendable` and `nonisolated(unsafe)` are banned.

Under approachable concurrency, `nonisolated async` functions run on the
caller's actor, so the ports are plain `nonisolated async` and nothing
is marked `@concurrent`: the heaviest work is merging a day of events,
which is not worth moving off the main actor.

Events flow as `AsyncStream`s (the store's change notification, the
system changes of wake, session activation, clock, time zone and day,
power state and settings changes) consumed by `AgendaModel.run()`,
which the app starts in one `Task` from its initialiser: a menu bar app
has no view that is reliably alive to host the loop as a `.task`, and
modifiers on the `MenuBarExtra` label never run. The task lives as long
as the process. `run()` merges the streams in one task group and
fetches on invalidation or when the fallback is due. One cancellable
timer feeds the same loop for local minute updates and fallback
fetches; each pass re-plans it against the current clock and power
state. A pending fetch request cannot be overwritten by a timer tick.
The takeover scheduler is one `Task` stored on `TakeoverModel`,
sleeping until the planned moment, cancelled and replaced on every
agenda rebuild, so a changed or deleted event can never fire a stale
takeover. An already-due takeover is presented synchronously during
the rebuild, so successive wake refreshes cannot cancel it before it
appears and then move it outside the catch-up window.
If the planned takeover is already visible, the scheduler leaves it in
place without reactivating the app or repeating its sound and VoiceOver
announcement.
`CalendarSyncModel` coalesces refresh requests into its own task after
the agenda publishes, so a month of mirroring never delays the title.
It uses the same change, wake and power-aware fallback triggers, never
the minute tick. The other unstructured tasks bridge
`NotificationCenter` sequences into the streams and run the async
Complete action from SwiftUI button callbacks.

## Key data flows

### Permissions and selection (Settings)

1. First launch calls `requestFullAccessToEvents` then
   `requestFullAccessToReminders`. `Info.plist` carries
   `NSCalendarsFullAccessUsageDescription` and
   `NSRemindersFullAccessUsageDescription`. Denied or restricted access
   shows in the General tab with a button opening the Privacy pane; the
   app keeps running with whatever it has.
2. The Calendars tab lists `calendars(for: .event)` and `.reminder`
   grouped by `EKSource` title. Selection is stored as two sets of
   `calendarIdentifier` strings. Identifiers can change when an account
   is removed and re-added; a selected identifier that no longer exists
   is dropped silently on the next rebuild and the tab shows the
   calendar unselected, which is the honest state.
3. Nothing is selected by default. An empty selection yields an empty
   agenda and the icon alone in the menu bar, and the agenda's empty
   state links to Settings.

### Building the agenda (Glance and Agenda)

1. The actor fetches events with `predicateForEvents(withStart:end:
   calendars:)` from the start of today to the end of tomorrow and
   incomplete reminders with `predicateForIncompleteReminders(
   withDueDateStarting:ending:calendars:)` from the distant past to
   the end of tomorrow, so overdue reminders are included.
2. Each `EKEvent` becomes an `AgendaItem` member: the identity is
   `calendarItemIdentifier` plus `occurrenceDate` (recurring events
   share the former), the invite identity is
   `calendarItemExternalIdentifier`, acceptance follows `Acceptance`
   (the attendee with `isCurrentUser` is `.accepted`, the organiser
   is the current user or no attendee represents the current user), and
   `JoinLinkDetector` runs over `url`, `location` and `notes`.
3. `AgendaFilter` drops cancelled events (`status == .canceled`), events
   the current user declined, events whose end has passed and completed
   reminders. Events titled `Out of office`, ignoring case and
   surrounding whitespace, are hidden before merging, covering Google
   Calendar's default title without needing a private event type. Other
   all-day events and reminders without a due time stay in the agenda but
   are excluded from the title and from takeovers.
4. `AgendaMerger` first folds locally linked sync copies into their
   originals, retaining members and calendar colours while taking all
   content and acceptance from the original. It then groups by invite
   identifier and original recurrence date, then by exact
   start and end where titles are equal after trimming and case folding
   or one side is in `MatchingRules.genericTitles`. Events with
   matching specific titles also merge when either start or end matches
   exactly and the other differs by no more than half the shorter
   duration. Comparisons use the first member's times to avoid chaining
   matches. The merged times are the uniquely most common start/end pair
   among specific members. When tied, including two differing copies,
   they span the earliest start to the latest end. Generic titles still
   require exact timing. A group with two
   distinct specific titles splits into one item per specific title,
   generic members attaching to the first by calendar order. The merged
   item's title is the longest specific title and its calendars are
   the union; location, notes, URL, organiser, attendees, the user's
   response and acceptance come from the members with a specific title
   (or from every member when none has one), in calendar order, so a
   generic copy is never the source of truth for an invitation.
   Acceptance is true when any such member is accepted, since the user
   accepted the meeting somewhere.
5. `AgendaFilter.named` then drops any event left with only a generic
   title, since a lone `Busy` block is not a meeting and several never
   combine into one, and the result is sorted by start, reminders and
   events interleaved, and published as the new `Agenda`.

### Calendar mirroring (Settings)

`SyncSettings` stores Off, Compare or Sync and disabled-by-default
`SyncPolicy` calendar pairs in defaults. `CalendarSyncModel` asks the
`CalendarSyncSource` port, implemented by the existing EventKit actor,
for a rolling calendar month independent of the agenda selection.
Writable destinations must support Busy availability. Rules select
Busy, Travel or original title, location and links, Busy-only filtering
and all-day inclusion. No original notes, attendees or alarms are added.
Unknown availability resolves to Busy for both eligibility filters and
copy content, including the Busy-only all-day option. Explicit Free,
Tentative and Unavailable values retain their meaning.

`SyncPlanner` is pure. It expands the EventKit snapshot's occurrences
into individual destination events, excluding generated copies and
unaccepted invitations other than tentative responses. For syncing,
events with no current-user RSVP count as accepted even if they list
other attendees. Explicit pending, declined or unknown responses do not
gain this fallback. A `SyncIdentity` includes calendar, local item/event
identifiers, external UID and the
original recurrence date. External UIDs recover changed local IDs;
ambiguous identities pause that item. Native invitations already on the
destination need no copy. A shared invitation across source pairs needs
only the first pair's copy on that destination.

The private `sync.json` ledger stores identities, an opaque UUID, the
last known end, a missing-since time and whether a write has been
attempted, never event content. Comparison-only mappings can be dropped
when a pair changes; attempted writes retain ownership. An atomic
ledger write precedes calendar writes. Copies carry `MinMaxCal sync:`
and that UUID in their notes, so a crash after saving an event but
before recording its ID can recover it without another creation.
A corrupt or unwritable ledger stops writes. Missing calendars pause a
pair; absent originals and known copies require a second observation
at least a minute later before removal or recreation. Agenda rebuilds
prune ended links locally even with mirroring off or all pairs disabled.
Public EventKit IDs are read-only, so no UID is manufactured.

Compare records mappings and proposed changes but never writes to
EventKit. Per-event assessments reuse the eligibility rules and explain
exclusions, adoption, missing copies, existing invitations, shared pairs
and deferred work. Settings derives total and per-pair action counts
from the same writes, including removals without a source event.
Shared action labels and event details explain every write, including
field differences, alarms, tracking footers and removal reasons.
Events without changes appear only as counts; sources whose copies
will be removed are not counted again as unchanged or skipped.
Deferred work and unmatched copies show counts without event lists;
manual legacy-copy removal is collapsed and available only in Sync mode.
Unchecked pairs and errors remain visible.
Changing configuration invalidates the previous report. Refresh keeps
the last completed report visible until a replacement is ready, even
on failure. The Sync pane uses an explicit scroll view with pair editors
before the report and stable status rows, avoiding focus-driven Form
scrolling and transient removal of report content. Disabled or missing
calendar pairs remain editable and removable even with owned copies.
Links for previous calendar choices remain owned but are not maintained
by a pair with different calendars. Removal previews fetch owned copies within the
window and confirmation removes only that reviewed set. A write rehearsal
refreshes Compare and runs the same event, ownership,
destination and duplicate validation as live writes. Field preparation
uses a new unsaved EventKit event, never the existing copy. Rehearsal
does not call save, remove or commit and does not mark ledger entries as
managed. Per-operation results are transient and cleared when a new
comparison completes; they establish local checks only, not provider
acceptance or propagation.

The model retains the last check's input snapshot, interval and ledger
in memory alongside its plan. Export Report serialises these with the
current settings and ownership, action counts, reasons, rehearsal
results, errors and app/OS versions into a versioned JSON document.
It uses the displayed check without fetching, rehearsing or writing to
EventKit. Configuration changes clear stale snapshots;
an export without a snapshot still includes settings and errors.
The native file exporter writes only to a user-selected destination.
Event content is included only in this explicitly requested export and
is never added to the persistent sync ledger.

Legacy candidates require a recognised Calendar Sync signup marker,
no attendees and one original with exactly matching times and all-day
status among the configured source calendars. For recognised legacy
Google event IDs, Base32hex decoding recovers an embedded source UID.
That UID takes precedence over time-only inference, while times and
recurring occurrences must still match. Conflicting or duplicate copies
remain unclaimed. Unknown ID formats retain conservative time matching.
This format is inferred from exported calendar data, not a documented
provider API contract. Referral tokens identify neither events nor pairs.
Ambiguity suppresses creation and appears in Settings. Newly arriving
legacy copies are checked even when an earlier comparison already
reserved a new copy. Sync adopts surviving copies or recreates copies
the previous sync tool removed when stopped. Unlinked legacy copies
require individual review and explicit removal. That
cleanup and the pair's Remove Copies action only cover the next month.
Later and historical events remain untouched.

Every mutation re-reads the event and rejects changed snapshots,
attendees and missing ownership markers. Writes use `.thisEvent`,
never edit originals and check that configuration still permits each
operation. Creation also checks for newly arrived destination copies.
Store notifications request another coalesced check; equal
content produces no write. Turning Off or disabling a pair retains its
copies. Known copies fold into the app's agenda before its existing
matching rules, and MinMaxCal-marked copies alone cannot trigger a
takeover. External calendar applications retain their own merge rules.

### The menu bar title (Glance)

`MenuBarTitle.render(agenda:now:limit:)` picks the first timed,
incomplete item that is either an event which has not ended or a
reminder no more than one hour overdue. It truncates the title in the
middle to the configured limit (24 grapheme clusters by default, a
single `…` between the kept head and tail) and appends
`Countdown.text(for:now:)`, which counts down to the start, or to the end
once an event has started. Once a reminder is due, `Countdown` continues
to return `now`, but `MenuBarTitle` keeps it eligible for only one hour;
older incomplete reminders remain in the agenda while the menu bar
moves on. The `MenuBarExtra` label is an `Image` of the template icon
followed by that `Text`, written as two sibling views: wrapped in a
`Label`, SwiftUI shows the icon alone.
SwiftUI re-renders it only when `AgendaModel` publishes changed title
text, computed at each minute tick while the agenda has items. A long
title is capped rather than truncated by the system because status
items push their neighbours off the bar.

### Completing a reminder (Agenda and Takeover)

The tick in an agenda row, or Complete in a takeover, calls
`CalendarSource.setCompleted(_:reminder:)` with the member identifier.
The actor loads the reminder by `calendarItem(withIdentifier:)`, sets
`isCompleted` and saves with `commit: true`. The row is marked
completed optimistically and `AgendaModel` remembers it for five
minutes: the store no longer returns a completed reminder, so every
rebuild in that window puts the remembered item back, struck through
and with an undo button that calls the same port with `false`.
`MenuBarTitle` and `TakeoverPlanner` skip completed items. A save
error restores the row and shows the message inline.

### Scheduling and showing a takeover (Takeover)

1. `TakeoverPlanner.next(agenda:ledger:now:settings:)` returns the
   earliest `Takeover` not recorded as dismissed whose moment is in the
   future, within the last ten minutes or after `since`, the last time
   the scheduler ran: an accepted, non-all-day event's start when start
   takeovers are on, or a timed reminder's due date when reminder
   takeovers are on, or a snoozed reminder's snooze time. Each takeover
   carries one item; items due together come one after another, since
   dismissing one makes the next the earliest on the rebuild that
   follows.
   Events with no current-user RSVP are eligible too, including shared
   calendar events addressed to a general meeting alias. Explicit
   pending, tentative, declined and unknown RSVPs remain ineligible.
2. `TakeoverModel` sleeps until that moment in a child task restarted
   on every rebuild. The sleep has two legs: an ordinary one until
   five minutes before the moment, then, holding a
   `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)`
   assertion so App Nap cannot defer the timer, a zero-tolerance one
   to the moment itself. The assertion ends when the alarm fires or is
   cancelled, so the app naps between takeovers and never keeps the
   Mac awake. The task then asks the window controller to show, passing
   the sentence VoiceOver should read (`Weekly planning is starting`,
   `Call back is due`, `Call back is due again` after a snooze).
3. The window controller remembers the frontmost app, activates
   itself, then creates one borderless `NSWindow` per `NSScreen`, frame
   equal to the screen's frame, level `.screenSaver`, collection
   behaviour `canJoinAllSpaces`, `fullScreenAuxiliary` and
   `stationary`, each hosting the same `TakeoverView` through
   `NSHostingView`, with the key window on the screen holding the
   mouse and keyboard focus in its hosted content. The windows fade in
   over 0.2 seconds through `NSAnimationContext`, or appear at once when
   `accessibilityDisplayShouldReduceMotion` is set, the sound from
   `TakeoverSettings` plays once through `AudioServicesPlayAlertSound`
   (a `SystemSoundID` registered once per name from the file of that
   name in the Sounds folders, so it follows the alert volume and the
   Flash the screen accessibility setting), and the announcement is
   posted as an `AccessibilityNotification`. It
   observes `didChangeScreenParametersNotification` and adds, removes
   or refits windows while showing, since displays come and go
   mid-meeting; a window left with no screen is closed rather than kept
   black. Hiding fades the windows out and, unless the action was
   Join, hands activation back to the remembered app with
   `NSRunningApplication.activate(from:options:)`, so typing resumes
   where it stopped; Join leaves the front to the call's app.
4. The view shows the README's content with Dismiss leading and the
   primary action trailing, as in a system dialog, and marks the panel
   modal for VoiceOver. Return joins the call or completes the
   reminder. Escape snoozes reminders for the shortest configured
   duration through the Snooze menu's primary action, or dismisses
   when snooze is unavailable; every window forwards to the one model,
   so a click on any display acts for all.
5. Join calls `LinkOpener.open(_:in:)` with the app `JoinSettings`
   names for the link's service. By default Zoom links open as
   `zoommtg://zoom.us/join?confno=<id>&pwd=<passcode>` in
   `us.zoom.xos`, Teams links as `msteams://<host>/<path>?<query>` in
   `com.microsoft.teams2` (Edge when Teams is not installed at
   launch), FaceTime links in `com.apple.FaceTime` and Meet and Jitsi
   URLs in `com.microsoft.edgemac`,
   via `NSWorkspace.open(_:withApplicationAt:configuration:)`; any
   other choice opens the web URL in that app, and a nil choice, a
   missing app or any other link goes through `NSWorkspace.open(_:)`.
   The takeover dismisses before the other app comes forward, so the
   call is on top.
6. Dismiss, Complete and Join record the takeover's member identities,
   trigger and moment in `TakeoverLedger`, so an occurrence moved to a
   new time shows again; Snooze records that dismissal plus a snooze
   time, which the planner turns into a `.snooze` takeover. The ledger
   is re-read by the planner on the next rebuild, which the action
   triggers, so nothing is shown twice and a snooze survives a
   relaunch. Dismissals expire after a day. After sleep the scheduler
   checks snoozes due since its last run against the first rebuilt
   agenda, then prunes expired entries even when that agenda is empty.
   Relaunch uses the usual ten-minute lookback.

### Previewing a takeover (Agenda)

Preview Takeover in a row's context menu calls `TakeoverModel.preview(_:)`
with that item. The preview goes through the same window controller and
view as a live takeover; the only difference is the `Takeover.isPreview`
flag, which makes Complete and Snooze dismiss without touching EventKit
and keeps every action out of the ledger. `AgendaItem.Sample` keeps a
Domain fixture per kind of takeover (Zoom, Meet, Jitsi, no call,
reminder) with attendees, a location and notes filled in; the
`ImageRenderer` snapshot tests render each through the panel so every
part of it is exercised without a calendar.

### Launch at login (Always there)

The directly distributed app (`/Applications/MinMaxCal.app`, the only path
`SMAppService` should ever point launchd at) calls
`SMAppService.mainApp.register()` on its first launch and records that
it did in `UserDefaults`, so a user who turns it off stays off. The
General tab reflects `status`: `.requiresApproval` shows an explanation
and a button calling `SMAppService.openSystemSettingsLoginItems()`.
Development builds never register: a login item pointing at a build
directory breaks the moment the directory changes.
The `AppStore` configuration disables automatic registration; the user
opts in through General. Existing login item registrations are retained.

### Icons (Always there)

The menu bar icon matches the app mark's calendar leaf and full-screen
corners in monochrome. Its rounded page has two binding rings, a header
band and a single filled square in the lower right. The SVG lives in
`App/Assets.xcassets/MenuBarIcon.imageset` with `template-rendering-intent`
set to template so it takes the menu bar's colour, at 18 points. The app icon
is `App/Icons/AppIcon.icon`, an Icon Composer document with a white
calendar leaf inside orange full-screen corners over a blue tinted
glass tile. Its `icon.json` specialises two slots by appearance: the
background `fill-specializations` deepen the automatic gradient for
`dark`, and the mark layer's `fill-specializations` replace its own
colours with solid white for `tinted`, the appearance Icon Composer
labels Mono and from which the system derives its tinted and clear
icon styles. Every other appearance inherits the base entry. Xcode 27
compiles it into the asset catalogue with the flat
fallbacks macOS needs. `script/icons` renders the menu bar's `Leaf.svg`
at 1x and 2x, and `AppMark.svg` over a hard-coded approximation of the
gradient tile at Dock size, into the gitignored `.test-scratch`. It does
not render the Icon Composer document or its appearance variants;
build the app and switch the icon style in System Settings to inspect
the compiled icon.

## Optional meeting coaching (macOS only)

[COACHING.md](COACHING.md) documents model downloads and recording.
`MinMaxCalCoachingDomain`, `MinMaxCalCoachingData` and
`MinMaxCalCoachingFeatures` provide local speech inference, transcripts
and inline coaching UI. Features depends on ports in CoachingDomain; Data
implements them. The Mac shell composes these alongside the existing
agenda. The iPhone and Watch use no coaching target or permission.

The enabled preference defaults to false. The composition root creates
recording services only when enabled. Housekeeping can expire saved
meetings and clear stale notifications with coaching off.
Disabling cancels setup, stops and saves any recording, clears coaching
notifications and releases the feature. Enabling alone never records or
requests audio permission. Enabling checks saved models locally; missing
models need the explicit Download Speech Models action before Start
becomes available. Starting loads local models, never downloads them.
Model construction runs on the model-store actor so it cannot block the
agenda’s UI actor.

`AgendaMeetingCalendar` projects the existing merged agenda and detector
results into coaching values. There is no second EventKit store, access
request, polling loop or calendar subscription. Agenda rebuilds reconcile
future silent notification prompts; local ticks only update in-memory
upcoming meetings. Record lists every event with a Join button from the
same today-and-tomorrow agenda, without a separate 24-hour limit or link
filter. All-day events and generic links remain selectable. Automatic
prompts still require a timed event with a recognised conference URL.
Invitees provide optional name suggestions, never meeting eligibility.
Prompt identities include the member’s occurrence date and current start,
so moved recurring occurrences remain distinct. Prompts exclude past
starts when first seen and are cleared during recording. Launch clears
interrupted speaking cues and reconciles leftover prompts. Reconciliation
checks the time after reading pending and delivered notifications, so a
prompt delivered during the read stays actionable until the meeting ends.
Notification actions refresh the agenda and revalidate the occurrence.
Clicking the notification body asks for confirmation.
Recording always follows an explicit Start or Record choice. A manual
record button is available in the main agenda UI.

The shared notification delegate preserves registered categories and
requests alert permission only after an explicit notification or record
action. Coaching reminders are silent, crossing-based and at least two
minutes apart. Uncertain microphone attribution suppresses coaching.
The calendar menu bar title remains unchanged; its icon shows recording
or a target cue. When coaching is enabled, the panel has a recording
indicator on the left only during recording and an Events/Record
segmented selector at the top right. Selecting Record opens the recording
view without starting capture. The selected calendar event offers the
shared Join button with the existing service and app preferences.
Record when joining defaults on after opting into coaching. Its toggle
lives in Coaching settings and changes the default Join action in both
agenda panels and the takeover. Turning it off keeps explicit Join and
Record available on the takeover and leaves any current recording
running. Agenda joins create no capture or explicit calendar refresh
when coaching is disabled or the join preference is off. In both agenda
panels, Join opens the call regardless of recording readiness. When
recording is requested, the controller then refreshes and revalidates
the event, allowing recording before its scheduled start. Setup and
capture failures appear on Record.
The inline clear button switches to a group call and preserves the empty
name override when calendar suggestions refresh.
Start/End controls remain in the footer. Echo reduction is enabled by
default without a visible setting. The panel omits audio and storage
details.

Core Audio process taps capture system audio and AVAudioEngine captures
the microphone, with no screen or video capture. Capture always uses all
system audio; no app enumeration or audio-source selection is needed.
macOS 27 uses the read-only audio tap; a macOS 26-only wrapper suppresses
old tap API deprecation while keeping compiler checks elsewhere. The
bounded sample buffers feed Apple's on-device SpeechAnalyzer for English
transcription and FluidAudio's LS-EEND for remote diarisation. Core Audio
HAL voice activity detection records echo-aware microphone intervals
on a dedicated serial queue, independently of UI work;
only activity overlapping finalised microphone word timings counts as
"me". This is approximate: coincident speaker leakage and microphone
noise can still pass both checks. Shares may lag by several seconds.
When echo reduction is disabled, the immediate speaking indicator uses
the microphone level; speaking time still requires recognised words.
No LocalVQE, Silero or Parakeet models are loaded. Recognition runs
asynchronously at utility priority with bounded audio queues, outside
the remote diarizer's processing loop. Both audio sources retain their
shared capture clock; converted recognition buffers use contiguous
sample timing after the first timestamp to avoid resampling overlaps.
End drains the audio converters before finalising recognition. Finalised
words survive failures from either source, and a recognition timeout
keeps its specific error after cancellation and cleanup. Failure recovery
stops the analyser and drains its published results before returning;
only explicit teardown cancels the result reader.
Separate actors own speech inference, transcription, model setup and
history. C callbacks copy samples before returning. Unsafe Core Audio
operations are confined to Data. Capture errors preserve partial
summaries; Quit drains capture and saves. The remote diarizer finalises
and resets its state at hourly boundaries, retaining the loaded model.
Frames spanning a boundary are
split without losing samples. Microphone voice detection and ASR
continue uninterrupted. Remote speaker IDs include a session suffix,
so saved names never carry to a different model session accidentally.
The recording header counts down to the next speaker reset using audio
updates, with no extra timer. A saved stop notice suppresses an
identical global error so the warning appears once in the selected view.
An interrupted recording offers Restart Recording as the primary footer
action. It requires an explicit click, preserves the partial meeting in
history and starts fresh audio/model state with the same title, own name
and one-to-one hint. Remote speaker identities are fresh. A successful
End never offers restart. Delete Summary uses an inline confirmation in
the panel, avoiding a separate popover presentation. Deleting a failed
meeting also clears its matching capture warning.

The remote diarisation model lives in MinMaxCal's sandbox Application
Support/FluidAudio/Models, never in a checkout or bundle. Apple manages
the English recognition assets. Download Speech Models installs missing
assets explicitly after checking Apple speech support; readiness and
recording never download them. Launch removes the three obsolete
FluidAudio model downloads from MinMaxCal’s container.
Coaching history is atomically written per meeting in Application
Support/MinMaxCal/Meetings, including 15-second
checkpoints, transcript words and meeting-local speaker names. This is
user-created recording history, not a persisted agenda cache.
Saved meetings expire 48 hours after recording ends by default; Settings
offers 48 hours, seven days or 30 days, with no indefinite retention.
Removed retention preferences fall back to 48 hours. Expiry deletes the
whole meeting file, including transcripts, summaries, statistics and
speaker names, even when no transcript was captured. The history actor
prunes expired reads and writes and caches its files during a launch.
While coaching is enabled, one cancellable sleep targets the next expiry;
there is no minute scan. With coaching off, launch and agenda rebuilds
check for expiry, retaining only the next deadline between checks. A
damaged meeting file expires from its last modification if its recording
end cannot be read. Expired selections are cleared from memory too.
Other apps' containers are never modified. Copy Transcript is a labelled
button near the top of the meeting view, visible with the transcript
collapsed.
Meeting JSON export is not offered.

History rows expand their details inline, with one row open at a time.
Opening history never replaces the current recording panel or scrolls to
the top. Each row offers Copy Transcript and Delete without opening its
details; deletion asks for confirmation inline beneath that row and
scrolls the confirmation into view. The current recording stays above
history and is excluded from saved rows until capture ends. Unsaved
stopped recordings remain available to copy.
Live and saved meetings share their title, transcript, statistics and
speaker editing views. A shared Copy Transcript button handles both the
row shortcut and the transcript heading. No history filter is shown.

Event takeovers offer Join and Record as the primary Return action when
coaching is enabled and idle and Record when joining is on, with a
smaller secondary Join beside it. The primary Join action is blue. Model
setup must be ready for the recording action. Both actions reuse
JoinButton and the existing join handling.
The recording choice starts a revalidated calendar recording after
joining; failures appear inline on Record. Previews render identical
controls but never start audio capture or write the takeover ledger.
Disabled coaching and an existing recording retain the normal Join
action. App composition supplies recording callbacks, keeping
TakeoverModel independent of the audio implementation.

The existing minute tick checks an overdue planned takeover after
retiring finished entries. It can present a due event if an alarm was
delayed or a previous takeover expired, without rearming future alarms
or fetching EventKit on an idle tick.

## State and persistence

| Fact | Source of truth | The app's role |
|---|---|---|
| Events, reminders, attendees, responses, calendars, accounts | EventKit | read on every change, convert, never cache across launches |
| Reminder completion, its undo and enabled calendar copies | EventKit | write through the EventKit actor |
| Login item registration | launchd via `SMAppService` | register on opt-in or a direct download's first launch, reflect status |
| Selected calendars and lists, matching rules, takeover switches, sound and snooze durations, join apps, title limit | `UserDefaults` | sole owner |
| Dismissed and snoozed takeovers | `Application Support/MinMaxCal/takeovers.json` inside the app's sandbox container | sole owner, pruned daily |
| Sync rules and mode | `UserDefaults` | off by default |
| Original/copy identities and pending sync operations | `Application Support/MinMaxCal/sync.json` | sole owner; atomic writes before calendar mutations |

Deleting defaults and ledgers loses selections, snoozes and sync
ownership. Unknown tracking footers are reported rather than adopted
as authority to modify an event.
`TakeoverSettings` codes itself by hand so that settings saved before
the sound existed decode with the default sound, while a chosen
silence is stored as `null` and kept.

## Security and privacy model

- There is no analytics or log line containing a title, note or attendee.
  Optional coaching downloads models only after explicit setup; meeting
  audio never leaves the Mac. Enabled mirroring shares the selected
  fields through the destination calendar's existing account.
- Both app bundles include the shared `PrivacyInfo.xcprivacy`, declaring
  no tracking or collected data and `CA92.1` for the app's own
  `UserDefaults`. Both declare no non-exempt encryption. The shared
  About links expose `PRIVACY.md` and support contact details.
- Link detection (P6) only ever emits, for Zoom, `https://<zoom
  host>/j/<id>` and `zoommtg://zoom.us/...` built from a numeric
  meeting id and a passcode limited to URL-safe characters, for Teams,
  `https://<teams host>/l/meetup-join/<thread>/<n>` or
  `https://<teams host>/meet/<id>` and their `msteams://` twins built
  from a thread id, meeting id and passcode of URL-safe characters and
  a `context` that parses as JSON, `https://meet.google.com/...`,
  `https://meet.jit.si/...`, `https://facetime.apple.com/join...`, other
  recognised conference URLs or the event's own URL when it has an
  `http` or `https` scheme. Any other scheme in an invitation is ignored,
  so an event cannot make the app open a `file:` or custom-scheme URL.
- Luma's `luma.com/join/g-<token>` and Linux Foundation's
  `zoom-lfx.platform.linuxfoundation.org/meeting/<numeric id>` are
  recognised conference links in the URL, location or notes. They use
  the Other links app preference and retain their original web URL,
  including query parameters. The browser handles redirects and access
  checks; the app neither fetches them nor invents a Zoom deep link.
- Notes render as text with `http(s)` links only. Plain notes get their
  bare URLs detected; notes that look like HTML are first stripped of
  every element that would load a resource (`img`, `link`, `script`,
  `style`, `iframe`, `object`, `embed`, `video`, `audio`, `source`),
  then reduced by AppKit's HTML importer to their characters and
  anchors, of which only `http` and `https` survive, so no style,
  script or remote fetch comes along. A location is a `Link` to its
  own web URL when it contains one, otherwise to a `maps:` search for
  its text, built by the app.
- The app runs in the App Sandbox with the calendars entitlement
  (`com.apple.security.personal-information.calendars`, which covers
  reminders) and user-selected file access for exported reports, with
  the hardened runtime for notarisation.

Never-do list:

- Never call private EventKit API, including through KVC (P5).
- Never modify an original event. Calendar writes are confined to
  enabled sync copies and explicitly selected legacy-copy cleanup;
  reminder writes remain completion and undo.
- Never register a development build as a login item.
- Never open a URL from calendar data whose scheme and host the
  detector did not produce; the only other URLs opened are the app's
  own constants (System Settings panes in General, the repository and
  licence in About).

## Dependencies and toolchain

Dependency admission rule: more than 1,000 GitHub stars and a stable
release in 2026, or an explicitly recorded exception for packages owned
by an official language or project organisation. FluidAudio 0.18.0 is
admitted for local meeting coaching and its speech-model formats. This is an
explicit exception to avoid replacing the established speech pipeline.

Toolchain: Xcode 27.2, the macOS 27 SDK and Swift 6.4. The native JSON
project defines the Mac, iPhone and watch app targets and is readable
by Xcode 27 and later. Edit the project directly in Xcode or its
`project.xcproj`. Synchronised `App`, `iOSApp` and `watchOSApp` folders
discover source files and resources automatically for their own targets.
Property lists, entitlements and `App/Icons` are excluded from that
membership; the shared app icon and privacy manifest remain explicit
resources of all three targets. Keep scratch files outside app folders.
User-specific Xcode state remains gitignored. All targets enable dead
code stripping, user script sandboxing and generated asset and string
catalogue symbols. The explicit `arm64` architecture keeps Mac releases
limited to Apple silicon.
CI and releases select the newest installed Xcode 27 and require 27.2
or later. They download the Metal toolchain only when it is unavailable.
SwiftLint and SwiftFormat run with every rule enabled; disagreements
are disabled per line with a reason, and configuration excludes only
rules that conflict with other enabled rules or tools, each with a
recorded reason. SwiftLint requires the full Xcode toolchain selected
via xcode-select; CommandLineTools alone cannot load SourceKit.

If Xcode's Run on iPhone leaves a white screen but opening the app from
its icon works, compare a run with **Product → Scheme → Edit Scheme →
Run → Info → Debug executable** turned off. This isolates debugger
attachment from normal launch. Turn it back on for breakpoints.

Scripts follow the `script/` convention: `bootstrap` (Homebrew
dependencies, then Git-derived version settings), `build` (the app via
xcodebuild, defaulting to Release with `XCODE_CONFIGURATION` as an
override, versioned from the nearest reachable tag), `install`
(build with visible output, stop the current user's running app,
wait up to ten seconds for it to exit, then copy to /Applications and
launch a new instance), `zip` and `package` (the
distributable zip and its signing and notarisation, described under
Releases), `test` (unit tests via `swift test`, after sweeping
`.test-scratch`),
`analyze` (a from-scratch verbose build into `.build/analyze` so the
SwiftLint analyzer sees every compiler invocation, then periphery,
which reads an index store built into `.build/analyze-index` with
`COMPILER_INDEX_STORE_ENABLE=YES`. Its generic project configuration
avoids its legacy `.pbxproj` parser), `style [--fix]` (all linters) and
`icons` (PNG previews of the icon sources, rendered by AppKit so no
extra dependency is needed). Agent-driven builds inside a sandbox cannot nest
macOS sandboxes, so build scripts gate on `SV_SESSION_ID` and pass
`SWIFTPM_DISABLE_SANDBOX=1`, `SWIFT_BUILD_USE_SANDBOX=0`,
`--disable-sandbox` to `swift build` and `swift test`, the
`-IDEPackageSupportDisable*Sandbox` xcodebuild flags and
`OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox`, the last because
xcodebuild also sandboxes the macro plugin server that expands
`@Observable`.

The guardrails are layered so a mistake is caught as early as possible:
Swift 6 strict concurrency, strict memory safety and the type system at
compile time, with warnings treated as errors in every app, package and
test target. Compiler checks include soft deprecations and implicit
protocol overrides; linker warnings also fail builds. Xcode runs deep
Clang static analysis with its additional security, localisation and
conversion checks enabled, ready for any C-family sources. These Clang
checks do not analyse Swift, whose checks run in its own compiler.
`script/build` uses the committed project, preserves all build
diagnostics and propagates failure even if an older app bundle remains.
`script/test` first checks build, install and style handling with stub
tools, including install output, app replacement and relaunch order
and failures in an individual linter family.
After both Swift fixers run, `script/style --fix` checks the result with
both linters so conflicting fixes cannot silently pass.
The documentation checks cap the README at 200 source lines, including
blank lines, and require a Features section with at most five bullets.
Lines wrap at 72 columns except Markdown link definitions, keeping its
overview concise locally and in CI.

Further checks include SwiftLint and SwiftFormat with every rule enabled
at `script/style`
(`.swiftformat` requires SwiftFormat 0.64.0 or later, enables everything
and settles per-line disagreements in the code; `.swiftlint.yml` names
each SwiftLint rule it turns off and the rule or SwiftFormat behaviour
it conflicts with;
`Tests/.swiftlint.yml` relaxes the magic number and default parameter
rules for fixtures); shellcheck, shfmt, actionlint and zizmor over the
scripts and workflows in the same `script/style`; SwiftLint's analyzer
(`unused_import`, `unused_declaration`) plus periphery for dead code at
`script/analyze`; and tests. Unit tests cover every Domain rule
(`AgendaMerger`, `AgendaFilter`, `Acceptance`, `MenuBarTitle`,
`Countdown`, `JoinLinkDetector` and `TakeoverPlanner`) over hand-built
values, the Data decoders that turn EventKit objects into Domain values
over `EKEvent` and `EKReminder` objects created against an
`EKEventStore` that is never asked for access (creating objects and
setting their properties needs no TCC grant; attendees cannot be set
that way, so acceptance is tested in the Domain over plain values and
the decoder test only checks that attendee fields pass through), the
ledger and settings stores
over scratch directories, and the feature view models with the ports
replaced by fakes (plain classes guarding their state with a `Mutex`,
since a MainActor type cannot conform to a `Sendable` port), so the
agenda, the title, completion and the takeover schedule test without a
calendar account or a window. View rendering is checked with headless
`ImageRenderer` snapshots. Takeover keyboard tests send Return and
Escape to hosted windows using the same fakes. Nothing in the suite
touches the user's real calendars: EventKit access is only ever
requested by the app itself.

CI ("GitHub Actions CI" in `.github/workflows/tests.yml`) runs the style
checks on pushes to `main` and pull requests. The build-and-test and
analyze jobs run in parallel on GitHub's Xcode 27 public-preview image
(`runs-on: xcode-27`, arm64 only) and both assert Xcode 27 is present,
failing rather than skipping, so a green run always means the app
built, the tests passed and static analysis was clean (R2). The
test job also builds the iOS app and its embedded watchOS app unsigned
for generic devices and runs the suite under Address Sanitizer and
Thread Sanitizer, each in its own build directory and stopping on its
first finding. These instrument test builds only, so the shipped app
keeps its normal Release configuration. Packaging, signing and
notarisation run only in the Release workflow.

The test and release build jobs cache SwiftPM's download cache at
`~/Library/Caches/org.swift.swiftpm` and dependency checkouts and
repositories under `.build/DerivedData/SourcePackages`. The test job
also caches `.build/checkouts` and `.build/repositories`. Analysis
restores only the shared download cache, since its scratch build is
deleted before every run; the sanitizer builds also reuse downloads
from that cache. Keys include the runner OS, job and hashes of
`Package.swift`, `Package.resolved` when present and
`MinMaxCal.xcodeproj/project.xcproj`.
No compiled app, build product or signing credential is cached.
Dependabot groups GitHub Actions and Swift updates separately, checking
on Fridays at 08:00 UTC with a seven-day cooldown. The Swift group
contains one external dependency, FluidAudio.

### Releases

#### App Store builds

The Mac and iPhone apps use `com.mikemcquaid.MinMaxCal` for one free
App Store Connect record. The embedded watch app adds `.watchkitapp`
to that identifier. The iPhone preview's former `.iOS` identifier has a
separate container; changing it does not migrate its settings.
The source remains AGPL-3.0 with the additional permission in
`LICENSE-EXCEPTION` for App Store distribution.

Open the project, select the paid Developer Program team in
Signing & Capabilities and archive `MinMaxCal-AppStore` for Mac or
`MinMaxCal-iOS` for iPhone. The Mac scheme uses the `AppStore` release
configuration with automatic signing and the `APP_STORE` compilation
condition. Set a release version and an unused, increasing build
number before each upload, keeping the watch target's version and build
number aligned with the iPhone target. Validate and distribute through
Xcode Organizer to App Store Connect; `script/package` remains the
Developer ID and notarisation path for direct downloads.

The Release workflow uploads the Mac and iPhone with bundled Watch to
TestFlight before pushing the GitHub tag or publishing release binaries.
Only successful push CI from this repository's `main` can trigger
private builds. CI compares both ends of the push and records an
artefact for changes to `Package.swift`, `Package.resolved` or Swift
sources in `App/`, `Sources/`, `iOSApp/` or `watchOSApp/`.
Each push cancels private work for the `main` commit it replaces, even
when it only changes CI. The release checks the triggering CI run for
that artefact and confirms the tested commit is still at the tip of
`main`. Each platform checks the tip again immediately before uploading.

An official release holds the live release queue through publication.
Each private platform job takes that same queue before allocating its
build number. The platform matrix runs serially and attempts both
platforms after a failure. Dry runs use separate per-ref queues.
Each new upload's build number exceeds all build and
upload numbers Apple reports for that platform, including dotted numbers
and uploads still processing. Rerunning an older workflow therefore
cannot reuse its old run number.

Human push dry runs archive and export a signed IPA or Mac package, then
run `altool --validate-app` with the same API key without uploading a
build. The TestFlight job prepares Git-derived version settings
directly, without running Homebrew or installing linters. Missing
credentials or validation failures fail the dry run; Dependabot skips
signing because it cannot read secrets. `script/testflight` uses
`xcodebuild -exportArchive` with the `app-store-connect` method; private
uploads also set `testFlightInternalTestingOnly`.

TestFlight signing uses an imported Apple Distribution certificate and
explicit distribution profiles for the Mac, iPhone and Watch apps. The
Mac or iPhone profile supplies that archive's Team ID. Per-target
profile build settings keep each app's profile separate. Profiles must
match their target bundle identifiers before the script imports
certificates or invokes Xcode. A mismatch identifies the GitHub secret
to replace. Immediately before adding the signing keychain for Xcode,
the script reads the live search list and stops if that read fails.
Cleanup deletes only the temporary keychain, which also removes its
search-list entry, even if creation failed. It never restores a snapshot
over another process's keychain changes. Temporary credentials and newly
installed profiles are always removed. Profile validation alone does not
change the search list. Signing assets are GitHub secrets and are never
cached. Credential files are created with `umask 077` in a private
temporary directory. Archiving and export use `umask 022` so generated
code signatures and installer payloads remain readable by other users;
the existing credentials retain their private permissions.
Upload authentication reuses the existing notarisation API key
through `APP_STORE_KEY`, `APP_STORE_KEY_ID` and `APP_STORE_ISSUER_ID`
environment variables, without an interactive Apple Account login or
additional API secrets. The profiles come from
`MINMAXCAL_APP_STORE_IOS_PROFILE`, `MINMAXCAL_APP_STORE_WATCHOS_PROFILE`
and `MINMAXCAL_APP_STORE_MACOS_PROFILE`. The same Apple Distribution
certificate can sign both platforms when their profiles include it. Mac
package signing also requires a Mac Installer Distribution identity with
its private key in the imported bundle. The script selects a valid
installer identity for the profile's team from the temporary keychain
and passes its SHA-1 fingerprint to Xcode's export options. A missing
matching identity fails before archiving. CI uses the shared
`APP_STORE_CERTIFICATES` and `APP_STORE_CERTIFICATES_PASSWORD` secrets
unless `MINMAXCAL_APP_STORE_MACOS_CERTIFICATES` is set; that override
requires `MINMAXCAL_APP_STORE_MACOS_CERTIFICATES_PASSWORD`. Both Mac
identities can be exported together as one password-protected `.p12`.

Official releases use the dispatched version; private builds use the
nearest reachable version tag. Private retries allocate a new number.
`.github/testflight.rb` authenticates to Apple's API with the same key,
waits up to 20 minutes for processing and fails on invalid builds or a
timeout. Private uploads rely on the internal group's automatic
distribution. After processing succeeds, it expires all but the newest
20 unexpired `INTERNAL_ONLY` builds per platform, across versions.
Public builds are never retired by this cleanup. Expired builds cannot
be used by testers; Apple's usual 90-day expiry also applies to retained
builds.

Official releases find the external group named `Public Beta` (override
with the `TESTFLIGHT_PUBLIC_GROUP` Actions variable), set What to Test,
enable automatic notification, add the build and submit for beta review
when required. Upload, processing, group assignment or submission errors
prevent the GitHub tag and release. Apple's later beta review remains
asynchronous: publication does not wait for approval and does not create
an App Store release. Internal-only builds cannot be promoted to public
beta; an official release uploads a separate eligible build.

Before uploading publicly, the workflow saves the allocated build
number, version, platform, commit and run ID in a GitHub artefact
retained for 90 days. Mac artefact names use `testflight-macos-`;
existing iOS artefact names and recovery records remain supported. Each
matrix job restores only its platform's intent. Saving this intent must
succeed before an upload can start. Retries validate the identity and
query both Apple's builds and upload history. An accepted upload resumes
processing and distribution without another upload, even if the original
upload command failed. Distribution submits the build for beta review
when it is ready and has no existing submission. Retries reuse an
existing submission or testing build. Only an identity absent from both
Apple endpoints can be uploaded again. The plan refuses another build
number for a version already accepted publicly on that platform;
resuming this run's accepted build is allowed. A later accepted upload
with the same identity supersedes earlier failed or awaiting attempts.
An `AWAITING_UPLOAD` record has not received its binary. Without an
accepted transfer, a rejected or awaiting public upload requires a new
Release run with a fresh version. For a private upload, correct the
problem and retry the workflow; it keeps the marketing version and
allocates a fresh build number above Apple's history and all saved
public intents.

Apple build relationships identify upload audiences. Builds included in
the upload response take precedence over the earlier builds query, so a
manual upload completed between the two reads still counts. Apple does
not expose an upload's audience before its build is available. A recent
upload without a known audience or public intent blocks public uploads
until its audience is known or its timestamps leave the 24-hour window.
This includes manual uploads and does not classify private uploads as
public. Once classified, public uploads count from their creation time
and private uploads remain excluded. Public intent artefacts identify
otherwise unclassified uploads by platform, marketing version and build
number. A new dispatch refuses a version with an accepted public upload
on that platform, even before its build appears. Polling reports
rejected uploads immediately; public recovery requires a new release
version. Each actual upload command also needs a durable reservation
before starting. The quota counts these reservations, public builds and
matching Apple uploads, including failed or processing ones, without
counting the same attempt twice. An upload confirms only the reservation
active when that attempt started. Unconfirmed reservations last 25 hours
to cover the job's one-hour timeout and the rolling 24-hour window. An
archive failure can consume a slot without reaching Apple. Apple's later
upload timestamps also count. Private uploads and dry runs create no
public reservations. Missing API access fails closed.

Processing polls stop at the 20-minute deadline. Sleeps are limited to
the remaining time. Each paginated request shares that deadline,
including connection and response time. Late responses cannot start
another page, poll or distribution. A build ready before the deadline
can still be distributed.

The workflow refuses a fourth GitHub release in a rolling 24 hours,
checking published timestamps before building and immediately before
pushing the tag. The shared workflow queue prevents concurrent releases
from bypassing the check. Before a public upload, it also refuses a
fourth App Store-eligible upload across iOS and macOS in 24 hours,
including failed release attempts that reached Apple. This limits
retries that could consume Apple's beta-review quota. Private uploads
and dry runs do not consume these slots. API failures fail closed.
Manual uploads and releases outside this workflow must respect the same
limits.

One release normally needs two public slots, one per platform. Retrying
an accepted platform upload does not consume another slot. Public App
Store submission remains a separate manual step. See the [setup
guide](#set-up-testflight-releases) for the initial setup.

Before a future public App Store submission, publish the privacy policy
at its About link and complete the listing's privacy answers, support
URL, age rating, screenshots, trader status and review notes. The reviewed code supports
declaring Data Not Collected. Test both signed apps with real calendar accounts,
including denied permissions, reminder Undo and the Mac's takeovers,
mirroring, join links and opt-in login item. Store acceptance still
requires Apple's archive validation and review.

##### Set up TestFlight releases

Use [TESTFLIGHT.md](TESTFLIGHT.md) for beta descriptions, review notes,
beta licence copy and the other submission fields.

The iPhone setup adds four secrets to the Developer ID release setup.
Mac TestFlight adds a profile secret and an installer signing identity.
Both reuse your paid Apple Developer membership and the existing
`NOTARIZATION_KEY`, `NOTARIZATION_KEY_ID` and `NOTARIZATION_ISSUER_ID`
secrets. That team API key needs App Manager or Admin access to manage
external testing as well as upload builds. If these are not set up yet,
[enrol][apple-enrol] and follow Apple's [API key
instructions][apple-api-key], storing the key under those existing
secret names. The Team ID is read from each platform's profile.

TestFlight requires an App Store Connect app record and distribution
signing, but no public App Store release. Add macOS to the existing
record using **Distribution → Add Platform → macOS**. Both platforms use
the same main bundle ID and tester groups.

1. In [Certificates, Identifiers & Profiles][apple-identifiers],
   register explicit App IDs for `com.mikemcquaid.MinMaxCal` and
   `com.mikemcquaid.MinMaxCal.watchkitapp`, or reuse those already
   registered to your team. In [App Store Connect][app-store-connect],
   choose **Apps → + → New App**, select **iOS**, enter MinMaxCal,
   English (UK), the main bundle ID and a unique SKU such as
   `MinMaxCal`. Reuse an existing record if present. The Watch app uses
   the iOS record; public store listing details can wait.
2. In Xcode's **Settings → Apple Accounts**, select your team, open
   **Manage Certificates** and use **+ → Apple Distribution**, or reuse
   one whose private key you have. In Keychain Access's **My
   Certificates**, export that certificate with its private key as a
   password-protected `Apple-Distribution.p12`. See Apple's
   [certificate guide][apple-certificates].
3. In **Profiles → +**, create two [distribution profiles][apple-profiles]
   of type **App Store Connect**, one for each bundle ID, using that
   Apple Distribution certificate. Download both. Development and
   Ad Hoc profiles cannot be used for TestFlight.
4. In GitHub's **Settings → Secrets and variables → Actions**, add
   these four repository secrets. For each binary file, copy its
   encoded contents with `base64 -i /path/to/file | pbcopy`.

   | Secret | Value |
   |---|---|
   | `APP_STORE_CERTIFICATES` | Base64 of `Apple-Distribution.p12`, including its private key |
   | `APP_STORE_CERTIFICATES_PASSWORD` | Password used to export that `.p12` |
   | `MINMAXCAL_APP_STORE_IOS_PROFILE` | Base64 of the iPhone distribution profile |
   | `MINMAXCAL_APP_STORE_WATCHOS_PROFILE` | Base64 of the Watch distribution profile |

   For Mac uploads, also create a **Mac App Store Connect** profile for
   `com.mikemcquaid.MinMaxCal` using the same Apple Distribution
   certificate. Save its base64 contents as
   `MINMAXCAL_APP_STORE_MACOS_PROFILE`. Add a **Mac Installer
   Distribution** certificate using Xcode's **Manage Certificates**. In
   Keychain Access, export it together with the Apple Distribution
   identity, including both private keys, into one password-protected
   `.p12`. Update the shared certificate secrets or use the optional
   Mac-specific certificate secrets described above. A bundle containing
   only the iOS signing identity cannot sign the Mac installer package.

   `APP_STORE_CERTIFICATES` is one bundle used by both platform jobs.
   Re-exporting it does not regenerate its certificates. Keep the
   existing Apple Distribution identity and iPhone/Watch profiles.
   Create an installer identity only if you do not already have one.
   Adding that identity does not require new provisioning profiles;
   keep the Mac profile if it includes the existing Apple Distribution
   certificate and is valid for the Mac app.

   On your normal Mac account, check available signing identities with
   `security find-identity -v -p basic`. Look for `Apple Distribution:`
   and `3rd Party Mac Developer Installer:`. The latter is the keychain
   name for Mac Installer Distribution. In Keychain Access's **My
   Certificates**, each must expand to show its private key. This
   checks your Mac, not the saved GitHub bundle. GitHub cannot reveal a
   stored secret's value. If the original `.p12` is unavailable or its
   contents are uncertain, export those two identities together again,
   then update the certificate and password secrets. No certificate
   regeneration is needed when both identities are valid and available.

   Keep the existing Mac release secrets: the direct download still
   needs signing and notarisation. Renew the certificate and profiles
   before they expire, updating these secrets with their replacements.
5. In **MinMaxCal → TestFlight → Internal Testing**, open your personal
   group and select **Enable automatic distribution**. If no group
   exists or that option is unavailable, create an internal group with
   it selected and add yourself. An internal group must exist before you
   create the external group in Step 7. Keep any accepted invitation and
   installed TestFlight apps; existing testers need not repeat setup.
   Once CI passes for a current `main` push that changes Swift sources
   or package dependencies, it uploads private Mac and iPhone builds
   with the Watch app bundled on iPhone.
   Install TestFlight on your Mac and open the existing invitation to
   install the native Mac build. Public testing setup can wait until
   this private build works.
6. In **TestFlight → Additional → Test Information**, complete the beta
   description, feedback email and beta review contact details. Say no
   sign-in is required if applicable. Ensure any required agreements and
   export-compliance questions are complete. The app uses only Apple's
   operating-system encryption; all three plists declare no non-exempt
   use.
7. Under **External Testing**, create a group named **Public Beta**.
   External testers do not need App Store Connect organisation access.
   A different name requires the `TESTFLIGHT_PUBLIC_GROUP` repository
   Actions variable. A missing external group fails public releases;
   private uploads do not require one.
8. Push the workflow changes and wait for the Release dry run to pass.
   Then dispatch **Actions → Release → Run workflow** from `main` with
   a new bare version such as `0.2.0`. The workflow uploads the Mac and
   iPhone with Watch, adds both builds to the configured group and
   submits beta review before publishing the GitHub tag and Mac
   download. It sets **Automatically notify testers** for every release
   build.
9. Once Apple's first beta review is approved, open the configured
   external group (**Public Beta** by default), then **Testers →
   Create Public Link**, choose **Open to Anyone**, enable a
   tester limit of **10,000** and confirm. Reuse an existing public link
   and check that any device criteria allow Mac as well as iPhone.
   MinMaxCal's [public invitation][testflight-public-link] is in the
   README. Future official releases join the same group automatically
   and become available after any required review. No further group
   assignment or individual invitation is needed.

Only dispatching Release is repeated for official releases. Private
builds follow successful `main` CI automatically. For failures that can
be resolved without changing the release commit, address the cause and
choose **Re-run failed jobs** within 30 days of the initial run.
[GitHub reruns jobs at the original commit and only within that
window][github-actions-reruns]. Manual release ZIPs are retained for
30 days so quota waits and distribution retries can reuse them.
Push dry-run ZIPs expire after one day.

After 30 days, start a new Release run from `main`. If recovery requires
source or workflow changes, merge them and start a new run from the
updated branch. In either case, use a fresh version if the original
version already has a GitHub tag or Apple has accepted or rejected its
public TestFlight upload. The new release must start from an untagged
commit; the build rejects a commit already carrying any tag.

If the tag was pushed but GitHub publication failed, rerun the failed
publication job in the original run within 30 days. After that window,
finish publication for the existing tag using the original validated
ZIP: open **Releases → Draft a new release**, select the existing tag,
attach that ZIP, generate release notes and publish. Do not dispatch a
different version at the tagged commit or upload to Apple again. If the
original ZIP is unavailable, prepare an untagged commit and release a
fresh version.

After Apple accepts a public upload, retries reuse that build and
consume no new upload slot. At the limit, wait for a build or reservation
to leave its quota window. Processing can time out even if Apple later
finishes. Inspect that build before retrying.
See Apple's [TestFlight guide][apple-testflight] and
[external testing instructions][apple-external-testing].

[apple-enrol]: https://developer.apple.com/programs/enroll/
[apple-identifiers]: https://developer.apple.com/account/resources/identifiers/list
[app-store-connect]: https://appstoreconnect.apple.com/
[testflight-public-link]: https://testflight.apple.com/join/XhQqMckH
[apple-certificates]: https://developer.apple.com/help/account/certificates/certificates-overview/
[apple-profiles]: https://developer.apple.com/help/account/provisioning-profiles/create-an-app-store-provisioning-profile/
[apple-api-key]: https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/
[apple-testflight]: https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/
[apple-external-testing]: https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/
[github-actions-reruns]: https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs

#### Direct downloads

Three scripts turn a checkout into the artefact a release ships, split
so that only the last needs credentials:

- `script/build` defaults to Release, signed ad hoc. The repository's
  `MinMaxCal.app` symlink and the packaging scripts use the Release
  output even when `XCODE_CONFIGURATION=Debug` builds a debug app.
  The release workflow explicitly selects Release. `script/version` uses
  `git describe` to read the nearest reachable tag and validates it as
  three period-separated integers with no leading zeroes, matching
  Apple's `CFBundleShortVersionString` format and SemVer's numeric
  core. It writes that tag as `MARKETING_VERSION` in
  `.build/Version.xcconfig`, which `Info.plist` exposes to Finder and
  the About tab; a build with no reachable tag uses `0.0.0`.
  Bootstrap and the shared Mac schemes run the script, with the
  schemes running it before every build, so direct Xcode builds
  also refresh the version from Git. Both Debug and Release use the
  tracked `Version.xcconfig`, which defaults to `0.0.0` and optionally
  includes the generated file. Xcode can load the project after
  `.build` is cleared, before the pre-action regenerates the version.
  `CURRENT_PROJECT_VERSION` remains
  the build number for `script/build` and counts the default branch's
  commits (`git rev-list --count
  origin/main`, falling back to `main` and then `HEAD`), so it rises
  with every merge. CI and release checkouts fetch the full history so
  both the tags and count are available.
- `script/zip` verifies the built app's signature, then zips it with
  `ditto` as `.build/MinMaxCal-<version>.zip`, the version read from
  the built `Info.plist`, with `MinMaxCal.app` as the zip's only
  top-level entry.
- `script/package` needs every credential in its environment and
  fails without them. `DEVELOPER_ID_APPLICATION_CERTIFICATE`, a base64
  encoded `.p12` export of the Developer ID Application certificate
  and its private key (`base64 -i certificate.p12`), with
  `DEVELOPER_ID_APPLICATION_CERTIFICATE_PASSWORD`, is imported into a
  temporary keychain. The keychain joins the user's search list only
  while packaging, and the script selects exactly one valid Developer
  ID Application identity from it by certificate fingerprint before
  restoring the list and deleting the keychain on exit. The app is
  then signed again in place: the ad hoc build carries the
  `get-task-allow` entitlement Xcode adds to ad hoc signatures, which
  notarisation rejects, so `codesign` signs from the source
  `App/MinMaxCal.entitlements` with the hardened runtime and the
  secure timestamp notarisation requires. `NOTARIZATION_KEY` (the
  contents of an App Store Connect API key's `.p8` file),
  `NOTARIZATION_KEY_ID` and `NOTARIZATION_ISSUER_ID` send the zip to
  `notarytool`, wait for the verdict and print Apple's log when it is
  anything but `Accepted`; the ticket is stapled to the app, Gatekeeper
  is asked to assess it (`spctl --assess`) and the zip is remade around
  the stapled app.

The Release workflow (`.github/workflows/release.yml`) requires a bare
`MAJOR.MINOR.PATCH` version such as `0.1.0` on `workflow_dispatch` and
must be run on `main`. It rejects leading zeroes, `v`, prerelease
suffixes and build metadata, the development and dry-run versions, an
existing requested tag and a commit that already carries any tag. The
job creates the local tag before building so `script/build` stamps it
into the app, then signs, notarises and zips it. A release always runs
`script/package`, so a missing credential or failed signature,
notarisation, staple or Gatekeeper assessment terminates the job before
anything is pushed. The packaged zip is uploaded as an artefact and
launched on the ARM64 `macos-26` and `xcode-27` runners. Each checks its
actual OS and architecture and fails if the app exits within ten
seconds. These startup checks catch crashes and linking failures;
calendar access and UI interactions still need host testing. Only after
both pass and TestFlight distribution succeeds does a publishing job
automatically tag the original commit and create the GitHub release
with generated notes and that exact zip.
A push that touches the release workflow or its scripts, the native
Xcode project, package manifest or lockfile, app property lists,
entitlements or privacy manifest uses `9999.0.0` as a reserved valid
local-only version and repeats the build, signing, notarisation and
startup checks as a dry run, uploading the test artefact but pushing no
tag or release. It only lists existing releases, so the process cannot
rot unnoticed between releases. Dependabot cannot read Actions secrets,
so its dry runs explicitly skip signing and notarisation.

Releases ship as a Homebrew cask, so `brew upgrade` updates the app;
there is no updater in the app and no Mac App Store listing. The cask
lives in Homebrew/homebrew-cask, whose rules the release contract is
written to satisfy:

- Compatibility: releases are ARM64-only and require macOS Tahoe (26)
  or later. Builds still use Xcode 27 and the macOS 27 SDK.
- Gatekeeper: homebrew-cask audits signing (`brew audit --signing`
  runs `spctl --assess` on the installed app), so a release is
  Developer ID signed with the hardened runtime, notarised and stapled;
  an ad hoc build is never released.
- A stable, versioned URL: the tag is the bare version, the zip is
  `MinMaxCal-<version>.zip` and the app's `CFBundleShortVersionString`
  is the same string, so the cask interpolates one `version` into
  `https://github.com/MikeMcQuaid/MinMaxCal/releases/download/#{version}/MinMaxCal-#{version}.zip`
  and `brew livecheck` reads the next version straight from the latest
  release without a regex. Releases are always full releases, never
  drafts or prereleases, which `livecheck` skips.
- Notability: a new cask needs the repository to be at least 30 days
  old with 30 forks, 30 watchers or 75 stars, or three times that when
  its owner submits it. The cask is not submitted before then.

The target cask, for `brew create --cask` to be checked against:

```ruby
cask "minmaxcal" do
  version "0.1.0"
  sha256 "<shasum --algorithm 256 MinMaxCal-0.1.0.zip>"

  url "https://github.com/MikeMcQuaid/MinMaxCal/releases/download/#{version}/MinMaxCal-#{version}.zip"
  name "MinMaxCal"
  desc "Menu bar calendar with a full-screen takeover when something is due"
  homepage "https://github.com/MikeMcQuaid/MinMaxCal"

  depends_on arch: :arm64
  depends_on macos: ">= :tahoe"

  app "MinMaxCal.app"

  uninstall quit: "com.mikemcquaid.MinMaxCal"

  zap trash: "~/Library/Containers/com.mikemcquaid.MinMaxCal"
end
```

`uninstall quit:` matters because the app is always running, and the
`zap` removes the sandbox container that holds both the defaults and
the takeover ledger.

## Risks and open questions

| # | Risk | Mitigation |
|---|---|---|
| R1 | Calendar's own "Time to Leave" is private API, so a leave alert cannot match what Calendar shows | dropped from v1 by decision (P5); the options considered are below |
| R2 | the `xcode-27` runner image is a public preview that may change or lag Xcode 27 betas | the build and test job asserts Xcode 27 and fails loudly rather than skipping |
| R3 | SwiftUI `MenuBarExtra` in window style has no API to open or close itself programmatically and its window is not a normal `NSWindow` | the agenda is read-only enough to need neither; a takeover is its own windows and never depends on the popover |
| R4 | a takeover over a screen being shared or recorded shows the meeting's details to the other side, and macOS exposes no Focus state to read | open question: a Takeover tab switch to hold takeovers while the display is captured (`CGDisplayStream` cannot tell; `NSScreen` cannot either) needs a source of truth before it can be promised |
| R5 | join links in invitations vary by vendor and locale (`zoom.us/j`, `zoom.us/my`, `zoom.us/s`, vanity subdomains, `zoommtg://`, Meet links inside Google's `meet.google.com/...?hs=` forms, self-hosted Jitsi, Teams' classic `/l/meetup-join` and short `/meet` links and the government hosts) | the detector is pure and fixture-tested; every new shape becomes a fixture; unrecognised links still open in the browser |
| R6 | `calendarIdentifier` values change when an account is re-added | selection drops stale identifiers silently and the tab shows the truth; no attempt to match by name |
| R7 | `NSWindow` at `.screenSaver` level over a full-screen app on another Space behaves differently across macOS betas | the window controller is the one place that knows, and the install script exists so the real app is tried on real displays early |
| R8 | recurring events share `calendarItemIdentifier` across occurrences | every identity in the ledger includes `occurrenceDate` |
| R9 | a preview and a live takeover could be due at once | the scheduler owns the windows; a live takeover replaces a preview, never the reverse |

Time to leave, for the record: the public API has no travel time and
the decision was to leave it out rather than compute one. The options
were firing at the event's own alarms (`EKAlarm` offsets, pure system
data but not Calendar's travel estimate), computing an ETA with MapKit
from the Mac's location (a second opinion that can disagree with
Calendar and needs Location access) and reading the private value via
KVC (matches Calendar, unsupported, banned by P5). Event alarms are the
natural next step if a leave alert is wanted later, since they are
whatever the user already configured in Calendar.

An overdue reminder takes over once at its due time and then only
when snoozed, as many times as the user snoozes it; each snooze is a
fresh takeover in the ledger, so there is no cap and no automatic
repeat. Other open questions: whether the agenda should offer
Accept and Decline for unanswered invitations (EventKit cannot answer
an invitation, so this would open Calendar); and how many calendars
is too many for the periodic fallback fetch, which runs on the
EventKit actor. Host profiling determines whether the five-minute
mains and fifteen-minute battery intervals need revisiting.
