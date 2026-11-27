import AppIntents
import Foundation

struct OpenQuizIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "打开 CrazyAlarm 答题"
    static var openAppWhenRun: Bool = true

    @Parameter(title: "闹钟 ID") var alarmID: String

    init() {}
    init(alarmID: String) { self.alarmID = alarmID }

    func perform() async throws -> some IntentResult {
        UserDefaults.standard.set(alarmID, forKey: "pendingQuizAlarmID")
        return .result()
    }
}

/// Runs when the system slide-to-stop control (which AlarmKit cannot hide) dismisses an alert.
/// Dismissing is not completing: the missions stay pending and the alarm rings again shortly,
/// repeating until every mission has been finished inside the app.
struct RingAgainIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "未完成任务，稍后再次响铃"
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    @Parameter(title: "闹钟 ID") var alarmID: String
    @Parameter(title: "闹钟名称") var alarmTitle: String
    @Parameter(title: "铃声文件") var soundFile: String

    init() {}
    init(alarmID: String, alarmTitle: String, soundFile: String) {
        self.alarmID = alarmID; self.alarmTitle = alarmTitle; self.soundFile = soundFile
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: alarmID) else { return .result() }
        let completedAt = UserDefaults.standard.object(forKey: FollowUpAlarm.completionKey(for: id)) as? Date
        guard FollowUpAlarm.shouldRingAgain(completedAt: completedAt) else { return .result() }
        // Opening the app by any route resumes this alarm's missions.
        UserDefaults.standard.set(alarmID, forKey: "pendingQuizAlarmID")
        try await AlarmScheduler.scheduleFollowUp(alarmID: id, title: alarmTitle, soundFile: soundFile,
                                                  after: FollowUpAlarm.ringAgainDelay)
        return .result()
    }
}
