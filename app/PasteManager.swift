import AppKit
import ApplicationServices

protocol PasteTargetApplication: AnyObject {
    var processIdentifier: pid_t { get }
    var isTerminated: Bool { get }
}

extension NSRunningApplication: PasteTargetApplication {}

typealias PasteTarget = CapturedPasteTarget<NSRunningApplication>

struct CapturedPasteTarget<Application: PasteTargetApplication> {
    let application: Application

    init?(frontmost: Application?, ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) {
        guard let frontmost, frontmost.processIdentifier > 0,
              frontmost.processIdentifier != ownPID, !frontmost.isTerminated else { return nil }
        application = frontmost
    }

    func resolve(frontmostPID: pid_t?) -> Application? {
        guard !application.isTerminated, application.processIdentifier == frontmostPID else { return nil }
        return application
    }
}

struct ClipboardSnapshot {
    private let items: [[(NSPasteboard.PasteboardType, Data)]]

    fileprivate init?(from pasteboard: NSPasteboard) {
        var items: [[(NSPasteboard.PasteboardType, Data)]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var representations: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                representations.append((type, data))
            }
            items.append(representations)
        }
        self.items = items
    }

    fileprivate func restore(to pasteboard: NSPasteboard, ifUnchangedSince changeCount: Int) -> Bool {
        let restoredItems = items.map { representations in
            let item = NSPasteboardItem()
            for (type, data) in representations {
                item.setData(data, forType: type)
            }
            return item
        }
        guard pasteboard.changeCount == changeCount else { return false }
        let restoreCount = pasteboard.clearContents()
        guard !restoredItems.isEmpty else { return true }
        guard pasteboard.changeCount == restoreCount else { return false }
        return pasteboard.writeObjects(restoredItems)
    }
}

struct ClipboardRestore {
    private let snapshot: ClipboardSnapshot
    let changeCount: Int

    static func temporarilyWrite(
        _ text: String, to pasteboard: NSPasteboard, replacing previous: Self? = nil
    ) -> Self? {
        let before = pasteboard.changeCount
        let snapshot = previous.flatMap { $0.changeCount == before ? $0.snapshot : nil }
            ?? ClipboardSnapshot(from: pasteboard)
        guard let snapshot, pasteboard.changeCount == before else { return nil }
        let written = pasteboard.clearContents()
        guard pasteboard.changeCount == written else { return nil }
        guard pasteboard.setString(text, forType: .string) else {
            _ = snapshot.restore(to: pasteboard, ifUnchangedSince: written)
            return nil
        }
        let after = pasteboard.changeCount
        guard after == written else { return nil }
        return Self(snapshot: snapshot, changeCount: after)
    }

    @discardableResult
    func restore(to pasteboard: NSPasteboard) -> Bool {
        snapshot.restore(to: pasteboard, ifUnchangedSince: changeCount)
    }
}

func replacingUTF16Range(in value: String, range: NSRange, with text: String) -> String {
    let value = value as NSString
    let location = min(max(0, range.location), value.length)
    let length = min(max(0, range.length), value.length - location)
    var start = location
    var end = location + length

    func bisectsSurrogatePair(_ index: Int) -> Bool {
        index > 0 && index < value.length && (0xDC00...0xDFFF).contains(value.character(at: index))
    }

    if bisectsSurrogatePair(start) { start -= 1 }
    if length == 0 {
        end = start
    } else if bisectsSurrogatePair(end) {
        end += 1
    }
    return value.replacingCharacters(in: NSRange(location: start, length: end - start), with: text)
}

class PasteManager {
    static let shared = PasteManager()

    enum Result {
        case inserted
        case commandSent
        case notPasted
    }

    private var pendingRestore: ClipboardRestore?
    private var clipboardRestoreWorkItem: DispatchWorkItem?
    private let pasteboard: NSPasteboard
    private let clipboardRestoreDelay: TimeInterval = 1.5
    private let activationDelayMicros: useconds_t = 250_000
    private let focusRetryCount = 3
    private let focusRetryDelayMicros: useconds_t = 120_000

    private static let editableRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXTextAttachment",
        "AXWebArea",
        "AXSearchField",
        "AXScrollArea",
    ]

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func captureFrontmostApp() -> PasteTarget? {
        let target = PasteTarget(frontmost: NSWorkspace.shared.frontmostApplication)
        if let app = target?.application {
            VTTLogger.log(
                "captured frontmost app",
                ["name": app.localizedName ?? "unknown", "bundle": app.bundleIdentifier ?? "unknown", "pid": app.processIdentifier]
            )
        }
        return target
    }

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): kCFBooleanTrue] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    func setClipboard(text: String) -> Bool {
        clipboardRestoreWorkItem?.cancel()
        clipboardRestoreWorkItem = nil
        pendingRestore = nil
        pasteboard.clearContents()
        let written = pasteboard.setString(text, forType: .string)
        VTTLogger.log("clipboard set", ["chars": text.count, "written": written])
        return written
    }

    func paste(text: String, target: PasteTarget?) -> Result {
        guard let target, !target.application.isTerminated else {
            VTTLogger.log("paste skipped", ["reason": "no captured target"])
            return .notPasted
        }
        guard isAccessibilityTrusted() else {
            VTTLogger.log("permission missing", ["type": "accessibility"])
            requestAccessibility()
            return .notPasted
        }

        if focusedApplication(for: target) == nil {
            _ = target.application.activate(options: [.activateAllWindows])
            usleep(activationDelayMicros)
        }
        guard focusedApplication(for: target) != nil else {
            VTTLogger.log("paste skipped", ["reason": "captured target not frontmost"])
            return .notPasted
        }

        if let method = insertDirectly(into: target, text: text) {
            VTTLogger.log("paste success", ["method": method])
            return .inserted
        }

        guard sendCommandV(to: target, text: text) else {
            VTTLogger.log("paste skipped", ["reason": "could not send paste command"])
            return .notPasted
        }
        VTTLogger.log("paste command sent")
        return .commandSent
    }

    private func focusedApplication(for target: PasteTarget) -> NSRunningApplication? {
        target.resolve(frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    private func canInsert(into element: AXUIElement, target: PasteTarget) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success
            && focusedApplication(for: target)?.processIdentifier == pid
    }

    // MARK: - Direct AX insertion

    private func insertDirectly(into target: PasteTarget, text: String) -> String? {
        for attempt in 1...focusRetryCount {
            if attempt > 1 {
                usleep(focusRetryDelayMicros)
            }

            guard let app = focusedApplication(for: target) else { return nil }
            guard let element = focusedElement(in: app) else {
                VTTLogger.log("paste ax no focus", ["attempt": attempt])
                continue
            }

            if insertViaSelectedText(element, text: text, target: target) {
                return "ax_selected_text"
            }

            if insertViaValue(element, text: text, target: target) {
                return "ax_value"
            }

            // Try editable descendant (Terminal, some Electron views)
            if let child = firstEditableChild(of: element),
               insertViaSelectedText(child, text: text, target: target)
                || insertViaValue(child, text: text, target: target) {
                return "ax_descendant"
            }
        }
        return nil
    }

    private func focusedElement(in app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            guard CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
            return (focused as! AXUIElement)
        }

        let system = AXUIElementCreateSystemWide()
        var systemFocusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &systemFocusedRef) == .success,
              let systemFocused = systemFocusedRef else {
            return nil
        }

        guard CFGetTypeID(systemFocused) == AXUIElementGetTypeID() else { return nil }
        let element = systemFocused as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == app.processIdentifier else {
            return nil
        }
        return element
    }

    private func elementRole(_ element: AXUIElement) -> String? {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success else {
            return nil
        }
        return roleRef as? String
    }

    private func isEditable(_ element: AXUIElement) -> Bool {
        if let role = elementRole(element), Self.editableRoles.contains(role) {
            return true
        }

        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
            return true
        }

        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue {
            return true
        }

        return false
    }

    private func insertViaSelectedText(_ element: AXUIElement, text: String, target: PasteTarget) -> Bool {
        guard isEditable(element) else { return false }

        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue, canInsert(into: element, target: target) else {
            return false
        }

        let err = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        return err == .success
    }

    private func insertViaValue(_ element: AXUIElement, text: String, target: PasteTarget) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            return false
        }

        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let currentValue = valueRef as? String else {
            return false
        }

        let selection = selectedTextRange(in: element) ?? NSRange(location: currentValue.utf16.count, length: 0)
        let newValue = replacingUTF16Range(in: currentValue, range: selection, with: text)

        guard canInsert(into: element, target: target) else { return false }
        let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, newValue as CFTypeRef)
        return err == .success
    }

    private func firstEditableChild(of element: AXUIElement) -> AXUIElement? {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if isEditable(child) {
                return child
            }
            if let found = firstEditableChild(of: child) {
                return found
            }
        }
        return nil
    }

    private func selectedTextRange(in element: AXUIElement) -> NSRange? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let axValue = rangeRef, CFGetTypeID(axValue) == AXValueGetTypeID() else {
            return nil
        }

        let typedValue = axValue as! AXValue
        var range = CFRange()
        guard AXValueGetType(typedValue) == .cfRange,
              AXValueGetValue(typedValue, .cfRange, &range) else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    // MARK: - Cmd+V fallback

    private func sendCommandV(to target: PasteTarget, text: String) -> Bool {
        guard CGPreflightPostEventAccess(), focusedApplication(for: target) != nil else { return false }

        let source = CGEventSource(stateID: .hidSystemState)
        let vKeyCode: CGKeyCode = 9
        guard let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return false
        }

        guard let restore = ClipboardRestore.temporarilyWrite(text, to: pasteboard, replacing: pendingRestore),
              let app = focusedApplication(for: target), pasteboard.changeCount == restore.changeCount else {
            return false
        }

        cmdDown.flags = .maskCommand
        cmdUp.flags = .maskCommand
        cmdDown.postToPid(app.processIdentifier)
        cmdUp.postToPid(app.processIdentifier)
        scheduleClipboardRestore(restore)
        return true
    }

    func scheduleClipboardRestore(_ restore: ClipboardRestore) {
        clipboardRestoreWorkItem?.cancel()
        pendingRestore = restore
        let workItem = DispatchWorkItem { [weak self] in
            self?.restorePendingClipboardIfNeeded()
        }
        clipboardRestoreWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + clipboardRestoreDelay, execute: workItem)
    }

    func restorePendingClipboardIfNeeded() {
        clipboardRestoreWorkItem?.cancel()
        clipboardRestoreWorkItem = nil
        let restore = pendingRestore
        pendingRestore = nil
        restore?.restore(to: pasteboard)
    }
}
