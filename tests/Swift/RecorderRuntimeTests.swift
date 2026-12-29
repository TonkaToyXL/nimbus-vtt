import Foundation
import XCTest
@testable import NimbusVTT

final class RecorderRuntimeTests: XCTestCase {
    func testReadsFragmentedAndConsecutiveFrames() throws {
        let buffer = FramedIPCBuffer()
        XCTAssertNil(try buffer.nextFrame())
        buffer.append(Data([0, 0]))
        XCTAssertNil(try buffer.nextFrame())
        buffer.append(Data([0, 2, 65]))
        XCTAssertNil(try buffer.nextFrame())
        buffer.append(Data([66]))
        XCTAssertEqual(try buffer.nextFrame(), Data("AB".utf8))
        buffer.append(Data([0, 0, 0, 0, 0, 0, 0, 1, 67]))
        XCTAssertEqual(try buffer.nextFrame(), Data())
        XCTAssertEqual(try buffer.nextFrame(), Data("C".utf8))
        XCTAssertNil(try buffer.nextFrame())
    }

    func testRejectsOversizedAndClosedFrames() {
        let buffer = FramedIPCBuffer()
        buffer.append(Data([0, 0x50, 0, 1]))
        XCTAssertThrowsError(try buffer.nextFrame()) { error in
            XCTAssertEqual(error as? FramedIPCBuffer.ReadError, .payloadTooLarge)
        }
        buffer.close()
        buffer.append(Data([0, 0, 0, 1, 65]))
        XCTAssertThrowsError(try buffer.nextFrame()) { error in
            XCTAssertEqual(error as? FramedIPCBuffer.ReadError, .closed)
        }
    }

    func testFallbackGetsItsOwnDeadlineAndRejectsOldAttempts() {
        let start = DispatchTime(uptimeNanoseconds: 1)
        let server = TranscriptionAttempt(stage: .server, now: start)
        let fallback = server.fallback(now: server.deadline)
        XCTAssertFalse(server.hasExpired(at: start))
        XCTAssertTrue(server.hasExpired(at: server.deadline))
        XCTAssertEqual(server.requestID, fallback.requestID)
        XCTAssertNotEqual(server, fallback)
        XCTAssertFalse(fallback.hasExpired(at: server.deadline))
        XCTAssertTrue(fallback.hasExpired(at: fallback.deadline))
        XCTAssertNotEqual(fallback, TranscriptionAttempt(stage: .fallback, now: server.deadline))
    }

    func testRecordingDirectoryIsPrivateAndCleanupIsIdempotent() throws {
        let directory = try RecordingDirectory()
        defer { try? FileManager.default.removeItem(at: directory.url) }

        let attributes = try FileManager.default.attributesOfItem(atPath: directory.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        let wav = directory.nextWAV()
        XCTAssertEqual(wav.pathExtension, "wav")
        XCTAssertNotNil(UUID(uuidString: wav.deletingPathExtension().lastPathComponent))
        XCTAssertNotEqual(wav, directory.nextWAV())
        XCTAssertEqual(wav.deletingLastPathComponent(), directory.url)
        try Data([0]).write(to: wav)
        try directory.remove(wav)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
        try directory.remove(wav)
        XCTAssertThrowsError(try RecordingDirectory(parent: wav))
    }

    func testFallbackDrainsBothPipesBeforeWaitingForExit() throws {
        let process = Process()
        let output = Pipe()
        let diagnostics = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "head -c 262144 /dev/zero >&2; head -c 262144 /dev/zero"]
        process.standardOutput = output
        process.standardError = diagnostics
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        let exited = expectation(description: "both output pipes drained")
        collectTranscriptionOutput(from: process, stdout: output, stderr: diagnostics) { status, stdout, stderr in
            XCTAssertEqual(status, 0)
            XCTAssertEqual(stdout.count, 262_144)
            XCTAssertEqual(stderr.count, 262_144)
            exited.fulfill()
        }
        wait(for: [exited], timeout: 5)
    }

    func testFallbackKillsProcessThatIgnoresTerminate() throws {
        let process = Process()
        let ready = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; printf R; while :; do :; done"]
        process.standardOutput = ready
        let exited = expectation(description: "unresponsive child killed")
        process.terminationHandler = { child in
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            exited.fulfill()
        }
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        XCTAssertEqual(try ready.fileHandleForReading.read(upToCount: 1), Data("R".utf8))
        terminateWithEscalation(process, grace: .milliseconds(100))
        wait(for: [exited], timeout: 5)
    }
}
