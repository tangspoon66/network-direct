import Foundation

func require(_ value: Bool, _ message: String) { if !value { fatalError(message) } }
let host = "www.bilibili.com"
let payload = [UInt8](repeating: 42, count: 20_000) + Array(host.utf8) + [UInt8](repeating: 24, count: 20_000)
let wire = DirectRelay.splitHello(payload, host: host, version: [22,3,1])!
var offset = 0; var restored = [UInt8]()
while offset < wire.count {
    require(wire[offset] == 22, "record type")
    let count = Int(wire[offset+3]) << 8 | Int(wire[offset+4])
    require(count <= 16384, "record length")
    let record = Array(wire[(offset+5)..<(offset+5+count)])
    require(record.firstRange(of: Array(host.utf8)) == nil, "hostname was not split")
    restored += record; offset += 5 + count
}
require(restored == payload, "TLS payload was changed")
var a: [Int32] = [-1,-1]; var b: [Int32] = [-1,-1]
require(socketpair(AF_UNIX, SOCK_STREAM, 0, &a) == 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, &b) == 0, "socketpair")
let done = DispatchSemaphore(value: 0)
Thread.detachNewThread { DirectRelay.shared.bridge(a[1], b[1], idleSeconds: 1); done.signal() }
for _ in 0..<12 {
    var byte: UInt8 = 65; require(send(a[0], &byte, 1, 0) == 1, "send")
    var incoming: UInt8 = 0; require(recv(b[0], &incoming, 1, 0) == 1 && incoming == byte, "active tunnel lost data")
    Thread.sleep(forTimeInterval: 0.2)
}
shutdown(a[0], SHUT_WR)
var reply: UInt8 = 66; require(send(b[0], &reply, 1, 0) == 1, "half close reply")
var incoming: UInt8 = 0; require(recv(a[0], &incoming, 1, 0) == 1 && incoming == reply, "half close response lost")
shutdown(b[0], SHUT_WR)
require(done.wait(timeout: .now()+3) == .success, "tunnel did not exit")
for fd in a+b { close(fd) }
print("PASS: large TLS payload, hostname split, active tunnel beyond idle interval, half close")
