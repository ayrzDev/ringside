import XCTest
@testable import Codenotch

final class UpdaterFeedTests: XCTestCase {
    /// The test bundle names no feed, whatever the app's own plist says.
    @MainActor
    func testWithoutAFeedCheckingNowStaysIdle() {
        let updater = Updater(bundle: Bundle(for: Self.self))
        XCTAssertFalse(updater.hasFeed)
        updater.checkNow()
        XCTAssertEqual(updater.outcome, .idle)
    }
}
