import Foundation
import XCTest
@testable import AutospeakCore

final class ModelCatalogBackendTests: XCTestCase {
    func testMalformedEntriesDoNotDiscardOtherModelsOrAdvertisedSpeeds() {
        let cache = Data(#"""
        {"models":[
            null,
            {"visibility":"list","slug":"one","service_tiers":[null,{"id":"priority"},42,{"id":"priority"}]},
            "invalid",
            {"visibility":"list","slug":"two","service_tiers":["priority",{"id":"unknown"},{"id":true}]},
            {"visibility":"list","slug":"two","service_tiers":[{"id":"ultrafast"}]},
            {"visibility":"list","slug":"two-v2","service_tiers":[{"id":"ultrafast"}]}
        ]}
        """#.utf8)
        let models = CodexModel.parse(cache)
        XCTAssertEqual(models.map(\.id), ["one", "two", "two-v2"])
        XCTAssertEqual(models.map(\.speeds), [[.standard, .fast], [.standard], [.standard, .ultrafast]])
    }

    func testCatalogAndProvidersAgreeOnModelIDs() throws {
        let invalid = ["/absolute", "./relative", "org/../model", "org/./model", "org/.."]
        let valid = ["org/model-v2.1:7b", "model"]
        let rows = (invalid + valid).map { ["visibility": "list", "slug": $0] }
        let cache = try JSONSerialization.data(withJSONObject: ["models": rows])
        XCTAssertEqual(CodexModel.parse(cache).map(\.id), valid)
        for id in invalid + valid {
            XCTAssertEqual(CodexModel.isValidID(id), valid.contains(id), id)
            for provider in ReplyProvider.allCases {
                XCTAssertEqual(provider.acceptsModel(id), valid.contains(id), id)
            }
        }
    }
}
