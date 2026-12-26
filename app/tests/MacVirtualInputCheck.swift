import Foundation
import CoreAudio
import AudioToolbox

// Local timing check. Only opens BlackHole input. Prints peak envelope, never stores PCM.
final class Probe {
    let lock = NSLock()
    var blocks = [Int]()
    var t = 0.0
    func accept(_ samples: UnsafeRawBufferPointer) {
        var maxLevel = 0
        for sample in samples.bindMemory(to: Int16.self) { maxLevel = max(maxLevel, abs(Int(sample))) }
        lock.lock()
        if blocks.isEmpty { t = ProcessInfo.processInfo.systemUptime }
        blocks.append(maxLevel)
        lock.unlock()
    }
}
guard let loop=MicHardware.loopback else { fatalError("no BlackHole") }
let probe=Probe()
let start=ProcessInfo.processInfo.systemUptime
let wall=Date().timeIntervalSince1970
print("OPEN")
fflush(stdout)
let reader=try MicCapture(uid:MicHardware.uid(loop)) {probe.accept($0)}
let open=ProcessInfo.processInfo.systemUptime
print("START")
fflush(stdout)
Thread.sleep(forTimeInterval: Double(CommandLine.arguments[1])!)
reader.stop()
print("epoch=\(wall) opened_ms=\(Int((open-start)*1000)) firstCallback_ms=\(Int((probe.t-start)*1000))")
print("levels=\(probe.blocks.map{String($0)}.joined(separator:","))")
