import CoreAudio
import Foundation

/// Gate payloads separately from the lifetime of the physical input. A second
/// recording within the grace period can reuse the queue, never the old samples.
struct MicDemandGate {
    enum Phase: UInt8 { case idle, starting, live, grace, primed }
    static let graceSeconds = 6.0
    private var deadline: TimeInterval?
    private var warmUntil: TimeInterval?
    private var hovered: UInt8 = 0
    private var hoverUntil: TimeInterval?
    private var hoverSide: UInt8 = 0
    private(set) var delivery: UInt8 = 0
    private(set) var phase: Phase = .idle

    mutating func warm(now: TimeInterval) {
        if delivery == 0 { warmUntil = now + 10 }
    }

    mutating func update(onDemand: Bool, route: UInt8, listeners: UInt8,
                         running: Bool, hasSamples: Bool, now: TimeInterval,
                         hover: UInt8 = 0, hoverEnabled: Bool = false) {
        let wasDelivering = delivery != 0
        delivery = onDemand ? route & listeners : route
        if onDemand && delivery == 0 && running && wasDelivering {
            deadline = now + Self.graceSeconds
        }
        if !running || route == 0 || now >= (deadline ?? 0) { deadline = nil }
        // Only a fresh pointer entry may start a bounded warm-up. A button
        // collapses on click before the app's capture session becomes visible.
        // Allow a short handoff, without giving the hover any audio payload.
        let current: UInt8 = onDemand && hoverEnabled ? hover & route : 0
        let entered = current & ~hovered
        if delivery != 0 || !hoverEnabled || !onDemand || route & hoverSide == 0 {
            hoverUntil = nil
        }
        // Dismissing the recording panel exposes the button under a stationary
        // cursor. During the first second after recording it is already warm.
        let justStopped = (deadline ?? 0) > now + Self.graceSeconds - 1
        if delivery == 0 && entered != 0 && !justStopped {
            hoverSide = entered
            hoverUntil = now + 10
        } else if let end = hoverUntil, hovered & hoverSide != 0 && current & hoverSide == 0 {
            hoverUntil = min(end,now + 1.2)
        }
        hovered = current
        if !onDemand || route == 0 || delivery != 0 { warmUntil = nil }
        if !onDemand || delivery != 0 {
            deadline = nil
            phase = hasSamples ? .live : .starting
        } else {
            // Grace belongs to an actual recording. A hover cannot grant a
            // second grace period or cut short the first one.
            if now >= (warmUntil ?? 0) { warmUntil = nil }
            if now >= (hoverUntil ?? 0) { hoverUntil = nil }
            if warmUntil != nil || hoverUntil != nil {
                phase = hasSamples ? .primed : .starting
            } else { phase = deadline == nil ? .idle : .grace }
        }
    }

    func header(route: UInt8, onDemand: Bool, audio: Bool, allowHover: Bool = false) -> UInt8 {
        let watch: UInt8 = allowHover && onDemand && route & 2 != 0 ? 128 : 0
        return route | (audio ? 4 : 0) | (onDemand ? 8 : 0) | (phase.rawValue << 4) | watch
    }
}

enum MacMicActivity {
    static var supported: Bool {
        var query = address(kAudioHardwarePropertyProcessObjectList)
        return AudioObjectHasProperty(AudioObjectID(kAudioObjectSystemObject), &query)
    }
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector:selector, mScope:scope, mElement:kAudioObjectPropertyElementMain)
    }
    private static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var query = address(selector)
        var value: UInt32 = 0, size: UInt32 = 4
        return AudioObjectGetPropertyData(id, &query, 0, nil, &size, &value) == noErr ? value : nil
    }
    private static func list(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var query = address(selector,scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id,&query,0,nil,&size) == noErr else { return nil }
        if size == 0 { return [] }
        var ids = [AudioObjectID](repeating:0, count:Int(size/4))
        guard AudioObjectGetPropertyData(id,&query,0,nil,&size,&ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size/4)))
    }

    /// RunningSomewhere alone also reports playback. Confirm an active input
    /// client on BlackHole and ignore this process's own audio queues.
    static func reading(_ device: AudioObjectID) -> Bool? {
        if number(device,kAudioDevicePropertyDeviceIsRunningSomewhere) == 0 { return false }
        guard let processes = list(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyProcessObjectList) else { return nil }
        for p in processes where number(p,kAudioProcessPropertyIsRunningInput) == 1 {
            guard let pid = number(p,kAudioProcessPropertyPID), pid != UInt32(getpid()) else { continue }
            if list(p,kAudioProcessPropertyDevices,kAudioObjectPropertyScopeInput)?.contains(device) == true { return true }
        }
        return false
    }
}
