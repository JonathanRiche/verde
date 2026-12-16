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

    func testOpenLinkAcceptsVerifiedHttpsLinks() {
        let route = "https://verdeai.link/open/"
        XCTAssertEqual(verdeLinkSlug(URL(string: route + "k7m2q9xw4t")!), "k7m2q9xw4t")
        XCTAssertEqual(verdeLinkSlug(URL(string: route + "my-portfolio-k3x9q2ab?utm=x#top")!), "my-portfolio-k3x9q2ab")
        XCTAssertTrue(isVerdeLink(URL(string: route + "k7m2q9xw4t")!))
        XCTAssertTrue(isVerdeLink(URL(string: "verde://links/open?slug=k7m2q9xw4t")!))
        XCTAssertFalse(isVerdeLink(URL(string: "https://verdeai.dev/pair")!))
        for bad in ["k7m2q9xw4t/", "k7m2q9xw4t/extra", "K7M2Q9XW4T", "my-site-k3x9q2ab%0A", "", "%6b7m2q9xw4t"] {
            XCTAssertNil(verdeLinkSlug(URL(string: route + bad)!), bad)
        }
        for bad in ["http://verdeai.link/open/", "https://k7m2q9xw4t.verdeai.link/open/", "https://verdeai.link.evil/open/",
                    "https://user@verdeai.link/open/", "https://verdeai.link:8443/open/", "https://verdeai.link/opens/", "https://verdeai.link/"] {
            XCTAssertNil(verdeLinkSlug(URL(string: bad + "k7m2q9xw4t")!), bad)
        }
    }
}
