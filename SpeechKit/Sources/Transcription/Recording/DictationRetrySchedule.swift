public enum DictationRetrySchedule {
    public static let delays: [Duration] = [.seconds(10), .seconds(30), .seconds(60), .seconds(300), .seconds(600)]

    public static func delay(afterFailures failures: Int) -> Duration? {
        guard failures >= 1, failures <= delays.count else { return nil }
        return delays[failures - 1]
    }
}
