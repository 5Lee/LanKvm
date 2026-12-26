import Foundation
import CoreAudio
import AudioToolbox

/// The real mic is selected by UID before redirecting the *default* input.
/// Neither queue uses the default playback device.
enum MicHardware {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let journal = "micPreviousInputUID"
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    static var devices: [AudioObjectID] {
        var query = address(kAudioHardwarePropertyDevices)
        var n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &query, 0, nil, &n) == noErr, n > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(n)/4)
        guard AudioObjectGetPropertyData(system, &query, 0, nil, &n, &ids) == noErr else { return [] }
        return ids
    }
    private static func property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var query = address(selector)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: ref))
        guard AudioObjectGetPropertyData(id, &query, 0, nil, &size, &ref) == noErr else { return "" }
        return ref?.takeRetainedValue() as String? ?? ""
    }
    static func uid(_ id: AudioObjectID) -> String { property(id, kAudioDevicePropertyDeviceUID) }
    static func name(_ id: AudioObjectID) -> String { property(id, kAudioObjectPropertyName) }
    static var loopback: AudioObjectID? {
        devices.first { name($0) == "BlackHole 2ch" && uid($0).lowercased().contains("blackhole") }
    }
    static var defaultInput: AudioObjectID {
        var query = address(kAudioHardwarePropertyDefaultInputDevice)
        var id: UInt32 = 0, size: UInt32 = 4
        AudioObjectGetPropertyData(system, &query, 0, nil, &size, &id)
        return id
    }
    static func inputs() -> [AudioObjectID] {
        devices.filter { id in
            var query = address(kAudioDevicePropertyStreams)
            query.mScope = kAudioObjectPropertyScopeInput
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &query, 0, nil, &size) == noErr, size > 0 else { return false }
            var transport = address(kAudioDevicePropertyTransportType)
            var type: UInt32 = 0
            size = 4
            return AudioObjectGetPropertyData(id, &transport, 0, nil, &size, &type) == noErr &&
                type != kAudioDeviceTransportTypeVirtual && type != kAudioDeviceTransportTypeAggregate &&
                !uid(id).isEmpty && !name(id).contains("BlackHole")
        }
    }
    @discardableResult static func select(_ id: AudioObjectID) -> Bool {
        var query = address(kAudioHardwarePropertyDefaultInputDevice), dest = id
        return AudioObjectSetPropertyData(system, &query, 0, nil, 4, &dest) == noErr
    }
    static func redirect(to id: AudioObjectID) throws {
        if defaultInput == id { return }
        let prior = uid(defaultInput)
        guard !prior.isEmpty else { throw LanKvmError.message("无法读取当前默认输入") }
        UserDefaults.standard.set(prior, forKey: journal)
        guard select(id) else { throw LanKvmError.message("无法选择 BlackHole 2ch") }
    }
    static func restore() {
        let settings = UserDefaults.standard
        guard let previous = settings.string(forKey: journal) else { return }
        let current = defaultInput
        guard current != kAudioObjectUnknown else { return }
        if current == loopback {
            // Bluetooth can return after the app and BlackHole at login. Keep
            // the original device until it can actually be restored.
            guard let device = devices.first(where: { uid($0) == previous }), select(device) else { return }
        }
        settings.removeObject(forKey: journal)
    }
}

enum MicMode: String, CaseIterable, Codable {
    case both, follow, manual
    var title: String {
        switch self {
        case .both: return "双端共享"
        case .follow: return "跟随鼠标"
        case .manual: return "手动切换"
        }
    }
    func route(windowsActive: Bool, manualWindows: Bool, muted: Bool) -> UInt8 {
        if muted { return 0 }
        switch self {
        case .both: return 3
        case .follow: return windowsActive ? 2 : 1
        case .manual: return manualWindows ? 2 : 1
        }
    }
}

private func pcmFormat() -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: 16000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
}
private func checkAudio(_ result: OSStatus, _ step: String) throws {
    if result != noErr { throw LanKvmError.message("\(step)失败（\(result)）") }
}
private func pinQueue(_ queue: AudioQueueRef, to uid: String) throws {
    guard !uid.isEmpty else { throw LanKvmError.message("找不到音频设备") }
    let str = uid as CFString
    try withExtendedLifetime(str) {
        var pointer = Unmanaged.passUnretained(str)
        try checkAudio(AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &pointer,
                                             UInt32(MemoryLayout.size(ofValue: pointer))), "指定音频设备")
    }
}

final class MicCapture {
    static let bytes = 640
    private var input: AudioQueueRef?
    private let consume: (UnsafeRawBufferPointer) -> Void
    init(uid: String, consume: @escaping (UnsafeRawBufferPointer) -> Void) throws {
        self.consume = consume
        var format = pcmFormat()
        try checkAudio(AudioQueueNewInput(&format, { ctx, queue, buffer, _, _, _ in
            guard let ctx else { return }
            let owner = Unmanaged<MicCapture>.fromOpaque(ctx).takeUnretainedValue()
            let n = Int(buffer.pointee.mAudioDataByteSize)
            if n > 0 { owner.consume(UnsafeRawBufferPointer(start: buffer.pointee.mAudioData, count: n)) }
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }, Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &input), "创建话筒输入")
        guard let input else { throw LanKvmError.message("没有输入设备") }
        do {
            try pinQueue(input, to: uid)
            for _ in 0..<5 {
                var b: AudioQueueBufferRef?
                try checkAudio(AudioQueueAllocateBuffer(input, UInt32(Self.bytes), &b), "分配输入缓存")
                try checkAudio(AudioQueueEnqueueBuffer(input, b!, 0, nil), "准备话筒")
            }
            try checkAudio(AudioQueueStart(input, nil), "启动话筒")
        } catch { stop(); throw error }
    }
    func stop() {
        if let input {
            AudioQueueStop(input, true)
            AudioQueueDispose(input, true)
            self.input = nil
        }
    }
    deinit { stop() }
}

final class LocalMicOutput {
    private let pool = NSLock()
    private var available = [AudioQueueBufferRef]()
    private var output: AudioQueueRef?
    private var started = false
    private var lastEnqueue = 0.0
    init(uid: String) throws {
        var format = pcmFormat()
        try checkAudio(AudioQueueNewOutput(&format, { ctx, _, buffer in
            guard let ctx else { return }
            let owner = Unmanaged<LocalMicOutput>.fromOpaque(ctx).takeUnretainedValue()
            owner.recycle(buffer)
        }, Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &output), "创建虚拟话筒")
        guard let output else { throw LanKvmError.message("没有虚拟话筒") }
        do {
            try pinQueue(output, to: uid)
            for _ in 0..<6 {
                var b: AudioQueueBufferRef?
                try checkAudio(AudioQueueAllocateBuffer(output, UInt32(MicCapture.bytes), &b), "分配本机缓存")
                available.append(b!)
            }
        } catch { stop(); throw error }
    }
    private func recycle(_ b: AudioQueueBufferRef) {
        pool.lock(); available.append(b); pool.unlock()
    }
    func write(_ data: Data) throws {
        guard let output, data.count == MicCapture.bytes else { return }
        pool.lock()
        let next = available.popLast()
        pool.unlock()
        guard let buffer = next else {
            // A stalled output can stop recycling buffers after a format change.
            if started && ProcessInfo.processInfo.systemUptime - lastEnqueue > 0.30 { flush() }
            return
        }
        data.copyBytes(to: buffer.pointee.mAudioData.assumingMemoryBound(to: UInt8.self), count: data.count)
        buffer.pointee.mAudioDataByteSize = UInt32(data.count)
        try checkAudio(AudioQueueEnqueueBuffer(output, buffer, 0, nil), "写入 BlackHole")
        lastEnqueue = ProcessInfo.processInfo.systemUptime
        if !started {
            try checkAudio(AudioQueueStart(output,nil), "启动 BlackHole")
            started = true
        }
    }
    func flush() {
        if started, let output { AudioQueueStop(output, true); started = false }
    }
    func stop() {
        if let output {
            flush()
            AudioQueueDispose(output, true)
            self.output = nil
        }
    }
    deinit { stop() }
}
