// Compiled with AppController.swift so the test can drive the normal helper-message path.
extension AppController {
    private func checkMicDemand() {
        for route: UInt8 in 0...3 {
            for readers: UInt8 in 0...3 {
                var gate = MicDemandGate()
                gate.update(onDemand:true,route:route,listeners:readers,running:false,hasSamples:false,now:0)
                precondition(gate.delivery == route & readers)
                precondition(gate.phase == (gate.delivery != 0 ? .starting : .idle))
                gate.update(onDemand:false,route:route,listeners:readers,running:true,hasSamples:true,now:1)
                precondition(gate.delivery == route && gate.phase == .live)
            }
        }
        var g = MicDemandGate()
        func step(_ seconds:Double, _ clients:UInt8, route:UInt8 = 3, samples:Bool = true) {
            g.update(onDemand:true,route:route,listeners:clients,running:samples,hasSamples:samples,now:seconds)
        }
        step(0,1)
        precondition(g.phase == .live && g.delivery == 1)
        step(1,0)
        step(6.99,0)
        precondition(g.phase == .grace && g.delivery == 0)
        step(7,2)
        precondition(g.phase == .live && g.delivery == 2)
        step(8,0)
        step(14,0)
        precondition(g.phase == .idle)
        g.warm(now:15)
        step(15,0,samples:false)
        precondition(g.phase == .starting && g.delivery == 0)
        step(16,0)
        precondition(g.phase == .primed && g.delivery == 0)
        precondition(g.header(route:3,onDemand:true,audio:false) == 75)
        step(25,0)
        precondition(g.phase == .idle)
        g.warm(now:26)
        step(26,0)
        step(27,3,route:0)
        precondition(g.phase == .idle && g.delivery == 0)
        step(28,0,samples:false)
        precondition(g.phase == .idle)
        print("PASS demand on each route, grace cutoff, immediate mute, no delivery while primed and timeout")
        func hover(_ now: Double, _ side: UInt8, route: UInt8 = 3, enabled: Bool = true,
                   samples: Bool = true, readers: UInt8 = 0) {
            g.update(onDemand:true, route:route, listeners:readers, running:samples, hasSamples:samples,
                     now:now, hover:side, hoverEnabled:enabled)
            precondition(g.delivery == route & readers)
        }
        hover(30,2,route:1,samples:false)
        precondition(g.phase == .idle)
        hover(31,2,enabled:false,samples:false)
        precondition(g.phase == .idle)
        hover(32,2,samples:false)
        precondition(g.phase == .starting)
        hover(33,2)
        precondition(g.phase == .primed)
        precondition(g.header(route:3,onDemand:true,audio:false,allowHover:true) == 203)
        precondition(g.header(route:1,onDemand:true,audio:false,allowHover:true) == 73)
        precondition(g.header(route:3,onDemand:false,audio:true,allowHover:true) == 71)
        hover(34,0)
        hover(35,0)
        precondition(g.phase == .primed)
        hover(35.3,0)
        precondition(g.phase == .idle)
        hover(37,1)
        hover(47,1)
        hover(48,1,samples:false)
        precondition(g.phase == .idle)
        hover(49,0,samples:false)
        hover(50,2)
        hover(51,0)
        hover(51.1,0,readers:2)
        precondition(g.phase == .live)
        hover(52,0)
        hover(53,2)
        hover(54,0)
        hover(56,0)
        precondition(g.phase == .grace)
        hover(58,0)
        precondition(g.phase == .idle)
        hover(59,2)
        hover(60,2,enabled:false)
        precondition(g.phase == .idle)
        hover(61,1)
        hover(62,1,route:0)
        precondition(g.phase == .idle)
        hover(63,2)
        g.warm(now:64)
        hover(65,0)
        hover(67,0)
        precondition(g.phase == .primed)
        hover(74,0)
        precondition(g.phase == .idle)
        hover(75,2)
        hover(76,0,readers:2)
        hover(79,0)
        hover(79.25,2)
        precondition(g.phase == .grace)
        hover(85,2)
        hover(86,2,samples:false)
        precondition(g.phase == .idle)
        hover(87,0,samples:false)
        hover(88,2,samples:false)
        precondition(g.phase == .starting)
        print("PASS hover entry, handoff, expiry, side gating, mute, manual warm and v3 opt-in")
    }

    // No live microphone or real pairing data. Interrupted starts must not outlive a stop.
    private func checkMicResume() async throws {
        let suite = "lankvm.test.mic.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let target = LanKvmTarget(host: "127.0.0.1", port: 7681, token: "test")
        let fp = String(repeating: "A", count: 64)
        let other = String(repeating: "B", count: 64)
        let saved = MicResumePlan(host: target.host, port: target.port, fingerprint: fp,
                                  sourceUID: suite, sourceName: "test mic", mode: .both,
                                  manualWindows: false, muted: true)
        precondition(MicResumePlan.load(from: defaults) == nil)
        precondition(saved.matches(target, advertised: fp, pinned: fp))
        precondition(!saved.matches(target, advertised: other, pinned: fp))
        precondition(!saved.matches(target, advertised: fp, pinned: nil))
        precondition(!saved.matches(target, advertised: other, pinned: other))
        var different = target
        different.host = "localhost"
        precondition(!saved.matches(different, advertised: fp, pinned: fp))
        different = target
        different.port += 1
        precondition(!saved.matches(different, advertised: fp, pinned: fp))

        let fresh = MicControl(defaults: defaults)
        precondition(!fresh.onDemand && !fresh.hoverEnabled)
        fresh.connected(target, fingerprint: fp, supportsDemand: true)
        if MacMicActivity.supported {
            fresh.toggleOnDemand()
            precondition(MicControl(defaults: defaults).onDemand)
            fresh.toggleHover()
            precondition(MicControl(defaults: defaults).hoverEnabled)
            fresh.toggleOnDemand()
            precondition(!fresh.onDemand && MicControl(defaults: defaults).hoverEnabled)
        }
        fresh.connected(target, fingerprint: fp)
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(!fresh.enabled && fresh.error.isEmpty)
        MicResumePlan.save(saved, to: defaults)
        defaults.set(fp, forKey: "micPin.\(target.host).\(target.port)")
        let mic = MicControl(defaults: defaults)
        precondition(mic.mode == .both && mic.muted && mic.route == 0)
        mic.setSuspended(true)
        mic.connected(target, fingerprint: other)
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(!mic.enabled && mic.error.isEmpty)
        mic.setSuspended(false)
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(!mic.enabled && mic.error.contains("配对码"))
        mic.disconnect()
        precondition(MicResumePlan.load(from: defaults) == saved)
        mic.change(.manual, windows: true)
        let relaunched = MicControl(defaults: defaults)
        precondition(relaunched.mode == .manual && relaunched.manualWindows && relaunched.muted)
        relaunched.connected(target, fingerprint: other)
        relaunched.stop()
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(!relaunched.enabled && relaunched.error.isEmpty && !relaunched.muted)
        precondition(MicResumePlan.load(from: defaults) == nil)
        print("PASS opt-in, pinned receiver, lock, wake, muted reconnect, manual side and cancelled resume")
    }

    func checkRelay(port: Int) async throws {
        checkMicDemand()
        try await checkMicResume()
        for m in MicMode.allCases {
            for remote in [true,false] {
                for manual in [true,false] {
                    let expected: UInt8 = m == .both ? 3 : (m == .manual ? manual : remote) ? 2 : 1
                    precondition(m.route(windowsActive:remote,manualWindows:manual,muted:false) == expected)
                    precondition(m.route(windowsActive:remote,manualWindows:manual,muted:true) == 0)
                }
            }
        }
        let receiver = LanKvmTarget(host: "127.0.0.1", port: port, token: "fixture-only")
        let found = await Discovery.identify(host: receiver.host, port: port)
        precondition(found?.machine == "fixture")
        _ = try await client.probe(receiver)
        target = receiver
        connected = true
        active = true
        lockReturn = false

        func deliver(_ line: String) { handleHelperData(Data(line.utf8)) }
        func pause(_ milliseconds: UInt64) async throws {
            try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
        }
        deliver(#"{"type":"key","vk":162,"down":true}"#)
        flushInput()
        try await pause(10)
        deliver(#"{"type":"key","vk":162,"down":false}"#)
        deliver(#"{"type":"active","active":false}"#)
        try await pause(220)
        precondition(inputQueue.isEmpty && httpInput == nil)

        client.openStream()
        for _ in 0..<100 where !client.streamReady { try await pause(10) }
        precondition(client.streamReady)
        deliver(#"{"type":"active","active":true}"#)
        consumeHelperOutput(try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
        flushInput()
        let defaults = UserDefaults.standard
        let previousWheelSetting = defaults.object(forKey: "reverseWindowsWheel")
        defer { defaults.set(previousWheelSetting, forKey: "reverseWindowsWheel") }
        reverseWindowsWheel = true
        func scroll(_ delta: Int, horizontal: Bool = false) {
            deliver("{\"type\":\"wheel\",\"delta\":\(delta),\"horizontal\":\(horizontal)}")
        }
        scroll(120)
        scroll(-240)
        scroll(120, horizontal: true)
        toggleWheelDirection()
        precondition(defaults.object(forKey: "reverseWindowsWheel") as? Bool == false)
        scroll(120)
        scroll(-240)
        scroll(-120, horizontal: true)
        deliver(#"{"type":"active","active":false}"#)
        scroll(120)
        deliver(#"{"type":"active","active":true}"#)
        deliver(#"{"type":"mouse","kind":"down","button":"right"}"#)
        for _ in 0..<2000 {
            deliver(#"{"type":"mouse","kind":"move","dx":2,"dy":-1}"#)
        }
        precondition(inputQueue.count < maxBatchEvents)
        deliver(#"{"type":"mouse","kind":"up","button":"right"}"#)
        for _ in 0..<50 {
            deliver(#"{"type":"mouse","kind":"move","dx":3,"dy":-2}"#)
        }
        deliver(#"{"type":"active","active":false}"#)
        try await pause(100)
        // The wrapper gives this controller a private pasteboard. Exercise a paste
        // ahead of upload confirmation, then a second one cancelled on return.
        clipboardProcess = Process()
        for action in ["ack", "return", "move"] {
            deliver(#"{"type":"active","active":true}"#)
            pasteboard.clearContents()
            precondition(pasteboard.setString("paste-guard", forType: .string))
            acknowledgedClipboard = pasteboard.changeCount - 1
            for (vk, down) in [(162,true),(86,true),(86,false),(162,false)] {
                queueInput(["type":"key","vk":vk,"down":down])
            }
            flushInput()
            try await pause(25)
            precondition(inputQueue.first?["pasteChange"] as? Int == pasteboard.changeCount)
            if action == "move" {
                deliver(#"{"type":"mouse","kind":"move","dx":7,"dy":2}"#)
            } else if action == "return" {
                deliver(#"{"type":"active","active":false}"#)
            } else {
                acknowledgedClipboard = pasteboard.changeCount
                flushInput()
            }
            try await pause(25)
            precondition(inputQueue.isEmpty)
        }
        clipboardProcess = nil
        pasteboard.releaseGlobally()
        disconnect()
        deliver(#"{"type":"mouse","kind":"down","button":"left"}"#)
        deliver(#"{"type":"edgeEnter","side":"right","ratio":0.5}"#)
        precondition(inputQueue.isEmpty && !connected && !active)
        try await pause(180)
    }
}
