import XCTest
@testable import LCPDesktop

final class AppVersionInfoTests: XCTestCase {
    private let plist: [String: Any] = ["CFBundleShortVersionString": "0.4.68", "CFBundleVersion": "91"]
    private let utc = TimeZone(identifier: "UTC")!
    private let posix = Locale(identifier: "en_US_POSIX")

    private func receipt(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    func testVersionOnlyShowsVersionAndBuild() {
        let info = AppVersionInfo(infoDictionary: plist, receipt: nil)
        XCTAssertEqual(info.label, "Version 0.4.68 (91)")
        XCTAssertEqual(info.accessibilityLabel, "LCP Desktop version 0.4.68, build 91")
        XCTAssertEqual(info.tooltip(timeZone: utc, locale: posix), "Version 0.4.68 (91)")
    }

    func testCleanReceiptShowsRevisionAndBuildTime() throws {
        let data = try receipt(["schema_version": 1,
                                "git_head": "6ececa0f1e2d3c4b5a69788796a5b4c3d2e1f001",
                                "git_dirty": false,
                                "built_at": "2026-11-30T15:08:41.123456+00:00",
                                "source_files": ["desktop/Package.swift": "abc"]])
        let info = AppVersionInfo(infoDictionary: plist, receipt: data)
        XCTAssertEqual(info.label, "Version 0.4.68 (91)")
        XCTAssertEqual(info.revision, "6ececa0")
        XCTAssertEqual(info.hasUncommittedChanges, false)
        XCTAssertEqual(info.tooltip(timeZone: utc, locale: posix),
                       "Revision 6ececa0, no uncommitted changes · Built 30 Nov 2026, 15:08")
    }

    func testDirtyReceiptReportsUncommittedChanges() throws {
        let data = try receipt(["git_head": "6ececa0f1e2d3c4b5a69788796a5b4c3d2e1f001",
                                "git_dirty": true,
                                "built_at": "2026-11-30T23:08:00+00:00"])
        let info = AppVersionInfo(infoDictionary: plist, receipt: data)
        XCTAssertEqual(info.tooltip(timeZone: utc, locale: posix),
                       "Revision 6ececa0, with uncommitted changes · Built 30 Nov 2026, 23:08")
        // Build time follows the viewer's time zone.
        XCTAssertEqual(info.tooltip(timeZone: TimeZone(identifier: "America/Los_Angeles")!, locale: posix),
                       "Revision 6ececa0, with uncommitted changes · Built 30 Nov 2026, 15:08")
    }

    func testMissingReceiptShowsOnlyVersionAndBuild() {
        let info = AppVersionInfo(infoDictionary: plist, receipt: nil)
        XCTAssertNil(info.revision)
        XCTAssertNil(info.hasUncommittedChanges)
        XCTAssertNil(info.builtAt)
        XCTAssertEqual(info.tooltip(timeZone: utc, locale: posix), "Version 0.4.68 (91)")
    }

    func testMalformedReceiptFallsBackWithoutDetails() throws {
        for bad in [Data("not json".utf8), Data(), Data("[1, 2]".utf8), Data("\"text\"".utf8),
                    try receipt(["git_head": NSNull(), "git_dirty": NSNull()]),
                    try receipt(["git_head": 42, "git_dirty": "yes", "built_at": "yesterday"]),
                    try receipt(["git_head": "not-a-hex-revision!", "built_at": 17])] {
            let info = AppVersionInfo(infoDictionary: plist, receipt: bad)
            XCTAssertNil(info.revision)
            XCTAssertNil(info.hasUncommittedChanges)
            XCTAssertNil(info.builtAt)
            XCTAssertEqual(info.tooltip(timeZone: utc, locale: posix), "Version 0.4.68 (91)")
        }
    }

    func testPartialReceiptShowsOnlyKnownFields() throws {
        let info = AppVersionInfo(infoDictionary: plist,
                                  receipt: try receipt(["git_head": NSNull(), "git_dirty": NSNull(),
                                                        "built_at": "2026-11-30T15:08:00+00:00"]))
        XCTAssertEqual(info.tooltip(timeZone: utc, locale: posix), "Built 30 Nov 2026, 15:08")
    }

    func testMissingInfoPlistKeys() {
        let none = AppVersionInfo(infoDictionary: nil, receipt: nil)
        XCTAssertEqual(none.label, "Version unknown")
        XCTAssertEqual(none.accessibilityLabel, "LCP Desktop version unknown")
        XCTAssertEqual(none.tooltip(timeZone: utc, locale: posix), "Version unknown")

        let versionOnly = AppVersionInfo(infoDictionary: ["CFBundleShortVersionString": "0.4.68"], receipt: nil)
        XCTAssertEqual(versionOnly.label, "Version 0.4.68")
        XCTAssertEqual(versionOnly.accessibilityLabel, "LCP Desktop version 0.4.68")

        let buildOnly = AppVersionInfo(infoDictionary: ["CFBundleVersion": "91", "CFBundleShortVersionString": 3], receipt: nil)
        XCTAssertEqual(buildOnly.label, "Version unknown (91)")
        XCTAssertEqual(buildOnly.accessibilityLabel, "LCP Desktop version unknown, build 91")

        let unexpanded = AppVersionInfo(infoDictionary: ["CFBundleShortVersionString": "$(MARKETING_VERSION)",
                                                         "CFBundleVersion": "  "], receipt: nil)
        XCTAssertEqual(unexpanded.label, "Version unknown")
    }

    func testReceiptReadIsBounded() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lcp-version-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        XCTAssertNil(AppVersionInfo.readReceipt(at: nil))
        XCTAssertNil(AppVersionInfo.readReceipt(at: directory.appendingPathComponent("missing.json")))
        XCTAssertNil(AppVersionInfo.readReceipt(at: directory))

        let small = directory.appendingPathComponent("BuildReceipt.json")
        try Data("{\"git_dirty\": true}".utf8).write(to: small)
        XCTAssertEqual(AppVersionInfo.readReceipt(at: small), Data("{\"git_dirty\": true}".utf8))

        let large = directory.appendingPathComponent("Large.json")
        try Data(repeating: 0x20, count: AppVersionInfo.maximumReceiptBytes + 1).write(to: large)
        XCTAssertNil(AppVersionInfo.readReceipt(at: large))
    }
}
