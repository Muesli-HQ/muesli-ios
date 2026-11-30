import XCTest
@testable import Muesli

final class RecordingModelGateTests: XCTestCase {
    private func decide(ready: Bool = false, downloaded: Bool = true, removing: Bool = false) -> RecordingModelGate {
        RecordingModelGate.decide(isReady: ready, isDownloaded: downloaded, isRemoving: removing, modelName: "Phonon-2.5")
    }

    /// picophone, 2026-11-29: iOS had unloaded the model while Muesli was in the
    /// background, so the first Action Button press from WhatsApp was refused.
    func testDownloadedButUnloadedModelStillRecords() {
        XCTAssertEqual(decide(), .recordWhileLoading)
    }

    func testLoadedModelRecordsNormally() {
        XCTAssertEqual(decide(ready: true), .ready)
    }

    func testMissingModelIsRefusedWithAnActionableMessage() {
        XCTAssertEqual(decide(downloaded: false), .refuse("Download Phonon-2.5 in Muesli before recording."))
    }

    func testRemovalAlwaysRefuses() {
        XCTAssertEqual(decide(ready: true, removing: true), .refuse("Muesli is removing Phonon-2.5. Try again in a moment."))
        XCTAssertEqual(decide(removing: true), .refuse("Muesli is removing Phonon-2.5. Try again in a moment."))
    }

    func testNoRefusalTellsTheUserToOpenMuesliFromInsideMuesli() {
        for gate in [decide(downloaded: false), decide(removing: true)] {
            guard case .refuse(let message) = gate else { return XCTFail("Expected refusal") }
            XCTAssertFalse(message.contains("Open Muesli"))
        }
    }
}
