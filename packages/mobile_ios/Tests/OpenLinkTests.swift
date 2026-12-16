import XCTest
@testable import VerdeApp

final class OpenLinkTests: XCTestCase {
    func testOpenLinkAcceptsOnlyTheSlugAndIgnoresHostOverrides() {
        let route = "verde://links/open"
        let slug = "k7m2q9xw4t"
        XCTAssertEqual(verdeLinkSlug(URL(string: "\(route)?host_id=other&slug=\(slug)&origin=https://other.invalid")!), slug)
        XCTAssertEqual(verdeLinkSlug(URL(string: "\(route)?slug=my-portfolio-k3x9q2ab")!), "my-portfolio-k3x9q2ab")
        for bad in ["my-portfolio", "my-portfolio-k3x9q2a0", "My-site-k3x9q2ab", "-site-k3x9q2ab", "my--site-k3x9q2ab", String(repeating: "x", count: 41) + "-k3x9q2ab", "my-site-k3x9q2ab%0A"] {
            XCTAssertNil(verdeLinkSlug(URL(string: "\(route)?slug=\(bad)")!), bad)
        }
        for bad in ["", String(slug.dropLast()), slug + "x", slug.uppercased(), "k7m2q9xw4l", "k7m2q9xw40", slug + "%0A", slug + "&slug=" + slug] {
            XCTAssertNil(verdeLinkSlug(URL(string: "\(route)?slug=\(bad)")!))
        }
        for bad in ["https://links/open", "verde://pair/open", "verde://user@links/open", "verde://links:443/open", route + "/"] {
            XCTAssertNil(verdeLinkSlug(URL(string: "\(bad)?slug=\(slug)")!))
        }
        XCTAssertNil(verdeLinkSlug(URL(string: route)!))
    }
}
