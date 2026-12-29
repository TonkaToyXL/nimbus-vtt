import AppKit
import XCTest
@testable import NimbusVTT

final class PasteManagerTests: XCTestCase {
    private final class TestApplication: PasteTargetApplication {
        let processIdentifier: pid_t = 100
        var isTerminated = false
    }

    func testUTF16InsertionAndSelectionReplacement() {
        XCTAssertEqual(replacingUTF16Range(in: "😀abc", range: NSRange(location: 2, length: 0), with: "X"), "😀Xabc")
        XCTAssertEqual(replacingUTF16Range(in: "😀abc", range: NSRange(location: 2, length: 2), with: "X"), "😀Xc")
        XCTAssertEqual(replacingUTF16Range(in: "a😀b", range: NSRange(location: 1, length: 2), with: "X"), "aXb")
    }

    func testUTF16ClampsInvalidRangesWithoutSplittingSurrogates() {
        XCTAssertEqual(replacingUTF16Range(in: "😀abc", range: NSRange(location: 2, length: Int.max), with: "X"), "😀X")
        XCTAssertEqual(replacingUTF16Range(in: "😀abc", range: NSRange(location: NSNotFound, length: 5), with: "X"), "😀abcX")
        XCTAssertEqual(replacingUTF16Range(in: "abc", range: NSRange(location: -2, length: -1), with: "X"), "Xabc")
        XCTAssertEqual(replacingUTF16Range(in: "😀abc", range: NSRange(location: 1, length: 0), with: "X"), "X😀abc")
        XCTAssertEqual(replacingUTF16Range(in: "😀abc", range: NSRange(location: 0, length: 1), with: "X"), "Xabc")
        XCTAssertEqual(replacingUTF16Range(in: "", range: NSRange(location: 10, length: 5), with: "X"), "X")
    }

    func testCapturingNimbusOrNoFrontmostAppReplacesPreviousTargetWithNil() {
        let application = TestApplication()
        let pid = application.processIdentifier
        var target = CapturedPasteTarget(frontmost: application, ownPID: pid + 1)
        XCTAssertNotNil(target)
        target = CapturedPasteTarget(frontmost: application, ownPID: pid)
        XCTAssertNil(target)
        target = CapturedPasteTarget(frontmost: application, ownPID: pid + 1)
        XCTAssertNotNil(target)
        target = CapturedPasteTarget(frontmost: nil, ownPID: pid + 1)
        XCTAssertNil(target)
    }

    func testOnlyCapturedApplicationCanResolveWhenFrontmost() throws {
        let application = TestApplication()
        let pid = application.processIdentifier
        let target = try XCTUnwrap(CapturedPasteTarget(frontmost: application, ownPID: pid + 1))
        XCTAssertIdentical(target.resolve(frontmostPID: pid), application)
        XCTAssertNil(target.resolve(frontmostPID: pid + 2))
        XCTAssertNil(target.resolve(frontmostPID: nil))
        application.isTerminated = true
        XCTAssertNil(target.resolve(frontmostPID: pid))
    }

    func testClipboardRestoresAllItemsAndRepresentations() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let binary = NSPasteboard.PasteboardType("app.nimbusvtt.test.binary")
        let first = NSPasteboardItem()
        XCTAssertTrue(first.setString("first", forType: .string))
        XCTAssertTrue(first.setData(Data([0, 1, 2]), forType: binary))
        let second = NSPasteboardItem()
        XCTAssertTrue(second.setString("second", forType: .string))
        XCTAssertTrue(second.setData(Data([3, 4]), forType: binary))
        XCTAssertTrue(pasteboard.writeObjects([first, second]))

        let restore = try XCTUnwrap(ClipboardRestore.temporarilyWrite("sample transcript", to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "sample transcript")
        XCTAssertTrue(restore.restore(to: pasteboard))

        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.map { $0.string(forType: .string) }, ["first", "second"])
        XCTAssertEqual(items.map { $0.data(forType: binary) }, [Data([0, 1, 2]), Data([3, 4])])
    }

    func testClipboardRestoresOriginallyEmptyState() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let restore = try XCTUnwrap(ClipboardRestore.temporarilyWrite("sample transcript", to: pasteboard))
        XCTAssertTrue(restore.restore(to: pasteboard))
        XCTAssertTrue(pasteboard.pasteboardItems?.isEmpty ?? true)
    }

    func testClipboardRestoreDoesNotOverwriteUserCopy() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let restore = try XCTUnwrap(ClipboardRestore.temporarilyWrite("sample transcript", to: pasteboard))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("latest user copy", forType: .string))
        XCTAssertFalse(restore.restore(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "latest user copy")
    }

    func testOverlappingTemporaryWritesRestoreOriginalClipboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.setString("original", forType: .string))
        let previous = try XCTUnwrap(ClipboardRestore.temporarilyWrite("first transcript", to: pasteboard))
        let latest = try XCTUnwrap(ClipboardRestore.temporarilyWrite("next transcript", to: pasteboard, replacing: previous))
        XCTAssertFalse(previous.restore(to: pasteboard))
        XCTAssertTrue(latest.restore(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testPendingClipboardRestoreFlushesImmediatelyOnQuitUnlessClipboardChanged() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let manager = PasteManager(pasteboard: pasteboard)
        XCTAssertTrue(pasteboard.setString("original", forType: .string))

        let restore = try XCTUnwrap(ClipboardRestore.temporarilyWrite("transcript", to: pasteboard))
        manager.scheduleClipboardRestore(restore)
        manager.restorePendingClipboardIfNeeded()
        XCTAssertEqual(pasteboard.string(forType: .string), "original")

        let nextRestore = try XCTUnwrap(ClipboardRestore.temporarilyWrite("next transcript", to: pasteboard))
        manager.scheduleClipboardRestore(nextRestore)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("new copy", forType: .string))
        manager.restorePendingClipboardIfNeeded()
        XCTAssertEqual(pasteboard.string(forType: .string), "new copy")
    }

    func testCompletionNotificationsUseOnlyFixedCopy() {
        let bodies = NotificationManager.TranscriptionCompletion.allCases.map(\.rawValue)
        XCTAssertEqual(bodies, ["Transcription complete", "Copied to clipboard"])
        XCTAssertFalse(bodies.contains { $0.contains("private dictated phrase") })
    }
}
