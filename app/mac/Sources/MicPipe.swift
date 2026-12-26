import Foundation
import CoreAudio
import Network
import CryptoKit
import Security

/// Separately authenticated TLS socket; no mic bytes go through clipboard or input JSON.
final class MicPipe {
    let queue = DispatchQueue(label: "lankvm.mic", qos: .userInitiated)
    private let link: NWConnection
    private let callbacks = DispatchSemaphore(value: 5)
    private let sourceUID: String
    private let loopUID: String
    private let loopID: AudioObjectID
    private let version: UInt8
    private var v2: Bool { version >= 2 }
    private var onDemand: Bool
    private var hoverEnabled: Bool
    private var hoverMask: UInt8 = 0
    private var gate = MicDemandGate()
    private var listeners: UInt8 = 0
    private var captureID = UUID()
    private var hasSamples = false
    private var lastAudio = 0.0
    private var lastSent = 0.0
    private var monitor: DispatchSourceTimer?
    private var monitorMisses = 0
    var onPhase: ((MicDemandGate.Phase, UInt8) -> Void)?
    private var mic: MicCapture?
    private var local: LocalMicOutput?
    private var pending = Data()
    private var route: UInt8
    private var closed = false
    private var ready = false
    private var outstanding = 0
    private var lastAck = 0.0
    private var lastLevel = 0.0
    private var peak = 0
    private var watchdog: DispatchSourceTimer?
    var onReady: (() -> Void)?
    var onError: ((String, Bool) -> Void)?
    var onLevel: ((Double) -> Void)?

    init(target: LanKvmTarget, pin: String, source: String, loop: AudioObjectID, route: UInt8,
         v2: Bool, onDemand: Bool, supportsHover: Bool = false, hoverEnabled: Bool = false) throws {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: target.streamPort)),
              target.streamPort > 0, pin.count == 64 else { throw LanKvmError.message("请更新 Windows 接收端") }
        sourceUID = source
        loopID = loop
        loopUID = MicHardware.uid(loop)
        version = v2 ? (supportsHover ? 3 : 2) : 1
        self.hoverEnabled = hoverEnabled
        self.onDemand = onDemand
        self.route = route
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(t) as? [SecCertificate], let cert = chain.first else {
                complete(false); return
            }
            let hash = SHA256.hash(data: SecCertificateCopyData(cert) as Data)
            complete(hash.map { String(format: "%02X",$0) }.joined() == pin)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        link = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: NWParameters(tls: tls,tcp: tcp))
    }

    func start(token: String) {
        queue.async { [self] in
            guard !closed else { return }
            link.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.send(Data("LKM\(self.version) \(token)\n".utf8))
                    self.receive()
                case .failed, .cancelled:
                    self.fail("话筒加密连接失败，请核对 Windows 接收端和配对码")
                default: break
                }
            }
            lastAck = ProcessInfo.processInfo.systemUptime
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastAck > (self.ready ? 3.5 : 8) {
                    self.fail("话筒连接超时，请检查输入设备和 Windows 接收端")
                } else if self.mic != nil && now - self.lastAudio > 3 {
                    self.fail("话筒未返回数据，请检查连接")
                } else if self.ready {
                    let devices = MicHardware.devices.map(MicHardware.uid)
                    if !devices.contains(self.sourceUID) || !devices.contains(self.loopUID) {
                        self.fail("话筒或 BlackHole 已断开，已停止共享")
                    }
                }
            }
            timer.schedule(deadline: .now()+1, repeating: 0.6)
            watchdog = timer
            timer.resume()
            link.start(queue: queue)
        }
    }

    private func send(_ packet: Data) {
        lastSent = ProcessInfo.processInfo.systemUptime
        outstanding += 1
        link.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.outstanding -= 1
            if error != nil { self.fail("Windows 话筒连接已断开") }
        })
    }

    private func receive() {
        link.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] bytes, _, end, error in
            guard let self, !self.closed else { return }
            for code in bytes ?? Data() {
                switch code {
                case 6...8 where !self.ready && code == 5 + self.version: self.prepare()
                case 32...35 where self.ready && !self.v2: break
                case 64...67 where self.ready && self.v2 && (code < 66 || self.version == 3):
                    let allowed = self.onDemand && self.route & 2 != 0
                    let next = (self.listeners & 1) | (allowed ? (code & 1) << 1 : 0)
                    let hover = (self.hoverMask & 1) | (allowed && self.hoverEnabled ? code & 2 : 0)
                    if next != self.listeners || hover != self.hoverMask {
                        self.listeners = next
                        self.hoverMask = hover
                        self.updateCapture()
                    }
                case 0x11: self.fail("话筒配对被拒绝，请重新连接", retryable: false)
                case 0x12: self.fail("Windows 已停用接收或正被占用")
                case 0x13: self.fail("无法写入 VB-CABLE，请查看 Windows 接收端")
                default: self.fail("Windows 话筒协议不匹配", retryable: false)
                }
                if self.closed { return }
                self.lastAck = ProcessInfo.processInfo.systemUptime
            }
            if end || error != nil { self.fail("话筒连接已关闭，请查看 Windows 接收端") }
            else { self.receive() }
        }
    }

    private func prepare() {
        do { local = try LocalMicOutput(uid: loopUID) }
        catch { fail(error.localizedDescription); return }
        ready = true
        if v2 {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.schedule(deadline:.now(), repeating:.milliseconds(25), leeway:.milliseconds(3))
            monitor = timer
            timer.resume()
        }
        updateCapture()
        if !closed { onReady?() }
    }

    private func poll() {
        guard ready, !closed else { return }
        if onDemand && route & 1 != 0 {
            if let reading = MacMicActivity.reading(loopID) {
                monitorMisses = 0
                listeners = (listeners & 2) | (reading ? 1 : 0)
            } else {
                monitorMisses += 1
                if monitorMisses > 10 { fail("无法检测 Mac 虚拟话筒使用状态"); return }
            }
        } else { listeners &= 2 }
        updateCapture()
        let pollWindows = onDemand && route & 2 != 0 && listeners & 2 == 0
        if ProcessInfo.processInfo.systemUptime - lastSent >= (pollWindows ? 0.012 : 0.12) {
            heartbeat()
        }
    }

    private func header(audio: Bool) -> UInt8 {
        gate.header(route:route, onDemand:onDemand, audio:audio, allowHover:version == 3 && hoverEnabled)
    }

    private func heartbeat() {
        guard v2, !closed, outstanding < 5 else { return }
        send(Data([header(audio:false)]))
    }

    private func updateCapture() {
        guard ready, !closed else { return }
        let old = gate
        gate.update(onDemand:onDemand, route:route, listeners:listeners, running:mic != nil,
                    hasSamples:hasSamples, now:ProcessInfo.processInfo.systemUptime,
                    hover:hoverMask, hoverEnabled:hoverEnabled)
        if gate.delivery != old.delivery {
            pending.removeAll(keepingCapacity:true)
            if gate.delivery & 1 == 0 { local?.flush() }
            peak = 0
            onLevel?(0)
        }
        if old.phase != gate.phase || old.delivery != gate.delivery {
            onPhase?(gate.phase,gate.delivery)
            heartbeat()
        }
        if gate.phase == .idle {
            if mic != nil { stopCapture() }
        } else if mic == nil { beginCapture() }
    }

    private func stopCapture() {
        captureID = UUID()
        mic?.stop()
        mic = nil
        hasSamples = false
        pending.removeAll(keepingCapacity:true)
        peak = 0
    }

    private func beginCapture() {
        let ticket = captureID
        do {
            mic = try MicCapture(uid: sourceUID) { [weak self] bytes in
                guard let self, self.callbacks.wait(timeout: .now()) == .success else { return }
                let block = Data(bytes)
                self.queue.async {
                    defer { self.callbacks.signal() }
                    if !self.closed && ticket == self.captureID { self.consume(block) }
                }
            }
            lastAudio = ProcessInfo.processInfo.systemUptime
        } catch { fail(error.localizedDescription) }
    }

    private func consume(_ block: Data) {
        lastAudio = ProcessInfo.processInfo.systemUptime
        if !hasSamples && block.contains(where: { $0 != 0 }) {
            hasSamples = true
            updateCapture()
        }
        if v2 && gate.delivery == 0 { return }
        pending.append(block)
        while pending.count >= MicCapture.bytes {
            let pcm = Data(pending.prefix(MicCapture.bytes))
            pending.removeFirst(MicCapture.bytes)
            let delivery = gate.delivery
            if delivery & 1 != 0 {
                do { try local?.write(pcm) }
                catch { fail(error.localizedDescription); return }
            }
            if outstanding < 5 && (!v2 || delivery & 2 != 0) {
                var message = Data([v2 ? header(audio:true) : route])
                if delivery & 2 != 0 { message.append(pcm) }
                send(message)
            }
            if delivery != 0 {
                pcm.withUnsafeBytes { bytes in
                    for sample in bytes.bindMemory(to: Int16.self) { peak = max(peak,abs(Int(sample))) }
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastLevel >= 0.10 {
                onLevel?(Double(peak) / 32768)
                lastLevel = now
                peak = 0
            }
        }
    }

    func setRoute(_ next: UInt8) {
        queue.async {
            guard !self.closed else { return }
            self.route = next
            self.listeners &= next
            self.hoverMask &= next
            self.pending.removeAll(keepingCapacity: true)
            self.peak = 0
            self.updateCapture()
            if self.ready && !self.v2 && next & 2 == 0 { self.send(Data([next])) }
            if self.ready && self.v2 { self.heartbeat() }
        }
    }

    func setOnDemand(_ value: Bool) {
        queue.async {
            guard !self.closed, self.v2 else { return }
            self.onDemand = value
            self.listeners = 0
            self.hoverMask = 0
            if self.ready { self.poll(); self.heartbeat() }
        }
    }
    func setHoverEnabled(_ value: Bool) {
        queue.async {
            guard !self.closed else { return }
            self.hoverEnabled = value
            if !value { self.hoverMask = 0 }
            if self.ready { self.updateCapture(); self.heartbeat() }
        }
    }
    func localHover(_ value: Bool) {
        queue.async {
            guard self.ready, !self.closed, self.onDemand, self.hoverEnabled else { return }
            self.hoverMask = (self.hoverMask & 2) | (value ? self.route & 1 : 0)
            self.updateCapture()
        }
    }
    func warm() {
        queue.async {
            guard self.ready, !self.closed, self.onDemand, self.route != 0 else { return }
            self.gate.warm(now: ProcessInfo.processInfo.systemUptime)
            self.updateCapture()
        }
    }
    func stop() { queue.sync { finish() } }
    private func fail(_ error: String, retryable: Bool = true) {
        guard !closed else { return }
        finish()
        onError?(error, retryable)
    }
    private func finish() {
        closed = true
        watchdog?.cancel()
        monitor?.cancel()
        link.stateUpdateHandler = nil
        link.cancel()
        stopCapture()
        local?.stop(); local = nil
        pending = Data()
    }
}
