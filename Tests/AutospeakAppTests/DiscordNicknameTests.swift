import XCTest
@testable import AutospeakCore
@testable import AutospeakApp

final class DiscordNicknameTests: XCTestCase {
  func testTypingDoesNotChangeSavedNamesAndAddKeepsTheWholeNickname() {
    var names = ["Existing, Nickname", "Robin"]
    let saved = names
    var entry = DiscordNicknameEntry()
    for partial in ["P", "Parker", "Parker,", "Parker,  Robin"] {
      entry.text = partial
      XCTAssertNil(entry.issue(in: names))
      XCTAssertEqual(names, saved)
    }
    XCTAssertTrue(entry.add(to: &names))
    XCTAssertEqual(names, saved + ["Parker,  Robin"])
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
      var names = ["Robin", "Existing, Name"]
      let saved = names
      var entry = DiscordNicknameEntry()
      entry.text = text
      XCTAssertEqual(entry.issue(in: names), issue)
      XCTAssertFalse(entry.add(to: &names))
      XCTAssertEqual(names, saved)
      XCTAssertEqual(entry.text, text)
      XCTAssertTrue(entry.attemptedAdd)
    }
  }

  func testExactCaseAndInteriorSpacingRemainDistinct() {
    var names = ["Robin", "Parker, Robin"]
    for text in ["robin", "Parker,  Robin"] {
      var entry = DiscordNicknameEntry()
      entry.text = text
      XCTAssertTrue(entry.add(to: &names))
    }
    XCTAssertEqual(names, ["Robin", "Parker, Robin", "robin", "Parker,  Robin"])
  }

  func testEightyCharacterNamesIncludeUnicodeCharacters() {
    for text in [String(repeating: "a", count: 80), String(repeating: "👩🏽‍💻", count: 80)] {
      var names: [String] = []
      var entry = DiscordNicknameEntry()
      entry.text = text
      XCTAssertTrue(entry.add(to: &names))
      XCTAssertEqual(names, [text])
    }
  }

  func testTwentiethNameIsAddedAndTwentyFirstStaysInTheDraft() {
    var names = (1...19).map { "Nickname \($0)" }
    var entry = DiscordNicknameEntry()
    entry.text = "Twentieth, Nickname"
    XCTAssertTrue(entry.add(to: &names))
    let full = names
    entry.text = "Twenty-first"
    XCTAssertEqual(entry.issue(in: names), .limitReached)
    XCTAssertFalse(entry.add(to: &names))
    XCTAssertEqual(names, full)
    XCTAssertEqual(entry.text, "Twenty-first")
    names.remove(at: 7)
    XCTAssertTrue(entry.add(to: &names))
    XCTAssertEqual(names, Array(full.prefix(7)) + Array(full.suffix(12)) + ["Twenty-first"])
    XCTAssertEqual(names.count, 20)
  }

  func testExistingNamesAreNotReinterpretedOrNormalizedWhenAdding() {
    var names = ["Parker, Robin", "Robin", "Robin", " Legacy name ", String(repeating: "x", count: 81)]
    let saved = names
    var entry = DiscordNicknameEntry()
    XCTAssertEqual(names, saved)
    entry.text = "New Nickname"
    XCTAssertTrue(entry.add(to: &names))
    XCTAssertEqual(Array(names.dropLast()), saved)
  }

  func testAddedCommaNicknameMatchesOnlyTheWholeSavedName() {
    var names: [String] = []
    var entry = DiscordNicknameEntry()
    entry.text = "Parker, Robin"
    XCTAssertTrue(entry.add(to: &names))
    var preferences = ConversationPreferences()
    preferences.discordDisplayNames = names
    XCTAssertEqual(ConversationReader.discordAuthor("Parker, Robin", profile: "Profile", settings: preferences), .me)
    for other in ["Parker", "Robin", "parker, robin", "Parker,  Robin"] {
      XCTAssertEqual(ConversationReader.discordAuthor(other, profile: "Profile", settings: preferences), .participant(other))
    }
  }
}
