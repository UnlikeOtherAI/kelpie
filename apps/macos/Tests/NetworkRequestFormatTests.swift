import XCTest
@testable import KelpieBrowser

final class NetworkRequestFormatTests: XCTestCase {
    func testNameIsTheLastPathSegmentWithItsQuery() {
        XCTAssertEqual(NetworkRequestFormat.name("https://api.example.com/v1/posts"), "posts")
        XCTAssertEqual(
            NetworkRequestFormat.name("https://en.wikipedia.org/w/load.php?lang=en&modules=a#top"),
            "load.php?lang=en&modules=a"
        )
        XCTAssertEqual(NetworkRequestFormat.name("https://en.wikipedia.org/wiki/Kelpie/"), "Kelpie")
    }

    func testNameFallsBackToTheHostForAnEmptyPath() {
        XCTAssertEqual(NetworkRequestFormat.name("https://example.com/"), "example.com")
        XCTAssertEqual(NetworkRequestFormat.name("https://example.com"), "example.com")
        XCTAssertEqual(NetworkRequestFormat.name("https://example.com/?q=1"), "example.com?q=1")
        XCTAssertEqual(NetworkRequestFormat.name("data:text/plain,hi"), "data:text/plain,hi")
    }

    func testHostKeepsThePortAndDropsCredentials() {
        XCTAssertEqual(NetworkRequestFormat.host("http://localhost:8420/v1/status"), "localhost:8420")
        XCTAssertEqual(NetworkRequestFormat.host("https://user:secret@example.com/path"), "example.com")
        XCTAssertEqual(NetworkRequestFormat.host("data:text/plain,hi"), "")
    }

    func testBytesUseDecimalUnits() {
        XCTAssertEqual(NetworkRequestFormat.bytes(0), "0 B")
        XCTAssertEqual(NetworkRequestFormat.bytes(-5), "0 B")
        XCTAssertEqual(NetworkRequestFormat.bytes(512), "512 B")
        XCTAssertEqual(NetworkRequestFormat.bytes(1_600), "1.6 kB")
        XCTAssertEqual(NetworkRequestFormat.bytes(22_400), "22 kB")
        XCTAssertEqual(NetworkRequestFormat.bytes(2_400_000), "2.4 MB")
    }

    func testDurationSwitchesToSecondsAtOneSecond() {
        XCTAssertEqual(NetworkRequestFormat.duration(-1), "0 ms")
        XCTAssertEqual(NetworkRequestFormat.duration(57), "57 ms")
        XCTAssertEqual(NetworkRequestFormat.duration(1_240), "1.24 s")
    }

    func testStatusNamesTheReasonAndMarksAMissingOne() {
        XCTAssertEqual(NetworkRequestFormat.status(200), "200 OK")
        XCTAssertEqual(NetworkRequestFormat.status(404), "404 Not Found")
        XCTAssertEqual(NetworkRequestFormat.status(299), "299")
        XCTAssertEqual(NetworkRequestFormat.status(0), NetworkRequestFormat.missing)
    }

    func testQueryParametersAreDecodedInOrder() {
        let parameters = NetworkRequestFormat.queryParameters("https://example.com/search?q=kelpie+horse&lang=en&flag#results")
        XCTAssertEqual(parameters.map(\.name), ["q", "lang", "flag"])
        XCTAssertEqual(parameters.map(\.value), ["kelpie horse", "en", ""])
        XCTAssertTrue(NetworkRequestFormat.queryParameters("https://example.com/search").isEmpty)
    }

    func testStartedAtIsLocalClockTime() throws {
        let prague = try XCTUnwrap(TimeZone(identifier: "Europe/Prague"))
        let started = Date(timeIntervalSince1970: 1_794_218_730) // 2026-11-09T10:05:30Z
        XCTAssertEqual(NetworkRequestFormat.startedAt(started, timeZone: prague), "11:05:30")
    }

    func testJSONBodiesAreIndentedAndOthersKept() {
        let pretty = NetworkRequestFormat.body("{\"title\":\"kelpie\",\"ids\":[1,2],\"link\":\"https://kelpie.rocks/\"}")
        XCTAssertTrue(pretty.contains("\n"))
        XCTAssertTrue(pretty.contains("\"title\" : \"kelpie\""))
        XCTAssertTrue(pretty.contains("https://kelpie.rocks/"), "Addresses in a body must stay readable")
        XCTAssertEqual(NetworkRequestFormat.body("name=kelpie"), "name=kelpie")
        XCTAssertEqual(NetworkRequestFormat.body("{broken"), "{broken")
    }

    func testFilterMatchesAddressMethodTypeAndSource() {
        let entry = NetworkTrafficStore.TrafficEntry(
            id: UUID(),
            method: "POST",
            url: "https://api.example.com/v1/posts",
            statusCode: 201,
            contentType: "application/json",
            requestHeaders: [:],
            responseHeaders: [:],
            requestBody: nil,
            responseBody: nil,
            startTime: Date(timeIntervalSince1970: 1_794_218_730),
            duration: 57,
            size: 1_600,
            initiator: "js"
        )
        XCTAssertTrue(NetworkRequestFilter().matches(entry))
        XCTAssertTrue(NetworkRequestFilter(text: " EXAMPLE.com ", method: "POST", category: "JSON", initiator: "js").matches(entry))
        XCTAssertFalse(NetworkRequestFilter(method: "GET").matches(entry))
        XCTAssertFalse(NetworkRequestFilter(category: "HTML").matches(entry))
        XCTAssertFalse(NetworkRequestFilter(initiator: "browser").matches(entry))
        XCTAssertFalse(NetworkRequestFilter(text: "kelpie.rocks").matches(entry))
        XCTAssertEqual(NetworkRequestFilter.summary(shown: [entry], total: 1), "1 request · 1.6 kB transferred")
        XCTAssertEqual(NetworkRequestFilter.summary(shown: [entry], total: 3), "1 of 3 requests · 1.6 kB transferred")
    }

    func testVisitTimeShowsTheDateOnlyForEarlierDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Prague"))
        let locale = Locale(identifier: "en_GB")
        let now = Date(timeIntervalSince1970: 1_794_218_730) // 2026-11-09T10:05:30Z
        let today = VisitTime.label(now.addingTimeInterval(-6_600), now: now, calendar: calendar, locale: locale)
        let earlier = VisitTime.label(now.addingTimeInterval(-179_400), now: now, calendar: calendar, locale: locale)
        XCTAssertEqual(today, "09:15")
        XCTAssertTrue(earlier.hasSuffix("09:15"), earlier)
        XCTAssertTrue(earlier.contains("7 Nov 2026"), earlier)
    }

    func testPlatformNamesReadAsProductNames() {
        XCTAssertEqual(PlatformName.display("macos"), "macOS")
        XCTAssertEqual(PlatformName.display("ios"), "iOS")
        XCTAssertEqual(PlatformName.display("plan9"), "plan9")
    }
}
