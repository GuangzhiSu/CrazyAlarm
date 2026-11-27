import AlarmKit
import Foundation
import Observation

struct ActiveChallenge: Codable, Equatable {
    var alarm: AlarmRecord
    var session: MissionSession
    var isPreview: Bool
}

extension ActiveChallenge {
    private enum CodingKeys: String, CodingKey { case alarm, session, isPreview }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        alarm = try values.decode(AlarmRecord.self, forKey: .alarm)
        isPreview = try values.decode(Bool.self, forKey: .isPreview)
        if let current = try? values.decode(MissionSession.self, forKey: .session) {
            session = current
        } else {
            let legacy = try values.decode(QuizSession.self, forKey: .session)
            session = try MissionSession(missions: alarm.missions, questions: alarm.questions)
            session.restoreLegacyQuiz(legacy)
        }
    }
}

private struct SavedState: Codable {
    var alarms: [AlarmRecord]
    var challenge: ActiveChallenge?
    var queue: [AlarmRecord] = []
}

@MainActor @Observable
final class AppStore {
    private(set) var alarms: [AlarmRecord] = []
    private(set) var challenge: ActiveChallenge?
    private(set) var isBusy = false
    private(set) var isAuthorized = false
    var errorMessage: String?
    var offersSystemSettings = false
    var notice: String?
    private var queue: [AlarmRecord] = []
    private let scheduler = AlarmScheduler()
    private let music = MusicPlayer()
    private var observationTask: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var followUpTask: Task<Void, Never>?
    private var persistenceLocked = false

    private static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CrazyAlarm", isDirectory: true).appendingPathComponent("alarms.json")
    }

    init() {
        do {
            if FileManager.default.fileExists(atPath: Self.fileURL.path) {
                let saved = try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: Self.fileURL))
                alarms = saved.alarms; challenge = saved.challenge; queue = saved.queue
            } else { alarms = [AlarmRecord()] }
        } catch {
            persistenceLocked = true
            errorMessage = "无法读取保存的闹钟，原文件已保留。请重新启动 App 后再试：\(error.localizedDescription)"
        }
        isAuthorized = scheduler.manager.authorizationState == .authorized
    }

    func observe() {
        guard observationTask == nil else { return }
        observationTask = Task { [weak self] in
            guard let self else { return }
            for await systemAlarms in self.scheduler.manager.alarmUpdates {
                guard !Task.isCancelled else { return }
                self.handleSystemAlarms(systemAlarms)
            }
        }
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            for await state in self.scheduler.manager.authorizationUpdates {
                guard !Task.isCancelled else { return }
                self.isAuthorized = state == .authorized
            }
        }
    }

    func becameActive() {
        isAuthorized = scheduler.manager.authorizationState == .authorized
        if let pending = UserDefaults.standard.string(forKey: "pendingQuizAlarmID"),
           let id = UUID(uuidString: pending) {
            UserDefaults.standard.removeObject(forKey: "pendingQuizAlarmID")
            if let alarm = alarms.first(where: { $0.id == id }) { begin(alarm, preview: false) }
        }
        do {
            let systemAlarms = try scheduler.manager.alarms
            handleSystemAlarms(systemAlarms)
            if isAuthorized, !isBusy, !persistenceLocked {
                // A one-shot alarm disappears after it is stopped. Reconcile the enabled UI
                // with the daemon rather than showing an alarm that is no longer scheduled.
                let ids = Set(systemAlarms.map(\.id))
                var updated = alarms
                for index in updated.indices where updated[index].isEnabled && !ids.contains(updated[index].id) {
                    updated[index].isEnabled = false
                }
                if updated != alarms { try persist(alarms: updated, challenge: challenge, queue: queue); alarms = updated }
            }
            if let challenge, !music.isRinging { startMusic(for: challenge) }
        } catch { errorMessage = error.localizedDescription }
    }

    private func handleSystemAlarms(_ systemAlarms: [Alarm]) {
        for system in systemAlarms where system.state == .alerting {
            // Follow-up alerts carry a derived ID; both resolve to the same alarm and missions.
            if let alarm = FollowUpAlarm.owner(of: system.id, in: alarms) { begin(alarm, preview: false) }
        }
    }

    private func persist(alarms: [AlarmRecord], challenge: ActiveChallenge?, queue: [AlarmRecord]) throws {
        guard !persistenceLocked else { throw StoreError.unreadable }
        let url = Self.fileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(SavedState(alarms: alarms, challenge: challenge, queue: queue))
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func save(_ alarm: AlarmRecord) async -> Bool {
        guard !isBusy, challenge == nil else { return false }
        isBusy = true; defer { isBusy = false }
        offersSystemSettings = false
        let previous = alarms.first(where: { $0.id == alarm.id })
        do {
            try alarm.validate()
            for mission in alarm.missions where mission.kind == .photo {
                guard let name = mission.referencePhoto,
                      FileManager.default.fileExists(atPath: MissionImages.directory.appendingPathComponent(name).path) else {
                    throw MissionError.missingReference
                }
            }
            for file in [alarm.sound.fileName, alarm.sound.alertFileName].compactMap({ $0 }) {
                guard FileManager.default.fileExists(atPath: MusicPlayer.soundsDirectory.appendingPathComponent(file).path) else {
                    throw AlarmValidationError.missingSound
                }
            }
            guard !persistenceLocked else { throw StoreError.unreadable }
            if alarm.isEnabled { try await DevicePermissionCenter.shared.ensure(missions: alarm.missions) }
            guard challenge == nil else { throw AlarmUpdateFailure.currentlyRinging }
            var updated = alarms
            if let index = updated.firstIndex(where: { $0.id == alarm.id }) { updated[index] = alarm }
            else { updated.append(alarm) }
            try await AlarmUpdateTransaction.perform(alarm, previous: previous, backend: scheduler) {
                guard self.challenge == nil else { throw AlarmUpdateFailure.currentlyRinging }
                try self.persist(alarms: updated, challenge: nil, queue: self.queue)
            }
            alarms = updated; isAuthorized = scheduler.manager.authorizationState == .authorized
            return true
        } catch {
            offersSystemSettings = (error as? PermissionProblem)?.needsSettings == true
            errorMessage = AlarmScheduler.describe(error)
            return false
        }
    }

    private func restoreSchedule(_ previous: AlarmRecord?, id: UUID) async {
        do {
            if let previous, previous.isEnabled {
                try await AlarmUpdateTransaction.perform(previous, previous: previous, backend: scheduler, commit: {})
            }
            else { try scheduler.cancel(id) }
        } catch { notice = "保存失败后无法恢复原闹钟，请检查闹钟开关并重新保存。" }
    }

    func toggle(_ alarm: AlarmRecord) async {
        var changed = alarm; changed.isEnabled.toggle()
        _ = await save(changed)
    }

    func delete(_ alarm: AlarmRecord) async {
        guard !isBusy, challenge == nil else { return }
        isBusy = true; defer { isBusy = false }
        do {
            guard !persistenceLocked else { throw StoreError.unreadable }
            try scheduler.cancel(alarm.id)
            try scheduler.cancelFollowUp(for: alarm.id)
            let updated = alarms.filter { $0.id != alarm.id }
            do { try persist(alarms: updated, challenge: nil, queue: queue) }
            catch { await restoreSchedule(alarm, id: alarm.id); throw error }
            alarms = updated
        } catch { errorMessage = error.localizedDescription }
    }

    func begin(_ alarm: AlarmRecord, preview: Bool) {
        guard !persistenceLocked else { errorMessage = StoreError.unreadable.localizedDescription; return }
        if let challenge {
            if challenge.alarm.id == alarm.id {
                // The same alarm (or its follow-up) is alerting again: hand it back to the in-app loop.
                if !challenge.isPreview, !preview { startMusic(for: challenge) }
                return
            }
            if !preview, !queue.contains(where: { $0.id == alarm.id }) {
                var pending = queue; pending.append(alarm)
                do { try persist(alarms: alarms, challenge: challenge, queue: pending); queue = pending }
                catch { errorMessage = error.localizedDescription }
            }
            return
        }
        do {
            let session = try MissionSession(missions: alarm.missions, questions: alarm.questions)
            let next = ActiveChallenge(alarm: alarm, session: session, isPreview: preview)
            try persist(alarms: alarms, challenge: next, queue: queue)
            challenge = next
            startMusic(for: next)
        } catch { errorMessage = error.localizedDescription }
    }

    private func startMusic(for challenge: ActiveChallenge) {
        do {
            if !music.isRinging { try music.ring(challenge.alarm.sound) }
            // Hand off the system alert to an uninterrupted local loop only AFTER playback starts.
            // A preview never stops a real system alarm with the same record ID.
            if !challenge.isPreview {
                try scheduler.stopRinging(challenge.alarm.id)
                keepFollowUpArmed(for: challenge.alarm)
            }
        } catch { errorMessage = "音频启动或切换失败：\(error.localizedDescription)" }
    }

    /// Dead-man switch: while missions are unfinished a follow-up system alarm is always pending.
    /// The foreground loop keeps pushing it back; if the app is suspended, killed, or the music is
    /// silenced, the push-backs stop and the system alarm rings again.
    private func keepFollowUpArmed(for alarm: AlarmRecord) {
        followUpTask?.cancel()
        followUpTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let challenge = self.challenge, !challenge.isPreview,
                      challenge.alarm.id == alarm.id else { return }
                await self.armFollowUp(for: alarm, after: FollowUpAlarm.foregroundDelay)
                try? await Task.sleep(for: .seconds(FollowUpAlarm.refreshInterval))
            }
        }
    }

    private func armFollowUp(for alarm: AlarmRecord, after delay: TimeInterval) async {
        do { try await scheduler.scheduleFollowUp(for: alarm, after: delay) }
        catch { notice = "无法预约再次响铃，请保持 App 在前台直到完成任务：\(error.localizedDescription)" }
    }

    /// Leaving the app (Home, app switcher, lock) with unfinished missions shortens the follow-up.
    func leftForeground() {
        guard let challenge, !challenge.isPreview else { return }
        Task { await armFollowUp(for: challenge.alarm, after: FollowUpAlarm.ringAgainDelay) }
    }

    @discardableResult
    func submit(_ answer: String) -> MissionSession.Result {
        guard var next = challenge else { return .incorrect }
        let result = next.session.submit(answer, questions: next.alarm.questions)
        return commitProgress(next, result: result)
    }

    func selectTile(_ tile: Int) -> MissionSession.Result {
        guard var next = challenge else { return .incorrect }
        let result = next.session.selectTile(tile)
        return commitProgress(next, result: result)
    }

    func recordEvidence(missionID: UUID, kind: MissionKind, count: Int = 1) {
        guard var next = challenge else { return }
        let result = next.session.recordEvidence(missionID: missionID, kind: kind, count: count)
        guard result != .incorrect else { return }
        _ = commitProgress(next, result: result)
    }

    private func commitProgress(_ next: ActiveChallenge, result: MissionSession.Result) -> MissionSession.Result {
        do {
            try persist(alarms: alarms, challenge: next, queue: queue)
            challenge = next
            if result == .allComplete { finish() }
        } catch { errorMessage = error.localizedDescription; return .incorrect }
        return result
    }

    func setListening(_ listening: Bool) throws {
        guard challenge != nil else { return }
        try music.setListening(listening)
    }

    func finish() {
        guard let challenge, challenge.session.isComplete else { return }
        do {
            if !challenge.isPreview {
                // Record completion first so a late stop callback can never re-arm a follow-up.
                UserDefaults.standard.set(Date(), forKey: FollowUpAlarm.completionKey(for: challenge.alarm.id))
                followUpTask?.cancel(); followUpTask = nil
                try scheduler.stopRinging(challenge.alarm.id)
                try scheduler.cancelFollowUp(for: challenge.alarm.id)
            }
            try persist(alarms: alarms, challenge: nil, queue: queue)
            music.stop()
            self.challenge = nil
            notice = "所有任务已完成，早上好 ☀️"
            if let next = queue.first {
                let remainder = Array(queue.dropFirst())
                try persist(alarms: alarms, challenge: nil, queue: remainder)
                queue = remainder
                begin(next, preview: false)
            }
        } catch { errorMessage = error.localizedDescription }
    }
}

private enum StoreError: LocalizedError {
    case unreadable
    var errorDescription: String? { "保存的闹钟文件无法读取。为保护原有数据，本次没有覆盖它。请重新启动后再试。" }
}
