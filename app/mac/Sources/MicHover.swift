import AppKit
import ApplicationServices

/// An opt-in hit test for the local Guangying window. The Windows receiver
/// performs its own hit test and sends only a Boolean over the paired link.
@MainActor
final class LocalMicHover {
    private let worker = DispatchQueue(label:"lankvm.voice-button", qos:.userInitiated)
    private var timer: Timer?
    private var previous: CGPoint?
    private var movedAt = -Double.infinity
    private var pending = false
    private var matched = false
    private var lastHit = -Double.infinity
    private var observer: ((Bool) -> Void)?
    private var appPID: pid_t?
    private var generation = 0

    func start(_ report: @escaping (Bool) -> Void) {
        guard timer == nil else { return }
        observer = report
        previous = CGEvent(source:nil)?.location
        let t = Timer(timeInterval:0.05, repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode:.common)
        timer = t
    }
    func stop() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        generation += 1
        publish(false)
        observer = nil
        movedAt = -.infinity
        appPID = nil
    }
    private func publish(_ hit: Bool) {
        guard hit != matched else { return }
        matched = hit
        observer?(hit)
    }
    private var target: pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.xtapnow.guangying.canvas" else { return nil }
        return app.processIdentifier
    }
    private func poll() {
        guard let point = CGEvent(source:nil)?.location else { publish(false); return }
        let now = ProcessInfo.processInfo.systemUptime
        if point != previous { movedAt = now }
        previous = point
        if now - lastHit > 0.35 { publish(false) }
        guard now - movedAt < 11, let pid = target else { publish(false); return }
        guard !pending else { return }
        pending = true
        let ticket = generation
        let prepare = appPID != pid
        appPID = pid
        worker.async {
            let found = Self.hitTest(pid, point, prepare:prepare)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                guard self.generation == ticket else { return }
                let current = ProcessInfo.processInfo.systemUptime
                let hit = found && current - now < 0.35 && self.target == pid &&
                    CGEvent(source:nil)?.location == point
                if hit { self.lastHit = current }
                self.publish(hit)
            }
        }
    }

    private nonisolated static func hitTest(_ pid: pid_t, _ point: CGPoint, prepare: Bool) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        if prepare {
            // Electron publishes its web controls lazily to accessibility clients.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&element) == .success,
              var node = element else { return false }
        func value(_ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(node,key as CFString,&result) == .success ? result : nil
        }
        for _ in 0..<5 {
            AXUIElementSetMessagingTimeout(node, 0.12)
            if value(kAXRoleAttribute) as? String == kAXButtonRole {
                let voice = value(kAXTitleAttribute) as? String == "语音输入" ||
                    value(kAXDescriptionAttribute) as? String == "语音输入"
                return voice && value(kAXEnabledAttribute) as? Bool == true &&
                    value(kAXExpandedAttribute) as? Bool != true
            }
            guard let parent = value(kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            node = parent as! AXUIElement
        }
        return false
    }
}
