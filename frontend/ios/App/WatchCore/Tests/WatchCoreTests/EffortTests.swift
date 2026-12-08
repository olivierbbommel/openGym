import XCTest
@testable import WatchCore

/// The effort a workout is saved to Apple Fitness with, from its sets' RPE or reps in reserve.
final class EffortTests: XCTestCase {
    func workout(_ sets: [SetRow]) -> ActiveWorkout {
        ActiveWorkout(id: "w", name: "Push", unit: "kg", cur: 0, restSec: 90, rest: nil,
                      entries: [Entry(id: "0025", name: "Bench Press", mode: "reps", restSec: nil, last: nil, sets: sets)])
    }

    func set(done: Bool = true, warmup: Bool = false, rir: Double? = nil, rpe: Double? = nil) -> SetRow {
        var s = SetRow(w: 60, r: 8, sec: nil, done: done, warmup: warmup, at: 1)
        s.rir = rir; s.rpe = rpe
        return s
    }

    func testNoRatedSetNoEffort() {
        XCTAssertNil(SessionCore.effort(workout([set(), set()])))
    }

    func testMeanOfDoneWorkSetsOnly() {
        // RPE 8 and 9 count; the warm-up and the set not done do not.
        let w = workout([set(rpe: 8), set(rpe: 9), set(warmup: true, rpe: 5), set(done: false, rpe: 6)])
        XCTAssertEqual(SessionCore.effort(w), 9)   // 8.5 rounds up
    }

    func testRepsInReserveIsTenMinusIt() {
        XCTAssertEqual(SessionCore.effort(workout([set(rir: 2), set(rir: 2)])), 8)
        XCTAssertEqual(SessionCore.effort(workout([set(rir: 10)])), 1)   // never below 1
    }
}
