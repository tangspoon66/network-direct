import AppKit
import Foundation
import SystemConfiguration

final class DirectRelay {
    static let shared = DirectRelay()
    private let queue = DispatchQueue(label: "local.bilidirect.listener", attributes: .concurrent)
    private var proxyFD: Int32 = -1
    private var pacFD: Int32 = -1
    private var listeners: [DispatchSourceRead] = []
    private let domains = ["bilibili.com", "bilibili.tv", "bilivideo.com", "bilivideo.cn", "bilivideo.net", "biliapi.net", "biliapi.com", "bilicdn1.com", "hdslb.com", "nrd.nie.163.com"]

    func start() throws {
        guard proxyFD < 0 else { return }
        let p = try listen(port: 16555)
        do {
            let a = try listen(port: 16556)
            proxyFD = p; pacFD = a
            for (fd, isPAC) in [(p, false), (a, true)] {
                Thread.detachNewThread {
                    while true {
                        let client = accept(fd, nil, nil)
                        if client < 0 { break }
                        Thread.detachNewThread { self.handle(client, pac: isPAC) }
                    }
                }
            }
        } catch { close(p); throw error }
    }

    func stop() {
        listeners.forEach { $0.cancel() }; listeners.removeAll()
        if proxyFD >= 0 { shutdown(proxyFD, SHUT_RDWR); close(proxyFD) }; if pacFD >= 0 { shutdown(pacFD, SHUT_RDWR); close(pacFD) }
        proxyFD = -1; pacFD = -1
    }

    private func listen(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw relayError("无法创建本地监听端口") }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, Darwin.listen(fd, 64) == 0 else { close(fd); throw relayError("本地端口 \(port) 已被占用") }
        return fd
    }

    private func makeListener(_ fd: Int32, pac: Bool) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let client = accept(fd, nil, nil)
            if client >= 0 { DispatchQueue.global(qos: .userInitiated).async { self.handle(client, pac: pac) } }
        }
        source.setCancelHandler {}
        return source
    }

    // Read the current manual proxy settings each time the browser fetches PAC.
    // The PAC URL installed by this app does not replace these manual values.
    func proxyScript() -> String {
        let settings = (SCDynamicStoreCopyProxies(nil) as? [String: Any]) ?? [:]
        func string(_ value: Any) -> String {
            let data = try! JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed])
            return String(data: data, encoding: .utf8)!.dropFirst().dropLast().description
        }
        func proxy(_ prefix: String, _ kind: String) -> String? {
            guard (settings[prefix + "Enable"] as? NSNumber)?.boolValue == true,
                  let host = settings[prefix + "Proxy"] as? String,
                  let port = settings[prefix + "Port"] as? NSNumber,
                  port.intValue > 0, port.intValue <= 65535,
                  !host.contains(where: { $0.isWhitespace || $0 == ";" }),
                  !(host == "127.0.0.1" && port.intValue == 16555) else { return nil }
            return kind + " " + host + ":" + port.stringValue
        }
        let socks = proxy("SOCKS", "SOCKS5")
        let http = proxy("HTTP", "PROXY") ?? socks ?? "DIRECT"
        let https = proxy("HTTPS", "PROXY") ?? socks ?? "DIRECT"
        let exceptions = settings["ExceptionsList"] as? [String] ?? []
        let simple = (settings["ExcludeSimpleHostnames"] as? NSNumber)?.boolValue ?? false
        return """
        function FindProxyForURL(url,host){
          host=host.toLowerCase();
          var targets=\(string(domains));
          for(var i=0;i<targets.length;i++){
            if(host===targets[i]||dnsDomainIs(host,'.'+targets[i]))return 'PROXY 127.0.0.1:16555';
          }
          if(host==='localhost'||host==='127.0.0.1'||host==='::1')return 'DIRECT';
          if(\(simple ? "true" : "false")&&isPlainHostName(host))return 'DIRECT';
          var exceptions=\(string(exceptions));
          for(var j=0;j<exceptions.length;j++){
            if(shExpMatch(host,exceptions[j])||host===exceptions[j]||dnsDomainIs(host,'.'+exceptions[j]))return 'DIRECT';
          }
          return url.toLowerCase().indexOf('https:')===0?\(string(https)):\(string(http));
        }
        """
    }

    private func handle(_ client: Int32, pac: Bool) {
        defer { close(client) }
        setSocketOptions(client)
        guard let request = readHeader(client, max: 16_384) else { return }
        if pac {
            let body = proxyScript()
            guard request.hasPrefix("GET /proxy.pac ") else { sendAll(client, Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8)); return }
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            sendAll(client, Array(response.utf8)); return
        }
        let first = request.components(separatedBy: "\r\n").first ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 3, parts[0] == "CONNECT", let colon = parts[1].lastIndex(of: ":"), Int(parts[1][parts[1].index(after: colon)...]) == 443 else { sendAll(client, Array("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8)); return }
        let host = String(parts[1][..<colon]).lowercased()
        guard domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { sendAll(client, Array("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".utf8)); return }
        let upstream = socket(AF_INET, SOCK_STREAM, 0)
        guard upstream >= 0 else { return }; defer { close(upstream) }
        setSocketOptions(upstream)
        var addr = addrinfo(); addr.ai_family = AF_INET; addr.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &addr, &result) == 0, let info = result else { return }
        defer { freeaddrinfo(info) }
        guard Darwin.connect(upstream, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else { return }
        sendAll(client, Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        guard let header = readExact(client, 5) else { return }
        let length = Int(header[3]) << 8 | Int(header[4])
        guard header[0] == 22, length > 0, length <= 18_432, let body = readExact(client, length) else { return }
        let hostname = Array(host.utf8)
        if let at = body.firstRange(of: hostname) {
            let cut = at.lowerBound + max(1, hostname.count / 2)
            sendAll(upstream, recordBytes(header, Array(body[..<cut])) + recordBytes(header, Array(body[cut...])))
        } else { sendRecord(upstream, header, body) }
        bridge(client, upstream)
    }

    private func readHeader(_ fd: Int32, max: Int) -> String? {
        var bytes = [UInt8](); var chunk = [UInt8](repeating: 0, count: 2048)
        while bytes.count < max {
            let n = recv(fd, &chunk, 1, 0); if n <= 0 { return nil }
            bytes.append(contentsOf: chunk.prefix(n))
            if bytes.count >= 4 && Array(bytes.suffix(4)) == [13, 10, 13, 10] { return String(bytes: bytes, encoding: .ascii) }
        }
        return nil
    }
    private func readExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var result = [UInt8](); var buffer = [UInt8](repeating: 0, count: count)
        while result.count < count {
            let n = recv(fd, &buffer, count - result.count, 0); if n <= 0 { return nil }
            result.append(contentsOf: buffer.prefix(n))
        }
        return result
    }
    private func sendAll(_ fd: Int32, _ bytes: [UInt8]) {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }; var offset = 0
            while offset < bytes.count { let n = send(fd, base.advanced(by: offset), bytes.count-offset, 0); if n <= 0 { break }; offset += n }
        }
    }
    private func recordBytes(_ original: [UInt8], _ data: [UInt8]) -> [UInt8] {
        [original[0], original[1], original[2], UInt8((data.count >> 8) & 255), UInt8(data.count & 255)] + data
    }
    private func sendRecord(_ fd: Int32, _ original: [UInt8], _ data: [UInt8]) {
        sendAll(fd, recordBytes(original, data))
    }
    private func bridge(_ left: Int32, _ right: Int32) {
        let group = DispatchGroup()
        for (source, destination) in [(left, right), (right, left)] {
            group.enter()
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true { let n = recv(source, &buffer, buffer.count, 0); if n <= 0 { break }; self.sendAll(destination, Array(buffer.prefix(n))) }
                shutdown(destination, SHUT_WR); group.leave()
            }
        }
        if group.wait(timeout: .now() + 120) == .timedOut {
            shutdown(left, SHUT_RDWR); shutdown(right, SHUT_RDWR); group.wait()
        }
    }
    private func setSocketOptions(_ fd: Int32) {
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    private func relayError(_ message: String) -> NSError { NSError(domain: "BiliDirect", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var status: NSTextField!
    private var button: NSButton!
    private var running = false
    private var service = "Wi-Fi"
    private let stateURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/BiliDirectApp/previous.plist")
    private let pacURL = "http://127.0.0.1:16556/proxy.pac"

    func applicationDidFinishLaunching(_ notification: Notification) {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 210))
        status = NSTextField(labelWithString: "点击启动，让 B 站在当前网络直连。其他网站沿用系统手动代理。")
        status.frame = NSRect(x: 28, y: 126, width: 384, height: 44); status.lineBreakMode = .byWordWrapping
        button = NSButton(title: "启动", target: self, action: #selector(toggle)); button.frame = NSRect(x: 160, y: 65, width: 120, height: 36); button.bezelStyle = .rounded
        let note = NSTextField(labelWithString: "不需要 Speedcat。停止时会恢复此前的自动代理设置。")
        note.frame = NSRect(x: 28, y: 25, width: 384, height: 24); note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        content.addSubview(status); content.addSubview(button); content.addSubview(note)
        window = NSWindow(contentRect: content.frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "网络直连"; window.center(); window.contentView = content; window.makeKeyAndOrderFront(nil)
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let current = (try? run("/usr/sbin/networksetup", ["-getautoproxyurl", service])) ?? ""
            if current.contains(pacURL) {
                do {
                    try DirectRelay.shared.start()
                    running = true; button.title = "停止并恢复"
                    status.stringValue = "已恢复运行。B 站走本地直连，其余网站沿用系统手动代理。"
                } catch { button.title = "恢复代理设置"; status.stringValue = "无法恢复运行：\(error.localizedDescription)" }
            } else {
                button.title = "恢复代理设置"
                status.stringValue = "检测到上次会话记录，请先检查并恢复代理设置。"
            }
        }
        if CommandLine.arguments.contains("--start") && !running && !FileManager.default.fileExists(atPath: stateURL.path) { start() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) { if running { stop() } }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @objc private func toggle() {
        if running { stop() }
        else if FileManager.default.fileExists(atPath: stateURL.path) { recoverPrevious() }
        else { start() }
    }
    private func recoverPrevious() {
        do {
            let saved = NSDictionary(contentsOf: stateURL) ?? [:]
            let oldService = saved["service"] as? String ?? service
            let current = try run("/usr/sbin/networksetup", ["-getautoproxyurl", oldService])
            guard current.contains(pacURL) else { throw NSError(domain: "BiliDirect", code: 3, userInfo: [NSLocalizedDescriptionKey: "系统代理已被其他程序更改。为避免覆盖新设置，未执行恢复。"] ) }
            try restoreSavedSettings(saved)
            status.stringValue = "已恢复上次的代理设置，可以重新启动。"; button.title = "启动"
        } catch { status.stringValue = "恢复失败：\(error.localizedDescription)" }
    }
    private func restoreSavedSettings(_ saved: NSDictionary) throws {
        let oldURL = saved["url"] as? String ?? "(null)"
        let oldEnabled = saved["enabled"] as? Bool ?? false
        let oldService = saved["service"] as? String ?? service
        if oldURL != "(null)" { _ = try run("/usr/sbin/networksetup", ["-setautoproxyurl", oldService, oldURL]) }
        _ = try run("/usr/sbin/networksetup", ["-setautoproxystate", oldService, oldEnabled ? "on" : "off"])
        try? FileManager.default.removeItem(at: stateURL)
    }
    private func start() {
        do {
            if FileManager.default.fileExists(atPath: stateURL.path) { throw NSError(domain: "BiliDirect", code: 2, userInfo: [NSLocalizedDescriptionKey: "检测到未完成的旧会话。请先重启应用再试，或关闭系统中的自动代理配置。"] ) }
            try DirectRelay.shared.start()
            let previous = try run("/usr/sbin/networksetup", ["-getautoproxyurl", service])
            let oldURL = previous.components(separatedBy: "\n").first(where: { $0.hasPrefix("URL:") })?.replacingOccurrences(of: "URL: ", with: "") ?? "(null)"
            let enabled = previous.contains("Enabled: Yes")
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try NSDictionary(dictionary: ["service": service, "url": oldURL, "enabled": enabled]).write(to: stateURL)
            _ = try run("/usr/sbin/networksetup", ["-setautoproxyurl", service, pacURL])
            _ = try run("/usr/sbin/networksetup", ["-setautoproxystate", service, "on"])
            running = true; button.title = "停止并恢复"; status.stringValue = "已启动。刷新浏览器访问 B 站；B 站走本地直连，其余网站沿用系统手动代理。"
        } catch {
            DirectRelay.shared.stop()
            if FileManager.default.fileExists(atPath: stateURL.path) {
                button.title = "恢复代理设置"
                status.stringValue = "启动未完成：\(error.localizedDescription) 如代理已更改，请点击恢复。"
            } else { status.stringValue = "启动失败：\(error.localizedDescription)" }
        }
    }
    private func stop() {
        do {
            let saved = NSDictionary(contentsOf: stateURL) ?? [:]
            let oldService = saved["service"] as? String ?? service
            let current = try run("/usr/sbin/networksetup", ["-getautoproxyurl", oldService])
            guard current.contains(pacURL) else { throw NSError(domain: "BiliDirect", code: 3, userInfo: [NSLocalizedDescriptionKey: "系统代理已被其他程序更改。为避免覆盖新设置，暂未恢复；请在系统设置 > 网络 > Wi-Fi > 详细信息 > 代理中检查。"] ) }
            try restoreSavedSettings(saved)
            DirectRelay.shared.stop(); running = false; button.title = "启动"; status.stringValue = "已停止，之前的自动代理设置已恢复。"
        } catch { status.stringValue = "停止失败：\(error.localizedDescription)" }
    }
    private func run(_ path: String, _ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        try p.run(); let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        guard p.terminationStatus == 0 else { throw NSError(domain: "BiliDirect", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text.isEmpty ? "网络设置命令失败。" : text]) }
        return text
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
