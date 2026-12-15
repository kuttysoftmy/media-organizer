import XCTest
@testable import MediaOrganizer

final class AIClientTests: XCTestCase {

    func testParsePlainJSON() throws {
        let text = #"{"group":"Videos","tags":["clip","fun"]}"#
        let result = try SuggestionParser.parse(text)
        XCTAssertEqual(result.group, .videos)
        XCTAssertEqual(result.tags, ["clip", "fun"])
    }

    func testParseJSONInsideProseWithAliasAndMessyTags() throws {
        let text = """
        Sure! Here is my answer: {"group": "screenshot", "tags": [" ui ", "", "mac", "a", "b", "c", "d", "e", "f"]}
        Hope that helps.
        """
        let result = try SuggestionParser.parse(text)
        XCTAssertEqual(result.group, .screenshots)
        XCTAssertEqual(result.tags, ["ui", "mac", "a", "b", "c", "d"],
                       "tags trimmed, empties dropped, capped at 6")
    }

    func testParseMissingTagsDefaultsToEmpty() throws {
        let result = try SuggestionParser.parse(#"{"group":"Music"}"#)
        XCTAssertEqual(result.group, .music)
        XCTAssertEqual(result.tags, [])
    }

    func testParseRejectsMissingJSON() {
        XCTAssertThrowsError(try SuggestionParser.parse("no json here")) { error in
            XCTAssertEqual(error as? AIClientError, .parseFailed)
        }
    }

    func testParseRejectsUnknownGroup() {
        XCTAssertThrowsError(try SuggestionParser.parse(#"{"group":"Banana","tags":[]}"#)) { error in
            XCTAssertEqual(error as? AIClientError, .parseFailed)
        }
    }

    func testParseRejectsMissingGroup() {
        XCTAssertThrowsError(try SuggestionParser.parse(#"{"tags":["x"]}"#))
    }

    func testPromptMentionsFileAndAllowedGroups() {
        let url = URL(fileURLWithPath: "/tmp/Downloads/IMG_2049.HEIC")
        let prompt = SuggestionParser.prompt(for: url)
        XCTAssertTrue(prompt.contains("IMG_2049.HEIC"))
        XCTAssertTrue(prompt.contains("HEIC"))
        XCTAssertTrue(prompt.contains("Images"))
        XCTAssertTrue(prompt.contains("Other"))
    }

    func testFactoryOffReturnsNil() {
        XCTAssertNil(AIClientFactory.client(for: .off))
        XCTAssertNotNil(AIClientFactory.client(for: .ollama))
        XCTAssertNotNil(AIClientFactory.client(for: .custom))
    }
}
