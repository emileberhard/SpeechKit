import Testing
import SpeechKit

struct DictationRetryScheduleTests {
    @Test func retriesFiveTimesWithGrowingDelaysThenGivesUp() {
        let delays = (1...6).map { DictationRetrySchedule.delay(afterFailures: $0) }
        #expect(delays == [.seconds(10), .seconds(30), .seconds(60), .seconds(300), .seconds(600), nil])
        #expect(DictationRetrySchedule.delay(afterFailures: 0) == nil)
    }
}
