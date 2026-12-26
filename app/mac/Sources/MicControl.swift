import AppKit
import AVFoundation
import CoreAudio

/// Saved only after the user opts in during a working, paired session.
/// Do not use the default input or a new receiver on an unattended retry.
struct MicResumePlan: Codable, Equatable {
    let host: String
    let port: Int
    let fingerprint: String
    let sourceUID: String
    let sourceName: String
    var mode: MicMode
    var manualWindows: Bool
    var muted: Bool

    func matches(_ target: LanKvmTarget, advertised: String, pinned: String?) -> Bool {
        host == target.host && port == target.port && !sourceUID.isEmpty &&
            fingerprint.count == 64 && fingerprint.allSatisfy(\.isHexDigit) &&
            advertised == fingerprint && pinned == fingerprint
    }

    private static let key = "micResumePlan"
    static func load(from defaults: UserDefaults) -> MicResumePlan? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: data)
    }
    static func save(_ plan: Self?, to defaults: UserDefaults) {
        if let plan, let data = try? PropertyListEncoder().encode(plan) {
            defaults.set(data, forKey: key)
        } else { defaults.removeObject(forKey: key) }
    }
}

@MainActor
final class MicControl: NSObject {
    private let defaults: UserDefaults
    private var plan: MicResumePlan? {
        didSet { MicResumePlan.save(plan, to: defaults) }
    }
    private var retry: Task<Void, Never>?
    private var retryDelay: UInt64 = 2
    private var suspended = false
    private var sourceUID = ""
    private var pipe: MicPipe?
    private var attempt = UUID()
    private(set) var enabled = false
    private(set) var ready = false
    private(set) var muted = false
    private(set) var manualWindows = false
    private(set) var mode: MicMode
    private var remote = false
    private(set) var error = ""
    private var sourceName = ""
    private var meter: NSMenuItem?
    private var target: LanKvmTarget?
    private var fingerprint = ""
    private var supportsDemand = false
    private var supportsHover = false
    private let localHover = LocalMicHover()
    private(set) var hoverEnabled: Bool
    private(set) var onDemand: Bool
    private var phase: MicDemandGate.Phase = .idle
    private var delivery: UInt8 = 0
    var onChange: (() -> Void)?
    var onLevel: ((Double) -> Void)?
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        onDemand = defaults.bool(forKey: "micOnDemand")
        hoverEnabled = defaults.bool(forKey: "micHoverEnabled")
        let saved = MicResumePlan.load(from: defaults)
        plan = saved
        mode = saved?.mode ?? MicMode(rawValue: defaults.string(forKey: "micMode") ?? "") ?? .both
        manualWindows = saved?.manualWindows ?? false
        muted = saved?.muted ?? false
    }

    var route: UInt8 { mode.route(windowsActive: remote, manualWindows: manualWindows, muted: muted) }
    var badge: String {
        guard enabled else { return "" }
        if !ready { return " …" }
        if onDemand && !muted {
            switch phase {
            case .idle: return " 待机"
            case .starting: return " 启动中"
            case .primed: return " 就绪"
            case .grace: return " 等待"
            case .live: return [""," Mac"," Win"," 双端"][Int(delivery)]
            }
        }
        return [" 静音"," Mac"," Win"," 双端"][Int(route)]
    }
    var title: String {
        if !enabled && plan != nil {
            if suspended { return "话筒 · 已暂停" }
            if target == nil { return "话筒 · 等待重连" }
            return retry == nil ? "话筒 · 需检查" : "话筒 · 等待恢复"
        }
        if !enabled { return "话筒共享" + (error.isEmpty ? "" : " · 需检查") }
        if !ready { return "话筒 · 正在连接…" }
        let selected = ["已静音","仅 Mac","仅 Windows","双端共享"][Int(route)]
        if onDemand && !muted {
            switch phase {
            case .idle: return "话筒 · 按需待机 · " + selected
            case .starting: return "话筒 · 启动中，请稍候"
            case .primed: return "话筒 · 已就绪，可以开始录音"
            case .grace: return "话筒 · 即将待机"
            case .live: return "话筒 · " + ["","Mac 收音","Windows 收音","双端收音"][Int(delivery)]
            }
        }
        return "话筒 · " + selected
    }
    private func source() -> AudioObjectID? {
        let devices = MicHardware.inputs()
        if let selected = plan?.sourceUID ?? defaults.string(forKey: "micSource") {
            return devices.first { MicHardware.uid($0) == selected }
        }
        let current = MicHardware.defaultInput
        return devices.contains(current) ? current : nil
    }
    func connected(_ newTarget: LanKvmTarget, fingerprint: String, supportsDemand: Bool = false,
                   supportsHover: Bool = false) {
        if target != nil { disconnect() }
        target = newTarget
        self.fingerprint = fingerprint
        self.supportsDemand = supportsDemand
        self.supportsHover = supportsHover && supportsDemand
        scheduleResume()
        onChange?()
    }
    func disconnect() {
        target = nil
        remote = false
        fingerprint = ""
        releaseAudio()
    }
    func setSuspended(_ value: Bool) {
        guard value != suspended else { return }
        suspended = value
        if value { releaseAudio() }
        else {
            scheduleResume()
            onChange?()
        }
    }
    private func scheduleResume(afterFailure: Bool = false) {
        guard plan != nil, target != nil, !suspended, !enabled, retry == nil else { return }
        let delay = afterFailure ? retryDelay : 0
        retryDelay = afterFailure ? min(retryDelay * 2, 30) : 2
        retry = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            guard self.plan != nil else { return }
            await self.start()
        }
    }
    func cursor(windows: Bool) {
        guard remote != windows else { return }
        remote = windows
        if enabled && mode == .follow { updateRoute() }
        else { refreshLocalHover() }
    }
    func change(_ newMode: MicMode, windows: Bool? = nil) {
        if let destination = windows { manualWindows = destination }
        else if newMode == .manual && mode != .manual { manualWindows = remote }
        mode = newMode
        defaults.set(mode.rawValue, forKey: "micMode")
        updateRoute()
    }
    private func updateRoute() {
        if var saved = plan {
            saved.mode = mode
            saved.manualWindows = manualWindows
            saved.muted = muted
            if saved != plan { plan = saved }
        }
        pipe?.setRoute(route)
        refreshLocalHover()
        onChange?()
    }
    private func refreshLocalHover() {
        if ready && hoverEnabled && onDemand && !remote && route & 1 != 0, let pipe {
            localHover.start { [weak pipe] value in pipe?.localHover(value) }
        } else { localHover.stop() }
    }
    func hotkey(_ name: String) {
        guard enabled else { return }
        if name == "mute" { toggleMute() }
        if name == "warm" { warm() }
        if name == "switch" {
            let next = mode == .manual ? !manualWindows : route != 2
            change(.manual, windows: next)
        }
    }
    @objc private func warm() {
        guard onDemand && ready && !muted else { return }
        pipe?.warm()
    }
    @objc func toggleMute() {
        guard enabled else { return }
        muted.toggle()
        updateRoute()
    }

    // A user stop disarms automatic recovery. Link loss and sleep only release audio.
    func stop() {
        plan = nil
        releaseAudio()
    }
    private func releaseAudio(_ message: String = "", retryable: Bool = false) {
        retry?.cancel()
        retry = nil
        attempt = UUID()
        let hadAudio = enabled || pipe != nil
        enabled = false
        muted = plan?.muted ?? false
        ready = false
        phase = .idle
        delivery = 0
        localHover.stop()
        pipe?.stop()
        pipe = nil
        if hadAudio { MicHardware.restore() }
        error = message
        if retryable { scheduleResume(afterFailure: true) }
        onChange?()
    }

    @objc private func toggleResume() {
        if plan != nil {
            plan = nil
            if !ready { releaseAudio() } else { onChange?() }
            return
        }
        guard ready, let target, !sourceUID.isEmpty else { return }
        plan = MicResumePlan(host: target.host, port: target.port, fingerprint: fingerprint,
                             sourceUID: sourceUID, sourceName: sourceName, mode: mode,
                             manualWindows: manualWindows, muted: muted)
        onChange?()
    }

    @objc func toggleOnDemand() {
        guard onDemand || (supportsDemand && MacMicActivity.supported) else { return }
        onDemand.toggle()
        defaults.set(onDemand, forKey: "micOnDemand")
        pipe?.setOnDemand(onDemand)
        refreshLocalHover()
        onChange?()
    }
    @objc func toggleHover() {
        guard onDemand else { return }
        hoverEnabled.toggle()
        defaults.set(hoverEnabled, forKey: "micHoverEnabled")
        pipe?.setHoverEnabled(hoverEnabled)
        refreshLocalHover()
        onChange?()
    }
    @objc private func toggle() {
        if enabled { stop() }
        else { Task { await self.start() } }
    }

    func start() async {
        guard !enabled, !suspended else { return }
        retry?.cancel()
        retry = nil
        guard let target else { releaseAudio("请先连接 Windows"); return }
        if onDemand && (!supportsDemand || !MacMicActivity.supported) {
            releaseAudio("按需激活需要较新版本的 macOS 和 Windows 接收端 1.5.0"); return
        }
        let fp = fingerprint
        let key = "micPin.\(target.host).\(target.port)"
        let pinned = defaults.string(forKey: key)
        if let plan {
            guard plan.matches(target, advertised: fp, pinned: pinned) else {
                releaseAudio("接收端或配对码已改变，请取消自动恢复后手动核对"); return
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                releaseAudio("请允许 LanKvm 访问麦克风，再点「立即重试」"); return
            }
        }
        guard fp.count == 64, fp.allSatisfy({$0.isHexDigit}) else {
            releaseAudio("请先将 Windows 端更新至支持话筒的版本"); return
        }
        guard let id = source() else {
            let reason = plan.map { "等待 \($0.sourceName) 连接" } ?? "请在「选择话筒」中选择已连接的实体话筒"
            releaseAudio(reason, retryable: true); return
        }
        guard let out = MicHardware.loopback else { releaseAudio("需要在 Mac 安装 BlackHole 2ch", retryable: true); return }
        let inputUID = MicHardware.uid(id)
        guard !inputUID.isEmpty, plan == nil || inputUID == plan?.sourceUID else {
            releaseAudio("等待原话筒重新连接", retryable: true); return
        }
        sourceName = MicHardware.name(id)
        sourceUID = inputUID
        let ticket = UUID()
        attempt = ticket
        error = ""
        enabled = true
        onChange?()
        if pinned != fp {
            let alert = NSAlert()
            alert.messageText = "核对 Windows 话筒配对码"
            alert.informativeText = "请对照 Windows 接收窗口底部的配对码。\n\n\(fp.prefix(16))\n\n一致才允许共享。"
            alert.addButton(withTitle: "一致，允许共享")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            let confirmed = alert.runModal() == .alertFirstButtonReturn
            guard attempt == ticket else { return }
            guard confirmed else { releaseAudio(); return }
            defaults.set(fp, forKey: key)
        }
        if plan == nil {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard attempt == ticket else { return }
            guard granted else { releaseAudio("请在系统设置的「隐私与安全性 → 麦克风」中允许 LanKvm"); return }
        }
        do {
            let sender = try MicPipe(target: target, pin: fp, source: inputUID, loop: out, route: route,
                                     v2:supportsDemand, onDemand:onDemand,
                                     supportsHover:supportsHover, hoverEnabled:hoverEnabled)
            pipe = sender
            sender.onPhase = { [weak self] phase, destination in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.attempt == ticket else { return }
                    self.phase = phase
                    self.delivery = destination
                    if self.onDemand { self.onChange?() }
                }
            }
            sender.onReady = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.attempt == ticket else { return }
                    do {
                        try MicHardware.redirect(to: out)
                        self.ready = true
                        self.refreshLocalHover()
                        self.retryDelay = 2
                        self.onChange?()
                    } catch { self.releaseAudio(error.localizedDescription, retryable: true) }
                }
            }
            sender.onError = { [weak self] reason, retryable in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.attempt == ticket else { return }
                    self.releaseAudio(reason, retryable: retryable)
                }
            }
            sender.onLevel = { [weak self] level in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.attempt == ticket else { return }
                    self.setMeter(level)
                    self.onLevel?(level)
                }
            }
            sender.start(token: target.token)
        } catch { releaseAudio(error.localizedDescription) }
    }

    private func setMeter(_ peak: Double) {
        let count = min(12,Int(sqrt(peak)*16))
        meter?.title = "电平  " + String(repeating: "▰", count: count) + String(repeating: "▱", count: 12-count)
    }
    @objc private func chooseMode(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String, let m = MicMode(rawValue: name) else { return }
        change(m)
    }
    @objc private func chooseDevice(_ item: NSMenuItem) {
        guard !enabled, plan == nil else { return }
        defaults.set(item.representedObject as? String, forKey:"micSource")
        error = ""
        onChange?()
    }
    @objc private func chooseSide(_ item: NSMenuItem) { change(.manual, windows: item.tag == 1) }
    @objc private func openPrivacy() {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
    func menuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        parent.submenu = menu
        @discardableResult func row(_ label: String, _ action: Selector? = nil, _ checked: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title:label, action:action, keyEquivalent:"")
            item.target = self
            item.state = checked ? .on : .off
            item.isEnabled = action != nil
            menu.addItem(item)
            return item
        }
        let startTitle = plan == nil ? "开启话筒共享" : "立即重试"
        row(enabled ? "停止共享并恢复原输入" : startTitle, #selector(toggle)).isEnabled = target != nil && !suspended
        row("重连后自动恢复话筒共享", #selector(toggleResume), plan != nil).isEnabled = ready || plan != nil
        row("按需激活", #selector(toggleOnDemand), onDemand).isEnabled = onDemand || (supportsDemand && MacMicActivity.supported)
        if onDemand {
            row("应用录音时启动，结束 6 秒后释放话筒")
            row("悬停光影图像话筒时提前唤醒", #selector(toggleHover), hoverEnabled)
            if hoverEnabled && target != nil && !supportsHover { row("Windows 端悬停需要 LanKvm 1.5.1 或更高版本") }
            row("提前唤醒话筒     ⌃⌥⌘ I", #selector(warm)).isEnabled = ready && !muted && delivery == 0
            row("显示「就绪」后可直接录音，10 秒内有效")
        }
        if plan == nil && !ready { row("共享成功后可开启自动恢复") }
        if let plan, !enabled { row("仅恢复 \(plan.sourceName) → \(plan.host)") }
        if target == nil { row("请先连接 Windows") }
        if !error.isEmpty {
            row(error)
            if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
                row("打开麦克风权限…", #selector(openPrivacy))
            }
        }
        if enabled {
            row(sourceName)
            meter = row("电平")
            setMeter(0)
            row(muted ? "取消静音     ⌃⌥⌘ ." : "双端静音     ⌃⌥⌘ .", #selector(toggleMute),muted)
        } else { meter = nil }
        if !enabled && plan == nil {
            let pick = row("选择话筒")
            pick.isEnabled = true
            let list = NSMenu()
            let selected = defaults.string(forKey:"micSource")
            let system = NSMenuItem(title:"启用时的系统默认话筒",action:#selector(chooseDevice(_:)),keyEquivalent:"")
            system.state = selected == nil ? .on : .off
            system.target = self
            list.addItem(system)
            for id in MicHardware.inputs() {
                let item = NSMenuItem(title:MicHardware.name(id), action:#selector(chooseDevice(_:)), keyEquivalent:"")
                item.target = self
                item.representedObject = MicHardware.uid(id)
                item.state = selected == MicHardware.uid(id) ? .on : .off
                list.addItem(item)
            }
            pick.submenu = list
        }
        menu.addItem(.separator())
        for m in MicMode.allCases {
            row(m.title, #selector(chooseMode(_:)), m == mode).representedObject = m.rawValue
        }
        for (i, side) in ["仅 Mac","仅 Windows"].enumerated() {
            let item = row(side, #selector(chooseSide(_:)), mode == .manual && manualWindows == (i == 1))
            item.tag = i
            item.indentationLevel = 1
        }
        if enabled { row("切换收音端     ⌃⌥⌘ M") }
        menu.addItem(.separator())
        row("Mac 选 BlackHole 2ch · Windows 选 CABLE Output")
        return parent
    }
}
