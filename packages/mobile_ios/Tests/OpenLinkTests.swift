import XCTest
@testable import VerdeApp

final class OpenLinkTests: XCTestCase {
    func testOpenLinkAcceptsOnlyTheSlugAndIgnoresHostOverrides() {
        let route = "verde://links/open"
        let slug = "k7m2q9xw4t"
        XCTAssertEqual(verdeLinkSlug(URL(string: "\(route)?host_id=other&slug=\(slug)&origin=https://other.invalid")!), slug)
        for bad in ["", String(slug.dropLast()), slug + "x", slug.uppercased(), "k7m2q9xw4l", "k7m2q9xw40", slug + "%0A", slug + "&slug=" + slug] {
            XCTAssertNil(verdeLinkSlug(URL(string: "\(route)?slug=\(bad)")!))
        }
        for bad in ["https://links/open", "verde://pair/open", "verde://user@links/open", "verde://links:443/open", route + "/"] {
            XCTAssertNil(verdeLinkSlug(URL(string: "\(bad)?slug=\(slug)")!))
        }
        XCTAssertNil(verdeLinkSlug(URL(string: route)!))
    }
}
