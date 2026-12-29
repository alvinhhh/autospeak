import AutospeakCore
import Darwin
import Dispatch
import Foundation

private struct Fixture {
    let text: String
    let redacted: String
    let ranges: [NSRange]
}

// Record expected offsets as the message is assembled.
private struct FixtureBuilder {
    private var text = ""
    private var redacted = ""
    private var ranges: [NSRange] = []
    private var utf16Count = 0

    init() {
        text.reserveCapacity(8_192)
        redacted.reserveCapacity(8_192)
    }

    mutating func plain(_ value: String) {
        text += value
        redacted += value
        utf16Count += value.utf16.count
    }

    mutating func sensitive(_ value: String) {
        let length = value.utf16.count
        ranges.append(NSRange(location: utf16Count, length: length))
        text += value
        redacted += "[REDACTED]"
        utf16Count += length
    }

    mutating func padMultilingual(toByteCount bytes: Int, hiddenScalars: Bool) {
        let remaining = bytes - text.utf8.count
        guard remaining >= 0 else { exit(2) }
        plain(multilingualPadding(bytes: remaining, hiddenScalars: hiddenScalars))
    }

    mutating func finish(bytes: Int) -> Fixture {
        let remaining = bytes - text.utf8.count
        // This also bounds the fixture corpus if its templates are extended.
        guard remaining >= 0, remaining <= padding.utf8.count else { exit(2) }
        plain(String(padding.prefix(remaining)))
        return Fixture(text: text, redacted: redacted, ranges: ranges)
    }
}

private let padding: String = {
    let paragraph = "Mira: The community garden has new cedar benches, and the volunteers plan to water the herbs after lunch. Rowan asked whether the blue picnic blanket can stay in the shed; the spare lantern belongs beside the canvas bags. The group will meet near the fountain when the afternoon shade reaches the path.\n"
    return String(repeating: paragraph, count: 28)
}()

private func letters(_ index: Int) -> String {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
    return String([alphabet[(index / 676) % 26], alphabet[(index / 26) % 26], alphabet[index % 26]])
}

private func groupedDigits(_ number: Int, variant: Int) -> String {
    let digits = Array(String(number)).map(String.init)
    guard digits.count == 6 else { exit(2) }
    switch variant % 8 {
    case 0: return digits.joined()
    case 1: return digits.joined(separator: " ")
    case 2: return digits[0...2].joined() + "-" + digits[3...5].joined()
    case 3: return digits[0...1].joined() + "." + digits[2...3].joined() + "." + digits[4...5].joined()
    case 4: return digits[0...1].joined() + " - " + digits[2...3].joined() + " - " + digits[4...5].joined()
    case 5: return digits[0...1].joined() + "\t" + digits[2...3].joined() + "\t" + digits[4...5].joined()
    case 6: return digits[0...2].joined() + " . " + digits[3...5].joined()
    default: return digits.joined(separator: "-")
    }
}

private func forwardCode(_ index: Int) -> String {
    let leads = [
        "Verification code: ", "security code =\t", "login code is ", "one-time code: ",
        "2FA code # ", "OTP:\n", "auth code - ", "passcode:\t"
    ]
    return leads[index % leads.count] + groupedDigits(200_000 + index * 73, variant: index)
}

private func reverseCode(_ index: Int) -> String {
    let labels = [
        "verification code", "login code", "SECURITY code", "one-time password",
        "2FA code", "OTP", "auth passcode", "pin code"
    ]
    let joins = [" is your ", "\tis your\t", " IS your ", " is\nyour "]
    return groupedDigits(800_000 + index * 97, variant: index / 8)
        + joins[(index / 4) % joins.count] + labels[(index / 8) % labels.count]
}

private func assignment(_ index: Int) -> String {
    let suffix = letters(index)
    switch index % 8 {
    case 0: return "password: \"fictional cedar \(suffix)\""
    case 1: return "api_key = 'fictional_api_value_\(suffix)'"
    case 2: return "access-token is \"fictional-access-\(suffix)\""
    case 3: return "private key => 'fictional key \(suffix)'"
    case 4: return "SECRET -> \"fictional amber \(suffix)\""
    case 5: return "pwd # 'fictional lantern \(suffix)'"
    case 6: return "passwd :\t\"fictional-river-\(suffix)\""
    default: return "api key is = 'fictional_sample_\(suffix)'"
    }
}

private func sparseFixture(_ index: Int) -> Fixture {
    let suffix = letters(index)
    var builder = FixtureBuilder()
    builder.plain("Mira: Fictional garden exercise \(suffix).\n")
    var fragments = [
        forwardCode(index),
        "cedar.\(suffix)@example.invalid",
        assignment(index),
        reverseCode(index)
    ]
    if index % 2 == 0 { fragments.append("rowan+\(suffix)@example.invalid") }
    if (index / 2) % 2 == 0 { fragments.append(assignment(index + 517)) }
    for (offset, fragment) in fragments.enumerated() {
        let gap = 960 + (index * 17 + offset * 31) % 160
        builder.plain(String(padding.prefix(gap)))
        builder.plain("\nRowan: (")
        builder.sensitive(fragment)
        builder.plain(" ); kept only for the fictional exercise.\n")
    }
    return builder.finish(bytes: 8_192)
}

private func asciiFixture(_ index: Int) -> Fixture {
    var builder = FixtureBuilder()
    builder.plain("Rowan: Garden note \(letters(index)); please bring the green canvas bag.\n")
    return builder.finish(bytes: 8_192)
}

private func unicodeFixture(_ index: Int) -> Fixture {
    var builder = FixtureBuilder()
    // Surrogate pairs, decomposed accents and emoji precede the ranges. An
    // invisible marker outside the matches must survive redaction verbatim.
    builder.plain("美咲: Café, cafe\u{0301}, 庭園, مرحبا, 🌿 and 🧑🏽‍🔬. \u{2060} A fictional garden note \(letters(index)).\n")
    let fragments = [
        "veri\u{200B}fication code:\t12\u{2060}3\u{2011}45\u{200C}6",
        "٦٥٤\u{200B}٣٢١ is your lo\u{2060}gin code",
        "birch.\(letters(index))\u{200B}@exam\u{2060}ple.invalid",
        "api\u{200B}_key = \"fictional \u{2060}cedar \(letters(index))\"",
        "one\u{2011}time code：\t４２６８"
    ]
    for (offset, fragment) in fragments.enumerated() {
        builder.plain(String(padding.prefix(150 + (index + offset * 7) % 40)))
        builder.plain("\n美咲 🌱: (")
        builder.sensitive(fragment)
        builder.plain("); the next line discusses flowers.\n")
    }
    return builder.finish(bytes: 2_048)
}

private func multilingualPadding(bytes: Int, hiddenScalars: Bool) -> String {
    let marker = hiddenScalars ? "\u{2060}" : ""
    // These emoji contain neither joiners nor presentation selectors, so the
    // visible variant has no hidden scalars anywhere in its background.
    let paragraph = "美咲: 庭園のベンチで花を眺めます。 ليلى: الحديقة هادئة قرب النافورة. Νεφέλη: Τα φύλλα είναι πράσινα. Mira: Café, cafe\u{0301}\(marker), 🌿 and 🧑🏽 beside the fictional cedar bench.\n"
    let paragraphBytes = paragraph.utf8.count
    var value = String(repeating: paragraph, count: bytes / paragraphBytes)
    var remaining = bytes % paragraphBytes
    // Preserve complete grapheme clusters while filling an exact byte budget.
    for character in paragraph {
        let width = character.utf8.count
        guard width <= remaining else { break }
        value.append(character)
        remaining -= width
    }
    value += String(repeating: " ", count: remaining)
    return value
}

private func multilingualFixture(_ index: Int, hiddenScalars: Bool, sparseSecrets: Bool) -> Fixture {
    let suffix = letters(index)
    let split = hiddenScalars ? "\u{200B}" : ""
    let join = hiddenScalars ? "\u{2060}" : ""
    let fragments = sparseSecrets ? [
        "veri\(split)fication code:\t" + groupedDigits(200_000 + index * 73, variant: index),
        "٦٥٤\(split)٣٢١ is your lo\(join)gin code",
        "birch.\(suffix)\(split)@exam\(join)ple.invalid",
        "api\(split)_key = \"fictional \(join)café 庭園 \(suffix)\""
    ] : [
        "The fi\(split)ctional cedar leaves are green, \(suffix).",
        "庭園の花と lo\(join)tus leaves near the fountain.",
        "Bi\(split)rch branches beside the canvas bag, \(suffix).",
        "A pa\(split)per lantern, \(join)café notes and 庭園 sketches."
    ]
    var builder = FixtureBuilder()
    builder.plain("美咲 🌿: Fictional garden exercise \(suffix).\n")
    for (offset, fragment) in fragments.enumerated() {
        // All four variants share byte size, placement and multilingual
        // background; only the hidden scalars and prop fragments differ.
        builder.padMultilingual(toByteCount: 1_024 + offset * 1_792, hiddenScalars: hiddenScalars)
        builder.plain("\n美咲 🌱: (")
        if sparseSecrets {
            builder.sensitive(fragment)
        } else {
            builder.plain(fragment)
        }
        builder.plain("); return the fictional props after rehearsal.\n")
    }
    builder.padMultilingual(toByteCount: 8_192, hiddenScalars: hiddenScalars)
    return builder.finish(bytes: 8_192)
}

private struct Usage {
    let cpuMS: Double
    let footprintBytes: UInt64

    init() {
        var value = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { exit(2) }
        cpuMS = WorkerUsage.cpuMS(value)
        footprintBytes = value.ri_phys_footprint
    }
}

private struct Measurement {
    let milliseconds: Double
    let matched: Int
    let rangeMismatch: Bool
    let textMismatch: Bool
    let booleanMismatch: Bool
}

private func measure(_ fixture: Fixture, privacy: PrivacyGuard) -> Measurement {
    let start = DispatchTime.now().uptimeNanoseconds
    let ranges = privacy.sensitiveRanges(in: fixture.text)
    let contains = privacy.containsSensitivePatterns(in: fixture.text)
    let redacted = privacy.redactSensitivePatterns(in: fixture.text)
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    return Measurement(
        milliseconds: Double(elapsed) / 1_000_000,
        matched: ranges.count,
        rangeMismatch: ranges != fixture.ranges,
        textMismatch: !redacted.utf8.elementsEqual(fixture.redacted.utf8),
        booleanMismatch: contains != !fixture.ranges.isEmpty || contains != !ranges.isEmpty
    )
}

private func runScenario(_ scenario: String, count: Int, makeFixture: (Int) -> Fixture) -> Bool {
    let fixtures = (0..<count).map(makeFixture)
    let privacy = PrivacyGuard()
    let warmupCount = min(4, fixtures.count)
    for fixture in fixtures.prefix(warmupCount) {
        autoreleasepool { _ = measure(fixture, privacy: privacy) }
    }

    var times: [Double] = []
    times.reserveCapacity(count)
    var matched = 0
    var rangeMismatches = 0
    var textMismatches = 0
    var booleanMismatches = 0
    let start = Usage()
    for fixture in fixtures {
        let result = autoreleasepool { measure(fixture, privacy: privacy) }
        times.append(result.milliseconds)
        matched += result.matched
        if result.rangeMismatch { rangeMismatches += 1 }
        if result.textMismatch { textMismatches += 1 }
        if result.booleanMismatch { booleanMismatches += 1 }
    }
    let end = Usage()
    times.sort()
    let passed = rangeMismatches == 0 && textMismatches == 0 && booleanMismatches == 0
    // Each latency sample covers one call to each of the three public APIs.
    // CPU includes the correctness comparisons; corpus creation is excluded.
    let stats: [String: Any] = [
        "scenario": "redaction/" + scenario,
        "inputs": count,
        "bytes": fixtures.reduce(0) { $0 + $1.text.utf8.count },
        "apiCallsPerInput": 3,
        "warmupInputs": warmupCount,
        "expected": fixtures.reduce(0) { $0 + $1.ranges.count },
        "matched": matched,
        "ms50": (times[(count - 1) / 2] + times[count / 2]) / 2,
        "ms95": times[(count * 95 - 1) / 100],
        "cpuMS": end.cpuMS - start.cpuMS,
        "footprintBytes": end.footprintBytes,
        "footprintStartBytes": start.footprintBytes,
        "rangeMismatches": rangeMismatches,
        "textMismatches": textMismatches,
        "booleanMismatches": booleanMismatches,
        "networkRequests": 0,
        "passed": passed
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]),
          let line = String(data: data, encoding: .utf8) else { exit(2) }
    print(line)
    return passed
}

@main
private enum RedactionBenchmark {
    static func main() {
        guard CommandLine.arguments.dropFirst().allSatisfy({ $0 == "--check" }) else { exit(2) }
        var passed = true
        passed = autoreleasepool {
            runScenario("sparse-access-codes", count: 512, makeFixture: sparseFixture)
        } && passed
        passed = autoreleasepool {
            runScenario("ordinary-ascii", count: 512, makeFixture: asciiFixture)
        } && passed
        passed = autoreleasepool {
            runScenario("unicode-invisible", count: 64, makeFixture: unicodeFixture)
        } && passed
        passed = autoreleasepool {
            runScenario("ordinary-multilingual", count: 32) {
                multilingualFixture($0, hiddenScalars: false, sparseSecrets: false)
            }
        } && passed
        passed = autoreleasepool {
            runScenario("ordinary-multilingual-invisible", count: 32) {
                multilingualFixture($0, hiddenScalars: true, sparseSecrets: false)
            }
        } && passed
        passed = autoreleasepool {
            runScenario("sparse-multilingual", count: 32) {
                multilingualFixture($0, hiddenScalars: false, sparseSecrets: true)
            }
        } && passed
        passed = autoreleasepool {
            runScenario("sparse-multilingual-invisible", count: 32) {
                multilingualFixture($0, hiddenScalars: true, sparseSecrets: true)
            }
        } && passed
        if CommandLine.arguments.contains("--check") && !passed { exit(1) }
    }
}
