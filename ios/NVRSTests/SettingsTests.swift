import XCTest
@testable import NVRS

@MainActor
final class SettingsTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "NVRSTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testDefaultsThatAreNotZero() {
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.port, 6877)
        XCTAssertEqual(store.pauseCharacterLimit, 2000)
        XCTAssertEqual(store.speechLogLimit, 50)
        XCTAssertTrue(store.autoConnect)
        XCTAssertTrue(store.keepAliveInBackground)
        XCTAssertEqual(store.pauseMode, .off)
    }

    func testValuesSurviveARelaunch() {
        let store = SettingsStore(defaults: defaults)
        store.host = "100.64.0.1"
        store.port = 7000
        store.pauseMode = .all
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.host, "100.64.0.1")
        XCTAssertEqual(reloaded.port, 7000)
        XCTAssertEqual(reloaded.pauseMode, .all)
    }

    func testConnectionToSaveTrimsAndSkipsDuplicates() {
        let store = SettingsStore(defaults: defaults)
        store.host = "  pc.tailnet.ts.net \n"
        store.port = 6877
        XCTAssertEqual(store.connectionToSave?.host, "pc.tailnet.ts.net")
        store.savedConnections = [SavedConnection(host: "pc.tailnet.ts.net", port: 6877)]
        XCTAssertNil(store.connectionToSave)
        store.port = 70000
        XCTAssertNil(store.connectionToSave, "out-of-range port")
    }

    func testRateStepsSnapToFives() {
        XCTAssertEqual(SettingsView.steppedRatePercent(from: 50, up: true), 55)
        XCTAssertEqual(SettingsView.steppedRatePercent(from: 50, up: false), 45)
        XCTAssertEqual(SettingsView.steppedRatePercent(from: 53, up: true), 55)
        XCTAssertEqual(SettingsView.steppedRatePercent(from: 53, up: false), 50)
        XCTAssertEqual(SettingsView.steppedRatePercent(from: 55, up: false), 50)
    }
}
