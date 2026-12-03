import Foundation

public struct FolderUsage: Sendable {
    public private(set) var bytes: Int64 = 0
    public private(set) var itemsScanned: Int = 0
    public private(set) var regularFiles: Int = 0
    public private(set) var skippedItems: Int = 0

    public init() {}

    public mutating func recordItem() {
        itemsScanned += 1
    }

    public mutating func recordFile(bytes size: Int64?) {
        recordItem()
        regularFiles += 1
        guard let size, size >= 0 else {
            skippedItems += 1
            return
        }
        let (total, overflow) = bytes.addingReportingOverflow(size)
        guard !overflow else {
            skippedItems += 1
            return
        }
        bytes = total
    }

    public mutating func recordSkippedItem() {
        recordItem()
        skippedItems += 1
    }
}
