import XCTest
@testable import LocalLectureSTT

final class AppShellInfoTests: XCTestCase {
    func testInitialShellStatusMessage() {
        XCTAssertEqual(AppShellInfo.statusMessage, "초기 프로젝트 셸입니다.")
    }
    func testCapturePermissionDescriptionsAreInTheBuiltHostBundle() throws {
        for key in ["NSMicrophoneUsageDescription", "NSScreenCaptureUsageDescription"] {
            let value = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? String)
            XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
