import Foundation
import XCTest
@testable import Nav2PilotKit

final class AppStoreUpdateTests: XCTestCase {
    private let bundleID = "com.cristianku.nav2pilot"
    private let iOS17 = OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 0)

    func testNewerCompatibleListingUsesTheAppStoreCountryAndProductID() async {
        let http = FakeHttpClient()
        http.respond(200, listing(version: "1.0.10"))

        let update = await check(http)

        XCTAssertEqual(update?.version, "1.0.10")
        XCTAssertEqual(update?.url.absoluteString, "https://apps.apple.com/app/id123456789")
        let request = http.requests.first
        XCTAssertEqual(request?.url, "https://itunes.apple.com/lookup?bundleId=com.cristianku.nav2pilot&country=ch")
        XCTAssertEqual(request?.followRedirects, false)
    }

    func testNoOfferForMissingStaleInvalidOrIncompatibleListings() async {
        let http = FakeHttpClient()
        http.respond(200, #"{"results":[]}"#)
        http.respond(200, listing(version: "1.0.9"))
        http.respond(200, listing(version: "1.0.8"))
        http.respond(200, listing(version: "1.0.10-beta"))
        http.respond(200, listing(version: "1.0.10", minimumOS: "18"))
        http.respond(200, listing(version: "1.0.10", bundleID: "com.example.other"))
        http.respond(503, listing(version: "1.0.10"))
        http.fail("offline")

        for _ in 0..<8 {
            let update = await check(http)
            XCTAssertNil(update)
        }
    }

    private func check(_ http: FakeHttpClient) async -> AppStoreUpdate? {
        await AppStoreUpdate.check(
            http: http, bundleID: bundleID, storefront: "CHE", installedVersion: "1.0.9", systemVersion: iOS17
        )
    }

    private func listing(
        version: String, minimumOS: String = "17.0", bundleID: String = "com.cristianku.nav2pilot"
    ) -> String {
        """
        {"results":[{"bundleId":"\(bundleID)","version":"\(version)","minimumOsVersion":"\(minimumOS)","trackId":123456789}]}
        """
    }
}
