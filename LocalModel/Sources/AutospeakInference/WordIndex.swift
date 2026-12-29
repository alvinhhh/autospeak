// Only model tokens belong here. The caller keeps fragments and matches
// for the duration of a single draft completion.
struct WordIndex {
    static let maximumLength = 32

    // The initial letter and optional space identify the bucket. Store the
    // remaining ASCII letters as a length followed by bytes, in token order.
    private struct Initial {
        let slot: Int
        let length: Int

        init?<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
            guard bytes.count <= maximumLength else { return nil }
            let space = bytes.first == 32
            let letters = bytes.dropFirst(space ? 1 : 0)
            guard let first = letters.first, letters.allSatisfy({ (97...122).contains($0 | 32) }) else { return nil }
            // The high bit distinguishes a leading space from a bare ASCII letter.
            slot = Int(first) + (space ? 128 : 0)
            length = space ? 2 : 1
        }
    }

    private struct Bucket {
        var tokens = [Int32]()
        var bytes = [UInt8]()

        mutating func append(_ id: Int32, suffix: UnsafeRawBufferPointer.SubSequence) {
            tokens.append(id)
            bytes.append(UInt8(suffix.count))
            bytes.append(contentsOf: suffix)
        }
    }

    // A short prefix can have thousands of matches. Iterate over the
    // byte ranges without allocating a result array for every keystroke.
    fileprivate struct Matches: IteratorProtocol, Sequence {
        let tokens: [Int32]
        let bytes: [UInt8]
        let prefix: [UInt8]
        private(set) var index = 0
        private(set) var offset = 0

        mutating func next() -> (id: Int32, ending: Range<Int>)? {
            while index < tokens.count {
                let id = tokens[index]
                index += 1
                let start = offset + 1
                offset = start + Int(bytes[offset])
                guard offset - start >= prefix.count else { continue }
                var i = 0
                while i < prefix.count, bytes[start + i] == prefix[i] { i += 1 }
                if i == prefix.count { return (id, (start + i)..<offset) }
            }
            return nil
        }
    }

    struct Choices {
        let fragment: String
        fileprivate let matches: Matches

        // Match the sampler's original tie order. Only the winning token
        // needs a String, even for a single-letter fragment.
        func best(score: (Int32) -> Float) -> (id: Int32, piece: String)? {
            var candidates = matches
            guard var choice = candidates.next() else { return nil }
            var highest = score(choice.id)
            while let match = candidates.next() {
                let value = score(match.id)
                if value > highest {
                    choice = match
                    highest = value
                }
            }
            return (choice.id, fragment + String(decoding: matches.bytes[choice.ending], as: UTF8.self))
        }
    }

    private var buckets = [Bucket](repeating: Bucket(), count: 256)

    static func fragment(in draft: String) -> String? {
        let fragment = draft[(draft.lastIndex(of: " ") ?? draft.startIndex)...]
        guard Initial(fragment.utf8) != nil else { return nil }
        return String(fragment)
    }

    mutating func append(_ id: Int32, bytes: UnsafeRawBufferPointer) {
        guard let initial = Initial(bytes) else { return }
        buckets[initial.slot].append(id, suffix: bytes.dropFirst(initial.length))
    }

    func choices(for fragment: String) -> Choices? {
        guard let initial = Initial(fragment.utf8) else { return nil }
        let bucket = buckets[initial.slot]
        guard !bucket.tokens.isEmpty else { return nil }
        let prefix = Array(fragment.utf8.dropFirst(initial.length))
        let matches = Matches(tokens: bucket.tokens, bytes: bucket.bytes, prefix: prefix)
        // An exact match stays eligible only if a longer word also fits.
        guard matches.contains(where: { !$0.ending.isEmpty }) else { return nil }
        return Choices(fragment: fragment, matches: matches)
    }
}
