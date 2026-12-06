import MinMaxCalAgenda
import MinMaxCalCoachingData
import MinMaxCalCoachingFeatures
import MinMaxCalFeatures

extension MinMaxCalApp {
    func makeCoaching(agenda: AgendaModel, takeover: TakeoverModel, sync: CalendarSyncModel) -> CoachingController {
        Task.detached(priority: .utility) {
            SpeechModels.removeObsoleteDownloads()
        }
        let notifier = TargetNotifications()
        notifier.onMeetingResponse = { [weak delegate = delegate] id, recordImmediately in
            await delegate?.respondToMeeting(id, recordImmediately: recordImmediately)
        }
        let coachingController = CoachingController(pruneHistory: { retention in
            try await JSONMeetingStore().load(meetingRetention: retention).map { $0.expiry(retention: retention) }.min()
        }, makeModel: {
            MeetingModel(
                recorder: SystemAudioRecorder(),
                store: JSONMeetingStore(),
                speechModels: SpeechModels(),
                calendar: AgendaMeetingCalendar(agenda: agenda),
                defaults: .standard,
                notifier: notifier,
            )
        })
        Task {
            guard coachingController.enabled == false else {
                return
            }

            notifier.clear()
            try? await notifier.updateMeetingPrompts([], at: .now)
        }
        delegate.coaching = coachingController
        delegate.agenda = agenda
        takeover.recordingEnabled = { coachingController.enabled && coachingController.model?.phase == .idle }
        takeover.recordingReady = { coachingController.canRecord }
        takeover.recordsJoinsByDefault = { coachingController.recordOnJoin }
        takeover.onRecord = { item in Task {
            await agenda.rebuild()
            await coachingController.record(item)
        }
        }
        agenda.onRebuild = { agenda, now in
            takeover.schedule(agenda: agenda, now: now)
            sync.requestRefresh()
            coachingController.agendaChanged(at: now)
        }
        agenda.onTick = { agenda, now in
            takeover.tick(agenda: agenda, now: now)
            coachingController.tick(at: now)
        }
        return coachingController
    }
}
