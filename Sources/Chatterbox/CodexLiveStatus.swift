import CryptoKit
import Darwin
import Foundation

enum CodexLiveStatus: Equatable {
    case active, approval, input, idle, error

    init?(status: [String: Any]) {
        switch status["type"] as? String {
        case "active":
            guard let flags = status["activeFlags"] as? [String] else { return nil }
            if flags.contains("waitingOnApproval") { self = .approval }
            else if flags.contains("waitingOnUserInput") { self = .input }
            else { self = .active }
        case "idle": self = .idle
        case "systemError": self = .error
        default: return nil
        }
    }

    static func read(socket url: URL, threads: Set<String>) -> [String: Self] {
        guard !threads.isEmpty, let connection = try? CodexStatusSocket(url: url) else { return [:] }
        var statuses: [String: Self] = [:]
        do {
            try connection.send(["id": 0, "method": "initialize", "params": [
                "clientInfo": ["name": "chatterbox", "version": "1"]
            ]])
            while true {
                let response = try connection.receive()
                guard response["id"] as? Int == 0 else { continue }
                guard response["result"] != nil else { return [:] }
                break
            }
            try connection.send(["method": "initialized"])
            let requests = Dictionary(uniqueKeysWithValues: threads.sorted().enumerated().map { ($0.offset + 1, $0.element) })
            for (id, thread) in requests {
                try connection.send(["id": id, "method": "thread/read", "params": [
                    "threadId": thread, "includeTurns": false
                ]])
            }
            var pending = requests
            while !pending.isEmpty {
                let response = try connection.receive()
                guard let id = response["id"] as? Int, let expected = pending.removeValue(forKey: id),
                      let result = response["result"] as? [String: Any],
                      let thread = result["thread"] as? [String: Any],
                      (thread["id"] as? String)?.lowercased() == expected,
                      let status = thread["status"] as? [String: Any] else { continue }
                statuses[expected] = Self(status: status)
            }
        } catch {
            // A closed or older daemon leaves the regular hook and history scan available.
        }
        return statuses
    }
}

/// The local daemon uses WebSocket frames over a Unix socket.
private final class CodexStatusSocket {
    private enum SocketError: Error { case unavailable, invalidFrame }
    private let fd: Int32
    private let deadline = ContinuousClock.now.advanced(by: .milliseconds(600))
    private var buffer = Data()

    init(url: URL) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.resolvingSymlinksInPath().path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw SocketError.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            for (index, byte) in path.enumerated() { bytes[index] = UInt8(bitPattern: byte) }
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.unavailable }
        self.fd = fd
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw SocketError.unavailable }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { throw SocketError.unavailable }
            try wait(for: POLLOUT)
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw SocketError.unavailable }
        let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        try write(Data("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8))
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            guard buffer.count < 8192 else { throw SocketError.unavailable }
            try fill()
        }
        guard let end = buffer.range(of: separator)?.upperBound else { throw SocketError.unavailable }
        let headers = String(decoding: buffer.prefix(end - buffer.startIndex), as: UTF8.self)
            .components(separatedBy: "\r\n")
        buffer.removeSubrange(buffer.startIndex..<end)
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        guard headers.first?.hasPrefix("HTTP/1.1 101 ") == true,
              headers.contains(where: { line in
                  let pair = line.split(separator: ":", maxSplits: 1)
                  return pair.count == 2 && pair[0].lowercased() == "sec-websocket-accept"
                      && pair[1].trimmingCharacters(in: .whitespaces) == accept
              }) else { throw SocketError.unavailable }
    }

    deinit { close(fd) }

    func send(_ object: [String: Any]) throws {
        try sendFrame(JSONSerialization.data(withJSONObject: object), opcode: 1)
    }

    func receive() throws -> [String: Any] {
        var message = Data()
        while true {
            let header = Array(try read(2))
            guard header[0] & 0x70 == 0, header[1] & 0x80 == 0 else { throw SocketError.invalidFrame }
            let opcode = header[0] & 0x0f
            let finished = header[0] & 0x80 != 0
            var length = Int(header[1] & 0x7f)
            if length >= 126 {
                let size = try read(length == 126 ? 2 : 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard size <= 1_048_576 else { throw SocketError.invalidFrame }
                length = Int(size)
            }
            let payload = try read(length)
            switch opcode {
            case 0, 1:
                guard message.count + length <= 1_048_576 else { throw SocketError.invalidFrame }
                message.append(payload)
                if finished {
                    guard let response = try JSONSerialization.jsonObject(with: message) as? [String: Any] else {
                        throw SocketError.invalidFrame
                    }
                    return response
                }
            case 9: try sendFrame(payload, opcode: 10)
            case 10: break
            default: throw SocketError.invalidFrame
            }
        }
    }

    private func sendFrame(_ data: Data, opcode: UInt8) throws {
        guard data.count <= 65535 else { throw SocketError.invalidFrame }
        var frame = Data([0x80 | opcode])
        if data.count < 126 { frame.append(0x80 | UInt8(data.count)) }
        else { frame.append(contentsOf: [0xfe, UInt8(data.count >> 8), UInt8(data.count & 255)]) }
        let mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        frame.append(contentsOf: mask)
        frame.append(contentsOf: data.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        try write(frame)
    }

    private func read(_ length: Int) throws -> Data {
        while buffer.count < length { try fill() }
        let data = Data(buffer.prefix(length))
        buffer.removeFirst(length)
        return data
    }

    private func fill() throws {
        try wait(for: POLLIN)
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = recv(fd, &bytes, bytes.count, 0)
        guard count > 0 else { throw SocketError.unavailable }
        buffer.append(contentsOf: bytes.prefix(count))
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try wait(for: POLLOUT)
                let count = Darwin.send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                guard count > 0 else { throw SocketError.unavailable }
                offset += count
            }
        }
    }

    private func wait(for events: Int32) throws {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
        guard milliseconds > 0 else { throw SocketError.unavailable }
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        guard poll(&descriptor, 1, Int32(milliseconds)) > 0,
              descriptor.revents & Int16(events) != 0 else { throw SocketError.unavailable }
    }
}
