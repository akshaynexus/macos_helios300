// SPDX-License-Identifier: GPL-2.0-only
//
// RootSession: once-per-session privileged helper for the GUI app.
// On the first root action in a GUI launch, SessionPrivilegedRunner starts `helios-setup _root-session` once through
// OsascriptRunner + RootBootstrap (one macOS administrator prompt; no password is ever seen or stored by this app).
// The helper binds a root-owned-directory UNIX domain socket (0600, owned by the calling user), forks to background so
// osascript returns immediately, and verifies every request's peer PID, peer UID and 256-bit session token. Each command
// runs in a forked worker child (so RootLock, RootScratch and live log streaming work identically to a one-shot `_root`
// run). The helper exits automatically when the GUI quits (on shutdown() or within 1 s of parent exit) or after idle.
import Foundation

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

public struct RootSessionRequest: Codable, Equatable {
    public var token: String
    public var args: [String]?
    public var quit: Bool?

    public init(token: String, args: [String]? = nil, quit: Bool? = nil) {
        self.token = token
        self.args = args
        self.quit = quit
    }
}

public struct RootSessionResponse: Codable, Equatable {
    public var status: Int32
    public var text: String?

    public init(status: Int32, text: String? = nil) {
        self.status = status
        self.text = text
    }
}

public enum RootSessionCodec {
    public static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if let fh = FileHandle(forReadingAtPath: "/dev/urandom"),
            let data = try? fh.read(upToCount: 32), data.count == 32
        {
            bytes = Array(data)
            try? fh.close()
        } else {
            for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    static func makeSockAddr(_ path: String) -> (addr: sockaddr_un, len: socklen_t)? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<utf8.count { raw[i] = utf8[i] }
            raw[utf8.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        return (addr, len)
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    static func readLine(fd: Int32, maxBytes: Int = 65_536) -> Data? {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while out.count < maxBytes {
            let n = read(fd, &buf, min(buf.count, maxBytes - out.count))
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
            if out.contains(UInt8(ascii: "\n")) { break }
        }
        return out.isEmpty ? nil : out
    }
}

/// The root-side session server (`helios-setup _root-session ...`).
public enum RootSessionServer {
    public static let defaultIdleSeconds: TimeInterval = 1800

    public static func run(
        socketPath: String, parentPid: pid_t, allowedUid: uid_t, tokenFile: String,
        selfExecutable: String? = nil, idleSeconds: TimeInterval = defaultIdleSeconds,
        handler: @escaping ([String]) -> Int32
    ) -> Int32 {
        guard let token = readAndUnlinkToken(tokenFile) else { return 78 }
        guard let listenFd = bindSocket(path: socketPath, ownerUid: allowedUid) else { return 78 }
        defer {
            close(listenFd)
            unlink(socketPath)
        }
        var lastActivity = Date()
        while true {
            var pfd = pollfd(fd: listenFd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 1000)
            if ready < 0 {
                if errno == EINTR { continue }
                return 0
            }
            if ready == 0 {
                if parentExited(parentPid) || Date().timeIntervalSince(lastActivity) > idleSeconds { return 0 }
                continue
            }
            let clientFd = accept(listenFd, nil, nil)
            if clientFd < 0 { continue }
            lastActivity = Date()
            let shouldQuit = handleClient(
                clientFd, parentPid: parentPid, allowedUid: allowedUid, token: token,
                selfExecutable: selfExecutable, handler: handler)
            close(clientFd)
            if shouldQuit { return 0 }
        }
    }

    static func readAndUnlinkToken(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer {
            close(fd)
            unlink(path)
        }
        var buf = [UInt8](repeating: 0, count: 256)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        let s = String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count >= 32 ? s : nil
    }

    static func bindSocket(path: String, ownerUid: uid_t) -> Int32? {
        #if canImport(Darwin)
            let sockType = SOCK_STREAM
        #else
            let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_UNIX, sockType, 0)
        guard fd >= 0 else { return nil }
        unlink(path)
        guard let (addr, len) = RootSessionCodec.makeSockAddr(path) else {
            close(fd)
            return nil
        }
        var mutableAddr = addr
        let rc = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard rc == 0 else {
            close(fd)
            return nil
        }
        if geteuid() == 0 { _ = chown(path, ownerUid, 0) }
        _ = chmod(path, 0o600)
        guard listen(fd, 4) == 0 else {
            close(fd)
            unlink(path)
            return nil
        }
        return fd
    }

    static func parentExited(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return true }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    static func verifyPeer(fd: Int32, expectedPid: pid_t, expectedUid: uid_t) -> Bool {
        #if canImport(Darwin)
            var peerUid: uid_t = 0
            var peerGid: gid_t = 0
            guard getpeereid(fd, &peerUid, &peerGid) == 0, peerUid == expectedUid else { return false }
            var peerPid: pid_t = 0
            var len = socklen_t(MemoryLayout<pid_t>.size)
            // SOL_LOCAL (0), LOCAL_PEERPID (2) on macOS.
            guard getsockopt(fd, 0, LOCAL_PEERPID, &peerPid, &len) == 0 else { return false }
            return peerPid == expectedPid
        #else
            struct LinuxUCred {
                var pid: pid_t = 0
                var uid: uid_t = 0
                var gid: gid_t = 0
            }
            var cred = LinuxUCred()
            var len = socklen_t(MemoryLayout<LinuxUCred>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) == 0 else { return false }
            return cred.pid == expectedPid && cred.uid == expectedUid
        #endif
    }

    static func handleClient(
        _ fd: Int32, parentPid: pid_t, allowedUid: uid_t, token: String,
        selfExecutable: String?, handler: @escaping ([String]) -> Int32
    ) -> Bool {
        guard verifyPeer(fd: fd, expectedPid: parentPid, expectedUid: allowedUid),
            let line = RootSessionCodec.readLine(fd: fd),
            let req = try? JSONDecoder().decode(RootSessionRequest.self, from: line),
            RootSessionCodec.constantTimeEqual(req.token, token)
        else {
            sendResponse(fd: fd, RootSessionResponse(status: 77, text: "unauthorized session client"))
            return false
        }
        if req.quit == true {
            sendResponse(fd: fd, RootSessionResponse(status: 0, text: nil))
            return true
        }
        guard let args = req.args, args.first == "_root" else {
            sendResponse(fd: fd, RootSessionResponse(status: 64, text: "expected _root command"))
            return false
        }
        let (rc, text) = runIsolated(args: args, selfExecutable: selfExecutable, handler: handler)
        sendResponse(fd: fd, RootSessionResponse(status: rc, text: text.isEmpty ? nil : text))
        return false
    }

    static func runIsolated(
        args: [String], selfExecutable: String?, handler: @escaping ([String]) -> Int32
    ) -> (Int32, String) {
        guard let exe = selfExecutable else { return (handler(args), "") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (127, "\(error)\n") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func sendResponse(fd: Int32, _ response: RootSessionResponse) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(UInt8(ascii: "\n"))
        _ = RootSessionCodec.writeAll(fd: fd, data: data)
    }
}

/// GUI privileged runner: prompts once per app launch via OsascriptRunner to start `_root-session`, then reuses that
/// authenticated UNIX socket for every subsequent `_root` command in the session.
public final class SessionPrivilegedRunner: PrivilegedRunner {
    private let lock = NSLock()
    private let bootstrapRunner: PrivilegedRunner
    private let socketDir: String
    private let tokenDir: String
    private var activeSocket: String?
    private var activeToken: String?

    public init(
        bootstrapRunner: PrivilegedRunner = OsascriptRunner(),
        socketDir: String = "/var/run",
        tokenDir: String = StatePaths.userDir(home: NSHomeDirectory())
    ) {
        self.bootstrapRunner = bootstrapRunner
        self.socketDir = socketDir
        self.tokenDir = tokenDir
    }

    deinit { shutdown() }

    public func runAsRoot(_ argv: [String], prompt: String, output: String?) -> Int32 {
        guard let parsed = RootBootstrap.parse(argv), parsed.arguments.first == "_root" else {
            return bootstrapRunner.runAsRoot(argv, prompt: prompt, output: output)
        }
        lock.lock()
        defer { lock.unlock() }
        if let sock = activeSocket, let tok = activeToken,
            let resp = send(socketPath: sock, request: RootSessionRequest(token: tok, args: parsed.arguments))
        {
            appendOutput(resp.text, to: output)
            return resp.status
        }
        // Session not started yet (or exited due to idle): authenticate once.
        activeSocket = nil
        activeToken = nil
        let token = RootSessionCodec.generateToken()
        let pid = getpid()
        let sockPath = (socketDir as NSString).appendingPathComponent("org.helios300.setup.\(pid).sock")
        let tokenPath = (tokenDir as NSString).appendingPathComponent("session-token-\(pid)-\(UUID().uuidString)")
        guard writeTokenFile(token, to: tokenPath) else {
            return bootstrapRunner.runAsRoot(argv, prompt: prompt, output: output)
        }
        let sessionArgs = [
            "_root-session", "--socket", sockPath, "--parent-pid", "\(pid)", "--uid", "\(getuid())", "--token-file", tokenPath,
        ]
        let bootArgv = RootBootstrap.sessionArgv(
            cli: parsed.cli, sha256: parsed.sha256, runDir: parsed.runDir, socketPath: sockPath, arguments: sessionArgs)
        let sessionPrompt =
            "\(prompt)\n\nHelios 300 Setup keeps this administrator session active until you quit the app."
        let startRc = bootstrapRunner.runAsRoot(bootArgv, prompt: sessionPrompt, output: nil)
        unlink(tokenPath)
        if startRc == privilegedCancelled { return privilegedCancelled }
        guard startRc == 0,
            let resp = send(socketPath: sockPath, request: RootSessionRequest(token: token, args: parsed.arguments))
        else {
            return bootstrapRunner.runAsRoot(argv, prompt: prompt, output: output)
        }
        activeSocket = sockPath
        activeToken = token
        appendOutput(resp.text, to: output)
        return resp.status
    }

    public func shutdown() {
        lock.lock()
        let sock = activeSocket
        let tok = activeToken
        activeSocket = nil
        activeToken = nil
        lock.unlock()
        guard let sock, let tok else { return }
        _ = send(socketPath: sock, request: RootSessionRequest(token: tok, quit: true))
    }

    private func writeTokenFile(_ token: String, to path: String) -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return RootSessionCodec.writeAll(fd: fd, data: Data((token + "\n").utf8))
    }

    private func send(socketPath: String, request: RootSessionRequest) -> RootSessionResponse? {
        #if canImport(Darwin)
            let sockType = SOCK_STREAM
        #else
            let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_UNIX, sockType, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let (addr, len) = RootSessionCodec.makeSockAddr(socketPath) else { return nil }
        var mutableAddr = addr
        let rc = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        guard rc == 0 else { return nil }
        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(UInt8(ascii: "\n"))
        guard RootSessionCodec.writeAll(fd: fd, data: payload) else { return nil }
        _ = shutdownWrite(fd)
        guard let reply = RootSessionCodec.readLine(fd: fd, maxBytes: 1_048_576),
            let resp = try? JSONDecoder().decode(RootSessionResponse.self, from: reply)
        else { return nil }
        return resp
    }

    private func appendOutput(_ text: String?, to output: String?) {
        guard let text, !text.isEmpty, let output, let log = openLogForAppending(output) else { return }
        log.write(Data(text.utf8))
    }
}

private func shutdownWrite(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
        return shutdown(fd, SHUT_WR)
    #else
        return shutdown(fd, Int32(SHUT_WR))
    #endif
}
