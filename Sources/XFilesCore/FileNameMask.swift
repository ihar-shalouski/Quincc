import Foundation

public struct FileNameMask: Sendable {
    private let text: String
    private let wildcard: [Character]?
    private let wholeName: Bool

    public init(_ text: String, wholeName: Bool = false) {
        self.text = text
        self.wholeName = wholeName
        wildcard = text.contains("*") || text.contains("?")
            ? Array(text.lowercased()) : nil
    }

    public func matches(_ name: String) -> Bool {
        guard let wildcard else {
            if wholeName { return name.compare(text, options: .caseInsensitive) == .orderedSame }
            return text.isEmpty || name.range(of: text, options: .caseInsensitive) != nil
        }

        let name = Array(name.lowercased())
        var character = 0
        var token = 0
        var lastStar: Int?
        var consumedByStar = 0
        while character < name.count {
            if token < wildcard.count, wildcard[token] == "*" {
                lastStar = token
                consumedByStar = character
                token += 1
            } else if token < wildcard.count, wildcard[token] == "?" || wildcard[token] == name[character] {
                character += 1
                token += 1
            } else if let lastStar {
                // Extend the last star by one character and retry the suffix.
                consumedByStar += 1
                character = consumedByStar
                token = lastStar + 1
            } else {
                return false
            }
        }
        return wildcard[token...].allSatisfy { $0 == "*" }
    }
}
