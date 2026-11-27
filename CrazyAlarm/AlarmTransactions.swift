import Foundation

enum RegisteredAlarmState { case scheduled, alerting }

@MainActor
protocol AlarmSchedulingBackend {
    func state(of id: UUID) throws -> RegisteredAlarmState?
    func cancel(_ id: UUID) throws
    func register(_ alarm: AlarmRecord) async throws
}

extension AlarmRecord {
    func hasSameSystemConfiguration(as other: AlarmRecord) -> Bool {
        id == other.id && hour == other.hour && minute == other.minute && title == other.title
            && weekdays == other.weekdays && sound == other.sound
    }
}

enum AlarmUpdateFailure: LocalizedError {
    case currentlyRinging, inconsistentState
    case recoveryFailed(original: String, recovery: String)
    var errorDescription: String? {
        switch self {
        case .currentlyRinging: "这个闹钟正在响铃，请先完成当前任务再编辑。"
        case .inconsistentState: "本地记录与系统闹钟状态不同步。本次没有修改系统闹钟，请重新打开 App 后再试。"
        case .recoveryFailed(let original, let recovery):
            "保存失败，且无法确认原闹钟已恢复。请立即检查开关并重新保存。\n保存错误：\(original)\n恢复错误：\(recovery)"
        }
    }
}

/// Owns the replace/commit/rollback sequence; never cancels an unrelated alarm.
@MainActor
enum AlarmUpdateTransaction {
    static func perform(_ alarm: AlarmRecord, previous: AlarmRecord?, backend: any AlarmSchedulingBackend,
                        commit: () throws -> Void) async throws {
        let existing = try backend.state(of: alarm.id)
        guard existing != .alerting else { throw AlarmUpdateFailure.currentlyRinging }
        if existing != nil && previous == nil { throw AlarmUpdateFailure.inconsistentState }
        let unchanged = alarm.isEnabled && previous?.isEnabled == true && existing != nil
            && previous.map { alarm.hasSameSystemConfiguration(as: $0) } == true
        var mutated = false
        do {
            if !unchanged {
                if existing != nil { try backend.cancel(alarm.id); mutated = true }
                if alarm.isEnabled {
                    // Mark before the await because a remote registration can fail with an uncertain outcome.
                    mutated = true
                    try await backend.register(alarm)
                }
            }
            try commit()
        } catch {
            let original = error
            if mutated {
                do {
                    if try backend.state(of: alarm.id) != nil { try backend.cancel(alarm.id) }
                    if existing != nil, let previous, previous.isEnabled { try await backend.register(previous) }
                } catch {
                    throw AlarmUpdateFailure.recoveryFailed(original: original.localizedDescription, recovery: error.localizedDescription)
                }
            }
            throw original
        }
    }
}

/// Follow-up ("ring again") alarms keep an unfinished wake mission alive after the system
/// slide-to-stop control is used. AlarmKit cannot hide that control, so every stop without
/// finishing the missions schedules another one-shot alert under a derived, reversible ID.
enum FollowUpAlarm {
    /// Delay before a dismissed, unfinished alarm rings again.
    static let ringAgainDelay: TimeInterval = 60
    /// While a mission is open in the foreground the follow-up is pushed back on this cadence,
    /// so it only fires if the app is suspended, killed or the music is otherwise silenced.
    static let refreshInterval: TimeInterval = 30
    static let foregroundDelay: TimeInterval = 90
    /// A stop reported this soon after completion is ignored so a finished alarm never re-arms.
    static let completionGrace: TimeInterval = 120

    private static let mask: [UInt8] = [0x5A, 0xC3, 0x17, 0xE9, 0x2B, 0x84, 0x0F, 0x00,
                                        0x00, 0x00, 0x66, 0x91, 0x3D, 0xB2, 0x48, 0xF5]

    /// Involution: `id(for: id(for: x)) == x`, so either side can be recovered without storage.
    static func id(for alarmID: UUID) -> UUID {
        var bytes = alarmID.uuid
        withUnsafeMutableBytes(of: &bytes) { raw in
            for index in raw.indices { raw[index] ^= mask[index] }
        }
        return UUID(uuid: bytes)
    }

    /// Resolves a system alarm ID (original or follow-up) to the alarm record it belongs to.
    static func owner(of systemID: UUID, in alarms: [AlarmRecord]) -> AlarmRecord? {
        alarms.first(where: { $0.id == systemID }) ?? alarms.first(where: { id(for: $0.id) == systemID })
    }

    static func shouldRingAgain(completedAt: Date?, now: Date = Date()) -> Bool {
        guard let completedAt else { return true }
        return now.timeIntervalSince(completedAt) > completionGrace || now < completedAt
    }

    static func completionKey(for alarmID: UUID) -> String { "missionCompletedAt.\(alarmID.uuidString)" }
}
