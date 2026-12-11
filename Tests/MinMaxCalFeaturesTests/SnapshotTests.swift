import AppKit
import Foundation
import MinMaxCalAgenda
import MinMaxCalData
import MinMaxCalDomain
@testable import MinMaxCalFeatures
import SwiftUI
import Testing

struct SnapshotTests {
    // MARK: Internal

    @Test
    func `renders an agenda row`() throws {
        let link = try JoinLink(service: .zoom, url: #require(URL(string: "zoommtg://zoom.us/join?confno=1")))
        let row = AgendaRow(
            item: Fixtures.event("e", title: "Weekly planning", link: link),
            style: .agenda,
            onJoin: { _ in },
        )
        let image = try #require(render(row.frame(width: 360)))
        #expect(image.width == 360)
        #expect(image.height > 0)
    }

    @Test
    func `renders every takeover sample`() throws {
        let model = try TakeoverModel(
            source: FakeCalendarSource(),
            opener: FakeLinkOpener(),
            ledger: Fixtures.ledgerStore(),
            settings: Fixtures.settingsStore(),
            presenter: FakePresenter(),
            clock: Fixtures.clock,
        )
        for sample in AgendaItem.Sample.allCases {
            model.preview(sample.item(now: Fixtures.now))
            let image = try #require(render(TakeoverView(model: model).frame(width: 1_200, height: 900)))
            #expect(image.width == 1_200)
            model.dismiss()
        }
    }

    @Test
    func `renders the agenda`() async throws {
        let source = FakeCalendarSource()
        source.items = [Fixtures.event("e", title: "Weekly planning"), Fixtures.reminder("r", title: "Call back")]
        let model = try AgendaModel(
            source: source,
            settings: Fixtures.settingsStore(),
            opener: FakeLinkOpener(),
            clock: Fixtures.clock,
        )
        await model.rebuild()

        let image = try #require(render(AgendaView(model: model)))

        #expect(image.width == 420)
        #expect(image.height > Self.footerHeight, "the rows must give the list its height")
    }

    @Test
    func `renders the About tab`() throws {
        let image = try #require(render(AboutTab().frame(width: 520)))

        #expect(image.width == 520)
        #expect(image.height > 0)
    }

    @Test(arguments: [false, true])
    func `renders recording actions in live and preview takeovers`(preview: Bool) throws {
        let model = try TakeoverModel(
            source: FakeCalendarSource(),
            opener: FakeLinkOpener(),
            ledger: Fixtures.ledgerStore(),
            settings: Fixtures.settingsStore(),
            presenter: FakePresenter(),
            clock: Fixtures.clock,
        )
        model.recordingEnabled = { true }
        model.recordingReady = { true }
        let item = AgendaItem.Sample.zoomEvent.item(now: Fixtures.now)
        model.present(Takeover(entries: [.init(item: item, trigger: .start)], moment: item.start, isPreview: preview))
        #expect(model.offersRecording(for: item))
        let image = try #require(render(TakeoverView(model: model).frame(width: 1_200, height: 900)))
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png
            .write(
                to: Fixtures.scratchDirectory()
                    .appending(path: preview ? "recording-preview.png" : "recording-takeover.png")
            )
    }

    // MARK: Private

    private static let footerHeight = 60

    private func render(_ view: some View) -> CGImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }
}
