import XCTest
@testable import LCPDesktop

/// While a reply streams, the transcript follows the newest text until the reader scrolls up.
final class ChatFollowTests: XCTestCase {
    private func layout(_ height: CGFloat, end: CGFloat, viewport: CGFloat = 500) -> TranscriptLayout {
        TranscriptLayout(height: height, visibleEnd: end, viewport: viewport)
    }

    func testReaderScrollingUpStopsFollowingAndReachingTheEndResumesIt() {
        let atEnd = layout(3_000, end: 3_000)
        XCTAssertTrue(TranscriptLayout.followsLatest(after: nil, now: atEnd, following: true))
        // The reader scrolls up through scrollable content.
        let readingStart = layout(3_000, end: 500)
        XCTAssertFalse(TranscriptLayout.followsLatest(after: atEnd, now: readingStart, following: true))
        // The reply grows below the reader: still not following.
        XCTAssertFalse(TranscriptLayout.followsLatest(after: readingStart, now: layout(3_600, end: 500), following: false))
        // Back at the end (scrolling down, or Jump to latest): following again.
        XCTAssertTrue(TranscriptLayout.followsLatest(after: readingStart, now: layout(3_600, end: 3_590), following: false))
    }

    func testGrowthAndShortTranscriptsNeverChangeIt() {
        // A streaming reply grows while the visible end stays: keep following so the view can catch up.
        XCTAssertTrue(TranscriptLayout.followsLatest(after: layout(3_000, end: 3_000), now: layout(3_900, end: 3_000), following: true))
        // A transcript that (briefly) fits in the view says nothing about where the reader is.
        XCTAssertFalse(TranscriptLayout.followsLatest(after: layout(3_000, end: 500), now: layout(330, end: 500), following: false))
        XCTAssertTrue(TranscriptLayout.followsLatest(after: nil, now: layout(200, end: 500), following: true))
    }
}
