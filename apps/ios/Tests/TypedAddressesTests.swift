import XCTest
@testable import KelpieBrowser

final class TypedAddressesTests: XCTestCase {
    func testMergingKeepsURLsFromBothDevicesAndHonorsClear() {
        var phone = TypedAddresses()
        phone.record("https://example.com/phone?token=secret#anchor", at: 10)
        phone.record("https://user:password@example.com/private", at: 11)
        var desktop = TypedAddresses()
        desktop.record("https://www.example.org/desktop", at: 20)
        desktop.merge(phone)

        XCTAssertEqual(desktop.urls.count, 2)
        XCTAssertEqual(desktop.completion(for: "example.com/p")?.url, "https://example.com/phone")
        XCTAssertEqual(desktop.completion(for: "example.org/d")?.url, "https://www.example.org/desktop")

        let oldDevice = desktop
        phone.clear(at: 30)
        desktop.record("https://example.net/new", at: 40)
        desktop.merge(phone)
        XCTAssertEqual(desktop.urls, ["https://example.net/new": 40])

        desktop.merge(oldDevice)
        XCTAssertEqual(desktop.urls, ["https://example.net/new": 40])
        XCTAssertEqual(desktop.clearedAt, 30)
    }
}
