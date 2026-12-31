import XCTest
@testable import AutospeakCore
@testable import AutospeakApp

final class DiscordNicknameTests: XCTestCase {
  func testTypingDoesNotChangeSavedNamesAndAddKeepsTheWholeNickname() {
    var preferences = ConversationPreferences()
    preferences.discordDisplayNames = ["Existing, Nickname", "Robin"]
    let saved = preferences.discordDisplayNames
    var entry = DiscordNicknameEntry()
    for partial in ["P", "Parker", "Parker,", "Parker,  Robin"] {
      entry.text = partial
      XCTAssertNil(entry.issue(in: preferences))
      XCTAssertEqual(preferences.discordDisplayNames, saved)
    }
    XCTAssertTrue(entry.add(to: &preferences))
    XCTAssertEqual(preferences.discordDisplayNames, saved + ["Parker,  Robin"])
    XCTAssertEqual(entry.text, "")
    XCTAssertFalse(entry.attemptedAdd)
  }

  func testValidationRejectsInvalidEntriesWithoutChangingOrTruncatingThem() {
    let invalid: [(String, DiscordNicknameEntry.Issue)] = [
      ("", .empty),
      (" \t", .empty),
      (" Robin", .surroundingWhitespace),
      ("Robin ", .surroundingWhitespace),
      ("Robin\nParker", .controlCharacters),
      ("Robin\tParker", .controlCharacters),
      ("Robin\u{0000}Parker", .controlCharacters),
      ("Robin\u{2028}Parker", .controlCharacters),
      (String(repeating: "a", count: 81), .tooLong),
      ("Robin", .duplicate)
    ]
    for (text, issue) in invalid {
      var preferences = ConversationPreferences()
      preferences.discordDisplayNames = ["Robin", "Existing, Name"]
      let saved = preferences.discordDisplayNames
      var entry = DiscordNicknameEntry()
      entry.text = text
      XCTAssertEqual(entry.issue(in: preferences), issue)
      XCTAssertFalse(entry.add(to: &preferences))
      XCTAssertEqual(preferences.discordDisplayNames, saved)
      XCTAssertEqual(entry.text, text)
      XCTAssertTrue(entry.attemptedAdd)
    }
  }

  func testExactCaseAndInteriorSpacingRemainDistinct() {
    var preferences = ConversationPreferences()
    preferences.discordDisplayNames = ["Robin", "Parker, Robin"]
    for text in ["robin", "Parker,  Robin"] {
      var entry = DiscordNicknameEntry()
      entry.text = text
      XCTAssertTrue(entry.add(to: &preferences))
    }
    XCTAssertEqual(preferences.discordDisplayNames, ["Robin", "Parker, Robin", "robin", "Parker,  Robin"])
  }

  func testEightyCharacterNamesIncludeUnicodeCharacters() {
    for text in [String(repeating: "a", count: 80), String(repeating: "👩🏽‍💻", count: 80)] {
      var preferences = ConversationPreferences()
      var entry = DiscordNicknameEntry()
      entry.text = text
      XCTAssertTrue(entry.add(to: &preferences))
      XCTAssertEqual(preferences.discordDisplayNames, [text])
    }
  }

  func testTwentiethNameIsAddedAndTwentyFirstStaysInTheDraft() {
    var preferences = ConversationPreferences()
    preferences.discordDisplayNames = (1...19).map { "Nickname \($0)" }
    var entry = DiscordNicknameEntry()
    entry.text = "Twentieth, Nickname"
    XCTAssertTrue(entry.add(to: &preferences))
    let full = preferences.discordDisplayNames
    entry.text = "Twenty-first"
    XCTAssertEqual(entry.issue(in: preferences), .limitReached)
    XCTAssertFalse(entry.add(to: &preferences))
    XCTAssertEqual(preferences.discordDisplayNames, full)
    XCTAssertEqual(entry.text, "Twenty-first")
    preferences.discordDisplayNames.remove(at: 7)
    XCTAssertTrue(entry.add(to: &preferences))
    XCTAssertEqual(preferences.discordDisplayNames, Array(full.prefix(7)) + Array(full.suffix(12)) + ["Twenty-first"])
    XCTAssertEqual(preferences.discordDisplayNames.count, 20)
  }

  func testExistingNamesAreNotReinterpretedOrNormalizedWhenAdding() {
    var preferences = ConversationPreferences()
    preferences.discordDisplayNames = ["Parker, Robin", "Robin", "Robin", " Legacy name ", String(repeating: "x", count: 81)]
    let saved = preferences.discordDisplayNames
    var entry = DiscordNicknameEntry()
    XCTAssertEqual(preferences.discordDisplayNames, saved)
    entry.text = "New Nickname"
    XCTAssertTrue(entry.add(to: &preferences))
    XCTAssertEqual(Array(preferences.discordDisplayNames.dropLast()), saved)
  }

  func testAddedCommaNicknameMatchesOnlyTheWholeSavedName() {
    var preferences = ConversationPreferences()
    var entry = DiscordNicknameEntry()
    entry.text = "Parker, Robin"
    XCTAssertTrue(entry.add(to: &preferences))
    XCTAssertEqual(ConversationReader.discordAuthor("Parker, Robin", profile: "Profile", settings: preferences), .me)
    for other in ["Parker", "Robin", "parker, robin", "Parker,  Robin"] {
      XCTAssertEqual(ConversationReader.discordAuthor(other, profile: "Profile", settings: preferences), .participant(other))
    }
  }

  func testChannelLinkSavesOnlyTheServerAndKeepsLegacyAliases() throws {
    let server = "123456789012345678"
    let channel = "987654321098765432"
    let message = "222222222222222222"
    var settings = ConversationPreferences()
    settings.discordDisplayNames = ["Robin"]
    let old = try JSONEncoder().encode(settings)
    XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("serverNames"))
    let legacy = try JSONDecoder().decode(ConversationPreferences.self, from: old)
    XCTAssertTrue(legacy.discordServerNames.isEmpty)
    var entry = DiscordNicknameEntry()
    entry.text = "Parker, Sky"
    entry.server = "https://discord.com/channels/\(server)/\(channel)/\(message)?ref=example"
    XCTAssertTrue(entry.add(to: &settings))
    XCTAssertEqual(entry.server, server)
    let bytes = try JSONEncoder().encode(settings)
    let saved = String(decoding: bytes, as: UTF8.self)
    for value in [channel, message, "discord.com", "example"] { XCTAssertFalse(saved.contains(value)) }
    XCTAssertEqual(try JSONDecoder().decode(ConversationPreferences.self, from: bytes), settings)
    XCTAssertEqual(settings.discordDisplayNames, ["Robin"])
    XCTAssertEqual(settings.discordServerNames, [server: ["Parker, Sky"]])
    XCTAssertNotEqual(settings, legacy)
    DiscordNicknameEntry.remove("stale", at: 0, server: server, from: &settings)
    XCTAssertEqual(settings.discordServerNames, [server: ["Parker, Sky"]])
    DiscordNicknameEntry.remove("Parker, Sky", at: 0, server: server, from: &settings)
    XCTAssertEqual(settings, legacy)
  }

  func testAddingAnotherNicknameKeepsTheSameServerUntilCleared() {
    let server = "123456789012345678"
    var settings = ConversationPreferences()
    var entry = DiscordNicknameEntry()
    entry.server = "https://discord.com/channels/\(server)/987654321098765432"
    for name in ["Sky", "Robin"] {
      entry.text = name
      XCTAssertTrue(entry.add(to: &settings))
      XCTAssertEqual(entry.server, server)
      XCTAssertEqual(entry.text, "")
      XCTAssertFalse(entry.attemptedAdd)
    }
    XCTAssertEqual(settings.discordServerNames, [server: ["Sky", "Robin"]])
    XCTAssertTrue(settings.discordDisplayNames.isEmpty)
    entry.server = ""
    entry.text = "Parker"
    XCTAssertTrue(entry.add(to: &settings))
    XCTAssertEqual(settings.discordDisplayNames, ["Parker"])
  }

  func testOnlyValidServerLinksAndIDsCanLimitANickname() {
    let server = "123456789012345678"
    let channel = "987654321098765432"
    let path = "channels/\(server)/\(channel)"
    for value in [server, " \(server) ", "https://discord.com/\(path)", "https://ptb.discord.com/\(path)/",
                  "https://canary.discord.com/\(path)"] {
      XCTAssertEqual(DiscordServer.fromInput(value), server)
    }
    for invalid in [" ", "1", "0" + server, "18446744073709551616", "+\(server)", "@me",
                    "https://discord.com/channels/@me/\(channel)", "https://discord.com/channels/\(server)",
                    "https://discord.com/channels/\(server)/bad", "https://discord.com/\(path)/extra",
                    "http://discord.com/\(path)", "https://discord.com.example.org/\(path)",
                    "https://example.org@discord.com/\(path)", "https://discord.gg/example"] {
      var prefs = ConversationPreferences()
      var entry = DiscordNicknameEntry()
      entry.text = "Robin"
      entry.server = invalid
      XCTAssertEqual(entry.issue(in: prefs), .invalidServer, invalid)
      XCTAssertFalse(entry.add(to: &prefs), invalid)
      XCTAssertEqual(prefs, .init())
      XCTAssertEqual(entry.server, invalid)
    }
  }

  func testServerNicknameFollowsTheHeadingAndContinuationsOnlyOnThatServer() {
    let server = "123456789012345678"
    let other = "987654321098765432"
    var settings = ConversationPreferences()
    settings.discordServerNames = [server: ["Sky"], "@me": ["Sky"], "bad": ["Sky"]]
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for id in [server, other, "@me", "bad", nil] {
      for profile in ["Robin", nil] {
        let expected: ChatMessage.Author = id == server ? .me : (profile == nil ? .unknown : .participant("Sky"))
        var group = ConversationReader.DiscordGroup(profile: profile, settings: settings, server: id)
        XCTAssertEqual(group.canInherit, profile != nil || id == server)
        group.start(with: "Sky")
        XCTAssertEqual(group.read((.continuation, true), index: 1, sentAt: now).author, expected)
        XCTAssertEqual(group.read((.sender("Sky"), true), index: 2, sentAt: now).author, expected)
        let media = group.read((.continuation, false), index: 3, sentAt: now)
        XCTAssertEqual(media.author, expected)
        XCTAssertEqual(media.keep, id == server)
        let next = group.read((.sender("sky"), true), index: 4, sentAt: now)
        XCTAssertEqual(next.author, profile == nil ? .unknown : .participant("sky"))
      }
    }
  }

  func testSameNameOnDifferentServersSharesOneLimitWithGlobalNames() {
    var settings = ConversationPreferences()
    settings.discordDisplayNames = (1...18).map { "Name \($0)" }
    var entry = DiscordNicknameEntry()
    for id in ["123456789012345678", "987654321098765432"] {
      entry.text = "Robin"
      entry.server = id
      XCTAssertTrue(entry.add(to: &settings))
      entry.text = "Robin"
      entry.server = id
      XCTAssertEqual(entry.issue(in: settings), .duplicate)
      XCTAssertFalse(entry.add(to: &settings))
    }
    entry.server = ""
    XCTAssertEqual(entry.issue(in: settings), .duplicate)
    entry.text = "Another"
    XCTAssertEqual(entry.issue(in: settings), .limitReached)
    XCTAssertFalse(entry.add(to: &settings))
    XCTAssertEqual(DiscordNicknameEntry.count(in: settings), 20)
  }
}
