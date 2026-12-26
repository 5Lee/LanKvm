// Compiled alongside AppController.swift only for a supervised, two-machine test.
// Uses a real input, the installed receiver, and measures local loopback. No PCM is logged.
private final class LoopProbe {
    let lock = NSLock()
    var peak = 0
    var frames = 0
    func read(_ samples: UnsafeRawBufferPointer) {
        var p = 0
        for v in samples.bindMemory(to: Int16.self) { p = max(p,abs(Int(v))) }
        lock.lock(); frames += 1; peak = max(peak,p); lock.unlock()
    }
    func reset() -> String {
        lock.lock(); defer { lock.unlock() }
        let report = "local=\(peak) blocks=\(frames)"
        peak = 0; frames = 0
        return report
    }
}

extension AppController {
    func liveMicCheck() async {
        let old = microphone.mode
        let probe = LoopProbe()
        var reader: MicCapture?
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/LanKvm/microphone-test.log")
        try? FileManager.default.createDirectory(at:log.deletingLastPathComponent(),withIntermediateDirectories:true)
        var lines = ""
        func report(_ text: String) {
            let t = ISO8601DateFormatter()
            t.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            lines += t.string(from:Date())+" "+text+"\n"
            try? lines.write(to:log,atomically:true,encoding:.utf8)
        }
        func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds:ms*1_000_000) }
        report("waiting for existing pair")
        for _ in 0..<100 where !(connected && streamUp && trusted) { await wait(100) }
        report("connected=\(connected) stream=\(streamUp) trusted=\(trusted)")
        guard connected, let loop = MicHardware.loopback else { report("not ready");return }
        var srcPeak = 0.0
        microphone.onLevel = { srcPeak = max(srcPeak,$0) }
        defer {
            reader?.stop()
            microphone.onLevel = nil
            microphone.stop()
            sendHelper(["action":"return"])
            microphone.change(old)
            report("stopped, Mac input=\(MicHardware.name(MicHardware.defaultInput))")
        }
        microphone.change(.both)
        report("waiting for microphone permission")
        await microphone.start()
        for _ in 0..<120 where microphone.enabled && !microphone.ready { await wait(100) }
        guard microphone.ready else { report("FAILED "+microphone.error);return }
        do { reader = try MicCapture(uid:MicHardware.uid(loop)) { probe.read($0) } }
        catch { report("reader failed "+error.localizedDescription);return }
        report("ready default=\(MicHardware.name(MicHardware.defaultInput))")
        func observe(_ name: String, _ expected: UInt8) async {
            await wait(450)
            _ = probe.reset()
            srcPeak = 0
            report("start \(name) route=\(microphone.route) expected=\(expected) active=\(active)")
            await wait(2100)
            report("end \(name) source=\(Int(srcPeak * 32768)) \(probe.reset()) ready=\(microphone.ready) \(microphone.error)")
        }
        await observe("both",3)
        microphone.change(.manual,windows:false)
        await observe("manual-Mac",1)
        handleHelperData(Data(#"{"type":"micKey","action":"switch"}"#.utf8))
        await observe("manual-Windows",2)
        microphone.hotkey("mute")
        await observe("muted",0)
        microphone.hotkey("mute")
        microphone.change(.follow)
        sendHelper(["action":"activate"])
        await observe("follow-Windows",2)
        sendHelper(["action":"return"])
        await observe("follow-Mac",1)
        microphone.change(.both)
        await observe("both-again",3)
    }
}

extension AppController {
    func verifyRemoteStop() async {
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/LanKvm/microphone-gate.log")
        var lines = ""
        func info(_ text:String) {
            lines += Date().description + " " + text + "\n"
            try? lines.write(to:log,atomically:true,encoding:.utf8)
        }
        func pause() async {try? await Task.sleep(nanoseconds:100_000_000)}
        for _ in 0..<90 where !connected || !streamUp || !trusted { await pause() }
        let before = MicHardware.defaultInput
        let savedMode = microphone.mode
        info("connected \(connected) trusted \(trusted) default \(MicHardware.name(before))")
        defer {
            microphone.stop()
            microphone.change(savedMode)
            info("restored=\(before == MicHardware.defaultInput) transport=\(streamUp)")
        }
        func click(_ title:String) -> Bool {
            guard let menu = menu?.items.first(where:{$0.title.hasPrefix("话筒")})?.submenu,
                  let item=menu.items.first(where:{$0.title.hasPrefix(title)}), item.isEnabled else { return false }
            menu.performActionForItem(at: menu.index(of:item))
            return true
        }
        guard click("双端共享"),click("开启话筒共享") else {info("menu missing");return}
        for _ in 0..<60 where !microphone.ready {await pause()}
        info("start via menu=\(microphone.ready) input=\(MicHardware.name(MicHardware.defaultInput)) \(microphone.error)")
        guard microphone.ready else{return}
        for _ in 0..<85 where microphone.enabled { await pause() }
        info("remote stopped=\(!microphone.enabled) mac restored=\(MicHardware.defaultInput==before) keyboard remains=\(streamUp) \(microphone.error)")
        if microphone.enabled{return}
        for _ in 0..<24{ await pause() }
        guard click("开启话筒共享") else { info("restart missing");return }
        for _ in 0..<60 where !microphone.ready { await pause() }
        info("restarted via menu=\(microphone.ready) \(microphone.error)")
        guard microphone.ready else {return}
        for _ in 0..<10{await pause()}
        if click("双端静音") { info("mute from menu=\(microphone.muted) route=\(microphone.route)") }
        if click("停止共享") { info("manual stop from menu=\(!microphone.enabled)") }
    }
}
