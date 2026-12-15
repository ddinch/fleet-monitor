import Foundation
import Testing
@testable import FleetCore

private func release(_ version: String, build: Int? = 4, os: String = "26.0",
                     url: String = AppUpdate.installer.absoluteString, notarized: Bool = true) throws -> Data {
    var fields: [String: Any] = ["version": version, "minimumOS": os, "url": url, "notarized": notarized]
    fields["buildNumber"] = build
    return try JSONSerialization.data(withJSONObject: ["name": "Fleet Monitor", "download": fields])
}

private func evaluate(_ data: Data, installed: String = "1.1.1") throws -> AppUpdate {
    try AppUpdate.evaluate(data, version: installed, build: 4,
                           os: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0))
}

@Test func releaseOrderingPreventsDowngradesAndRecognizesRebuilds() throws {
    #expect(try evaluate(release("1.1.1")) == .current)
    #expect(try evaluate(release("1.1", build: nil)) == .current)
    #expect(try evaluate(release("1.1.0"), installed: "1.1") == .current)
    #expect(try evaluate(release("1.1.1"), installed: "1.1") == .available("1.1.1"))
    #expect(try evaluate(release("1.10"), installed: "1.9.9") == .available("1.10"))
    #expect(try evaluate(release("1.1.1", build: 5)) == .available("1.1.1 (build 5)"))
    #expect(try evaluate(release("1.0", build: 99)) == .current)
}

@Test func incompatibleUpdateRequiresNewerMacOS() throws {
    #expect(try evaluate(release("1.2", os: "26.1.1")) == .requiresMacOS("26.1.1"))
    #expect(try evaluate(release("1.2", os: "26.1")) == .available("1.2"))
}

@Test func invalidUpdateNeverClaimsSuccessOrOffersAnUntrustedDownload() throws {
    for data in [Data("{}".utf8), Data("<html>error</html>".utf8), try release("1.2-beta"),
                 try release("1..3"), try release("1.0.0.1"), try release("1.2", build: 0),
                 try release("2.0", url: "https://example.org/Fleet-Monitor.dmg"),
                 try release("1.2", notarized: false), try release("2.0", os: "26.x")] {
        #expect(throws: (any Error).self) { try evaluate(data) }
    }
}
