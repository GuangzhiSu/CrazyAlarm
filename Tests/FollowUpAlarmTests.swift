import Foundation
import XCTest
@testable import CrazyAlarmCore

final class FollowUpAlarmTests: XCTestCase {
    func testFollowUpIDIsDistinctAndReversible() {
        for _ in 0..<50 {
            let id = UUID()
            let followUp = FollowUpAlarm.id(for: id)
            XCTAssertNotEqual(followUp, id)
            XCTAssertEqual(FollowUpAlarm.id(for: followUp), id)
        }
    }

    func testOwnerResolvesOriginalAndFollowUpIDs() {
        let first = AlarmRecord(), second = AlarmRecord()
        let alarms = [first, second]
        XCTAssertEqual(FollowUpAlarm.owner(of: first.id, in: alarms)?.id, first.id)
        XCTAssertEqual(FollowUpAlarm.owner(of: FollowUpAlarm.id(for: second.id), in: alarms)?.id, second.id)
        XCTAssertNil(FollowUpAlarm.owner(of: UUID(), in: alarms))
    }

    func testStopRightAfterCompletionDoesNotRingAgain() {
        let now = Date()
        XCTAssertTrue(FollowUpAlarm.shouldRingAgain(completedAt: nil, now: now))
        XCTAssertFalse(FollowUpAlarm.shouldRingAgain(completedAt: now.addingTimeInterval(-5), now: now))
        XCTAssertTrue(FollowUpAlarm.shouldRingAgain(completedAt: now.addingTimeInterval(-86_400), now: now))
    }
}
