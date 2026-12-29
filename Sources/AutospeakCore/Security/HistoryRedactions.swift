import CryptoKit
import Darwin
import Foundation

/// Reuse privacy checks only for independent sections of the last large
/// page. The cache contains fingerprints and relative UTF-16 ranges only.
struct HistoryRedactions {
    private var sections: [SHA256.Digest: [NSRange]] = [:]

    mutating func sensitiveRanges(in rows: [String], using scan: (String) -> [NSRange]) -> [NSRange] {
        guard rows.count > 1, rows.count <= ConversationHistory.rowLimit + 1,
              rows.reduce(0, { $0 + $1.utf8.count }) >= 64 * 1024,
              !rows.contains(where: Self.possibleKeyHeader) else {
            sections = [:]
            return scan(rows.joined(separator: "\n"))
        }

        var updated: [SHA256.Digest: [NSRange]] = [:]
        var remaining = 2_048
        var result: [NSRange] = []
        var start = 0, offset = 0
        for end in 1...rows.count where end == rows.count || Self.canSeparate(rows[end - 1], rows[end]) {
            if start == 0 && end == rows.count {
                sections = [:]
                return scan(rows.joined(separator: "\n"))
            }
            var text = end == start + 1 ? rows[start] : rows[start..<end].joined(separator: "\n")
            let digest = text.withUTF8 { bytes in
                var hash = SHA256()
                hash.update(bufferPointer: UnsafeRawBufferPointer(bytes))
                return hash.finalize()
            }
            let ranges = updated[digest] ?? sections[digest] ?? scan(text)
            if ranges.count <= remaining, updated[digest] == nil {
                updated[digest] = ranges
                remaining -= ranges.count
            }
            for range in ranges {
                result.append(NSRange(location: offset + range.location, length: range.length))
            }
            offset += text.utf16.count + 1
            start = end
        }
        sections = updated
        return result
    }

    // A PEM block can consume the entire rest of a page. Its five opening
    // hyphens must occur in one row, even with invisible characters between.
    private static func possibleKeyHeader(_ row: String) -> Bool {
        var row = row
        return row.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            var offset = 0
            for _ in 0..<5 {
                guard offset < bytes.count,
                      let match = memchr(base + offset, 45, bytes.count - offset) else { return false }
                offset = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(match)) + 1
            }
            return true
        }
    }

    // Keep in sync with PrivacyGuard's multiline rules. These adjacent
    // ASCII bytes survive invisible removal. Don't trim or skip empty rows.
    private static func canSeparate(_ previous: String, _ next: String) -> Bool {
        switch previous.utf8.last {
        case 33, 44, 46, 59, 63: // ! , . ; ? cannot introduce a multiline value
            return true
        case .some(48...57):
            // After a digit, a phone number can continue with digits or
            // parentheses. A reversed code can continue with "is".
            guard let byte = next.utf8.first, (97...122).contains(byte | 32) else { return false }
            if byte | 32 != 105 { return true }
            guard let second = next.utf8.dropFirst().first else { return false }
            return second | 32 == 110 // "in", never "is"
        default: return false
        }
    }
}
