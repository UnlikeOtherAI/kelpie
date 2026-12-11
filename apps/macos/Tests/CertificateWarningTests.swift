import XCTest
@testable import KelpieBrowser

final class CertificateWarningTests: XCTestCase {
    override func tearDown() {
        CertificateTrustStore.shared.clearAll()
        super.tearDown()
    }

    func testTrustStoreScopesByPartitionHostPortAndFingerprint() {
        let store = CertificateTrustStore.shared
        store.clearAll()

        XCTAssertFalse(store.isAllowed(partition: nil, host: "192.168.1.105", port: 443, fingerprint: "aabbcc"))
        store.allow(partition: nil, host: "192.168.1.105", port: 443, fingerprint: "aabbcc")

        XCTAssertTrue(store.isAllowed(partition: nil, host: "192.168.1.105", port: 443, fingerprint: "AABBCC"))
        XCTAssertFalse(store.isAllowed(partition: nil, host: "192.168.1.105", port: 8443, fingerprint: "AABBCC"))
        XCTAssertFalse(store.isAllowed(partition: nil, host: "192.168.1.105", port: 443, fingerprint: "DDEEFF"))
        XCTAssertFalse(store.isAllowed(partition: "work", host: "192.168.1.105", port: 443, fingerprint: "AABBCC"))

        store.allow(partition: "work", host: "Local.Host", port: 8443, fingerprint: "112233")
        XCTAssertTrue(store.isAllowed(partition: "work", host: "local.host", port: 8443, fingerprint: "112233"))

        store.clearPartition("work")
        XCTAssertFalse(store.isAllowed(partition: "work", host: "local.host", port: 8443, fingerprint: "112233"))
        XCTAssertTrue(store.isAllowed(partition: nil, host: "192.168.1.105", port: 443, fingerprint: "AABBCC"))
    }

    func testWarningDictionaryAndNavigationMatching() {
        let warning = CertificateWarning(
            url: "https://192.168.1.105/",
            host: "192.168.1.105",
            port: 443,
            reason: "untrusted_root",
            reasons: ["untrusted_root", "hostname_mismatch"],
            message: "Self-signed certificate",
            subject: "CN=localhost",
            issuer: "CN=localhost",
            fingerprint: "9E7971C0"
        )

        XCTAssertEqual(warning.displayHost, "192.168.1.105")
        XCTAssertEqual(warning.apiDictionary["host"] as? String, "192.168.1.105")
        XCTAssertEqual(warning.apiDictionary["port"] as? Int, 443)
        XCTAssertEqual(warning.apiDictionary["fingerprint"] as? String, "9E7971C0")
        XCTAssertTrue(warning.navigationErrorMessage.contains("kelpie_handle_certificate_warning"))
        XCTAssertTrue(warning.matchesNavigation(pendingURL: URL(string: "https://192.168.1.105/login"), currentURL: nil))
        XCTAssertFalse(warning.matchesNavigation(pendingURL: URL(string: "https://example.com/"), currentURL: nil))
        XCTAssertFalse(warning.matchesNavigation(pendingURL: URL(string: "https://192.168.1.105:8443/"), currentURL: nil))
    }
}
