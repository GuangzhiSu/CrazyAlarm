import ActivityKit
import AlarmKit
import SwiftUI

struct CrazyAlarmMetadata: AlarmMetadata { var alarmID: String }

@MainActor
final class AlarmScheduler: AlarmSchedulingBackend {
    let manager = AlarmManager.shared

    func authorize() async throws {
        let state = manager.authorizationState == .notDetermined
            ? try await manager.requestAuthorization() : manager.authorizationState
        guard state == .authorized else { throw SchedulingError.permissionDenied }
    }

    func state(of id: UUID) throws -> RegisteredAlarmState? {
        guard let alarm = try manager.alarms.first(where: { $0.id == id }) else { return nil }
        return alarm.state == .alerting ? .alerting : .scheduled
    }

    func register(_ alarm: AlarmRecord) async throws {
        try alarm.validate()
        try await authorize()
        let weekdays: [Locale.Weekday] = alarm.weekdays.sorted(by: { $0.rawValue < $1.rawValue }).map {
            switch $0 {
            case .sunday: .sunday
            case .monday: .monday
            case .tuesday: .tuesday
            case .wednesday: .wednesday
            case .thursday: .thursday
            case .friday: .friday
            case .saturday: .saturday
            }
        }
        let recurrence: Alarm.Schedule.Relative.Recurrence = weekdays.isEmpty ? .never : .weekly(weekdays)
        let schedule = Alarm.Schedule.relative(.init(time: .init(hour: alarm.hour, minute: alarm.minute), repeats: recurrence))
        let configuration = Self.configuration(alarmID: alarm.id, title: alarm.title,
                                               soundFile: Self.soundFile(for: alarm), schedule: schedule)
        _ = try await manager.schedule(id: alarm.id, configuration: configuration)
    }

    static func soundFile(for alarm: AlarmRecord) -> String { alarm.sound.alertFileName ?? "MorningSpark.wav" }

    /// Shared by the original alarm and its follow-ups. The system slide-to-stop control cannot be
    /// removed, so it runs `RingAgainIntent`, which re-arms a follow-up until the missions are done.
    static func configuration(alarmID: UUID, title: String, soundFile: String, schedule: Alarm.Schedule,
                              isFollowUp: Bool = false) -> AlarmManager.AlarmConfiguration<CrazyAlarmMetadata> {
        let shownTitle = LocalizedStringResource(stringLiteral: isFollowUp ? "任务未完成 · \(title)" : title)
        let button = AlarmButton(text: "完成任务", textColor: .white, systemImageName: "brain.head.profile")
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(title: shownTitle,
                                            secondaryButton: button, secondaryButtonBehavior: .custom)
        } else {
            alert = AlarmPresentation.Alert(title: shownTitle,
                                            stopButton: AlarmButton(text: "稍后再响", textColor: .white, systemImageName: "repeat"),
                                            secondaryButton: button, secondaryButtonBehavior: .custom)
        }
        let attributes = AlarmAttributes(presentation: AlarmPresentation(alert: alert),
                                         metadata: CrazyAlarmMetadata(alarmID: alarmID.uuidString),
                                         tintColor: Color(red: 0.18, green: 0.8, blue: 0.88))
        return .alarm(schedule: schedule, attributes: attributes,
                      stopIntent: RingAgainIntent(alarmID: alarmID.uuidString, alarmTitle: title, soundFile: soundFile),
                      secondaryIntent: OpenQuizIntent(alarmID: alarmID.uuidString),
                      sound: .named(soundFile))
    }

    /// Replaces any pending follow-up for `alarmID` with a one-shot alert `delay` seconds from now.
    static func scheduleFollowUp(alarmID: UUID, title: String, soundFile: String, after delay: TimeInterval) async throws {
        let manager = AlarmManager.shared
        guard manager.authorizationState == .authorized else { throw SchedulingError.permissionDenied }
        let followUpID = FollowUpAlarm.id(for: alarmID)
        if try manager.alarms.contains(where: { $0.id == followUpID }) { try manager.cancel(id: followUpID) }
        let schedule = Alarm.Schedule.fixed(Date().addingTimeInterval(delay))
        let followUp = Self.configuration(alarmID: alarmID, title: title, soundFile: soundFile,
                                          schedule: schedule, isFollowUp: true)
        _ = try await manager.schedule(id: followUpID, configuration: followUp)
    }

    func scheduleFollowUp(for alarm: AlarmRecord, after delay: TimeInterval) async throws {
        try await Self.scheduleFollowUp(alarmID: alarm.id, title: alarm.title,
                                        soundFile: Self.soundFile(for: alarm), after: delay)
    }

    func cancelFollowUp(for id: UUID) throws { try cancel(FollowUpAlarm.id(for: id)) }

    /// Silences the system alert of the alarm or of its follow-up; the in-app loop takes over.
    func stopRinging(_ id: UUID) throws {
        try stopIfAlerting(id)
        try stopIfAlerting(FollowUpAlarm.id(for: id))
    }

    func cancel(_ id: UUID) throws {
        if try manager.alarms.contains(where: { $0.id == id }) { try manager.cancel(id: id) }
    }

    func stopIfAlerting(_ id: UUID) throws {
        if try manager.alarms.contains(where: { $0.id == id && $0.state == .alerting }) { try manager.stop(id: id) }
    }

    static func describe(_ error: Error) -> String {
        if error is PermissionProblem || error is AlarmUpdateFailure { return error.localizedDescription }
        let detail = error as NSError
        if let alarmError = error as? AlarmManager.AlarmError, alarmError == .maximumLimitReached {
            return "系统报告已达到闹钟登记上限，请关闭不需要的闹钟后重试。本次修改未保存。\n\(detail.domain) · \(detail.code)"
        }
        if detail.domain.contains("AlarmKit") {
            return "系统暂时无法保存闹钟，请稍后重试。本次修改未保存。\n\(detail.domain) · \(detail.code)"
        }
        return error.localizedDescription
    }
}

enum SchedulingError: LocalizedError {
    case permissionDenied
    var errorDescription: String? { "闹钟权限未开启。请到「设置 → App → CrazyAlarm → 闹钟」允许访问，再启用闹钟。" }
}
