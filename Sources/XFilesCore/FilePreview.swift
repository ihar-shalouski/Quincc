import Foundation

public enum PreviewProblem: LocalizedError {
    case tooLarge, notRegularFile, readFailed

    public var errorDescription: String? {
        switch self {
        case .tooLarge: return Localization.text("preview.tooLarge", FilePreview.maximumBytes / 1024)
        case .notRegularFile: return Localization.text("preview.notRegularFile")
        case .readFailed: return Localization.text("preview.readFailed")
        }
    }
}

public struct FilePreview: Sendable {
    public static let maximumBytes = 64 * 1024

    public enum Mode: Sendable {
        case text, hex
    }

    public let mode: Mode
    public let display: String
    public let byteCount: Int

    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw PreviewProblem.tooLarge }
        byteCount = data.count
        if let text = Self.decodeText(data) {
            mode = .text
            display = text
        } else {
            mode = .hex
            display = Self.hexDump(data)
        }
    }

    /// Reads one extra byte to detect files with no reliable size or files
    /// that grow after the metadata check.
    public static func read(
        declaredSize: Int64?, cancellation: Cancellation,
        next: (UnsafeMutableRawBufferPointer) throws -> Int
    ) throws -> Data {
        try cancellation.check()
        if let declaredSize, declaredSize > Int64(maximumBytes) { throw PreviewProblem.tooLarge }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8 * 1024)
        while true {
            try cancellation.check()
            let requested = min(buffer.count, maximumBytes + 1 - result.count)
            let count = try buffer.withUnsafeMutableBytes {
                try next(UnsafeMutableRawBufferPointer(rebasing: $0.prefix(requested)))
            }
            try cancellation.check()
            guard (0...requested).contains(count) else { throw PreviewProblem.readFailed }
            if count == 0 { return result }
            if result.count + count > maximumBytes { throw PreviewProblem.tooLarge }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func decodeText(_ data: Data) -> String? {
        let markers: [([UInt8], String.Encoding)] = [
            ([0xFF, 0xFE, 0, 0], .utf32LittleEndian), ([0, 0, 0xFE, 0xFF], .utf32BigEndian),
            ([0xEF, 0xBB, 0xBF], .utf8),
            ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian)
        ]
        for (marker, encoding) in markers where data.starts(with: marker) {
            return printable(String(data: data.dropFirst(marker.count), encoding: encoding))
        }
        if let utf8 = printable(String(data: data, encoding: .utf8)) { return utf8 }

        // UTF-16 without a BOM is only inferred if there is a clear,
        // consistent zero-byte lane in a sample of ASCII-range code units.
        guard data.count >= 4, data.count.isMultiple(of: 2) else { return nil }
        let sample = Array(data.prefix(512))
        var evenZeros = 0
        var oddZeros = 0
        for index in stride(from: 0, to: sample.count, by: 2) {
            if sample[index] == 0 { evenZeros += 1 }
            if sample[index + 1] == 0 { oddZeros += 1 }
        }
        let pairs = sample.count / 2
        guard min(evenZeros, oddZeros) == 0, max(evenZeros, oddZeros) * 4 >= pairs * 3 else { return nil }
        let encoding: String.Encoding = oddZeros > evenZeros ? .utf16LittleEndian : .utf16BigEndian
        return printable(String(data: data, encoding: encoding))
    }

    private static func printable(_ candidate: String?) -> String? {
        guard let candidate, candidate.unicodeScalars.allSatisfy({ scalar in
            switch scalar.value {
            case 9, 10, 12, 13: return true
            case 0..<32, 127...159: return false
            default: return true
            }
        }) else { return nil }
        return candidate
    }

    private static func hexDump(_ data: Data) -> String {
        let input = Array(data)
        let digits = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(((input.count + 15) / 16) * 80)
        for offset in stride(from: 0, to: input.count, by: 16) {
            for shift in stride(from: 28, through: 0, by: -4) {
                output.append(digits[(offset >> shift) & 15])
            }
            output.append(contentsOf: [32, 32])
            let row = input[offset..<min(offset + 16, input.count)]
            for index in 0..<16 {
                if index == 8 { output.append(32) }
                if index < row.count {
                    let byte = row[offset + index]
                    output.append(digits[Int(byte >> 4)])
                    output.append(digits[Int(byte & 15)])
                } else {
                    output.append(contentsOf: [32, 32])
                }
                output.append(32)
            }
            output.append(contentsOf: [32, 124])
            for byte in row { output.append((32...126).contains(byte) ? byte : 46) }
            output.append(contentsOf: [124, 10])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
