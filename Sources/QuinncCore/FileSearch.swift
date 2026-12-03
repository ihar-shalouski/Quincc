public struct FileSearchReport: Sendable {
    public let skipped: Int
    public let limitReached: Bool

    public init(skipped: Int = 0, limitReached: Bool = false) {
        self.skipped = skipped
        self.limitReached = limitReached
    }
}
