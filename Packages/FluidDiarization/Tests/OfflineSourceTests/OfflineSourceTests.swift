import AVFoundation
import XCTest
@testable import FluidAudio

final class OfflineSourceTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        pcm.frameLength = 48_000
        for i in 0..<48_000 { pcm.floatChannelData![0][i] = Float(sin(Double(i) * 0.037)) * 0.1 }
        for _ in 0..<12 { try file.write(from: pcm) }
        return (root, url)
    }
    func testCancellationDuringConversionStopsAtNextChunkAndRemovesTemporaryPCM() throws {
        let (root, audio) = try fixture(), original = try Data(contentsOf: audio)
        var calls = 0
        XCTAssertThrowsError(try AudioSourceFactory().makeDiskBackedSource(
            from: audio, targetSampleRate: 16_000, temporaryDirectory: root, checkCancellation: {
                calls += 1
                if calls == 3 { throw CancellationError() }
            })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(calls, 3, "conversion did not continue through the rest of the audio")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source.caf"])
        XCTAssertEqual(try Data(contentsOf: audio), original)
    }
    func testConversionFailurePreservesInputAndRemovesPartialPCM() throws {
        enum Fault: Error { case diskFull }
        let (root, audio) = try fixture(), original = try Data(contentsOf: audio)
        var calls = 0
        XCTAssertThrowsError(try AudioSourceFactory().makeDiskBackedSource(
            from: audio, targetSampleRate: 16_000, temporaryDirectory: root, checkCancellation: {
                calls += 1
                if calls == 3 { throw Fault.diskFull }
            })) { XCTAssertFalse($0 is CancellationError) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source.caf"])
        XCTAssertEqual(try Data(contentsOf: audio), original)
    }
    func testSuccessfulConversionOwnsPCMUntilCleanupAndPreservesInput() throws {
        let (root, audio) = try fixture(), original = try Data(contentsOf: audio)
        let (source, _) = try AudioSourceFactory().makeDiskBackedSource(from: audio, targetSampleRate: 16_000, temporaryDirectory: root)
        XCTAssertLessThanOrEqual(abs(source.sampleCount - 192_000), 16)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
        source.cleanup()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source.caf"])
        XCTAssertEqual(try Data(contentsOf: audio), original)
    }
}
