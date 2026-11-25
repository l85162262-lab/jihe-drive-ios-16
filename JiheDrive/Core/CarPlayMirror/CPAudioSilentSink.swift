import Foundation
import Darwin

/// 只接住 CarPlay 音频流、不播放也不路由的 UDP 哑端口。
/// 用途：V10 能力表里保留了通话 / 提示 / 语音的 audioFormats，
/// iPhone 会向 SETUP 返回的 dataPort / controlPort 发 RTP，必须有人收，
/// 否则它会认为流未建立；声音全部丢弃，媒体音频仍留在 iPhone。
final class CPAudioSilentSink {
    let dataPort: UInt16
    let controlPort: UInt16
    private let queue: DispatchQueue
    private var dataFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var dataSource: DispatchSourceRead?
    private var controlSource: DispatchSourceRead?

    init(queue: DispatchQueue) throws {
        self.queue = queue
        let data = try Self.bindUDP()
        let control = try Self.bindUDP()
        dataFD = data.fd
        controlFD = control.fd
        dataPort = data.port
        controlPort = control.port
        dataSource = Self.readSource(fd: dataFD, queue: queue)
        controlSource = Self.readSource(fd: controlFD, queue: queue)
        dataSource?.resume()
        controlSource?.resume()
    }

    private static func bindUDP() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw CPError.rejected("audio UDP socket errno \(errno)") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length)
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw CPError.rejected("audio UDP bind errno \(code)")
        }
        let named = withUnsafeMutablePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            let code = errno
            close(fd)
            throw CPError.rejected("audio UDP getsockname errno \(code)")
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private static func readSource(fd: Int32, queue: DispatchQueue) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                let count = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
                if count <= 0 { break }
            }
        }
        return source
    }

    func stop() {
        dataSource?.cancel()
        controlSource?.cancel()
        dataSource = nil
        controlSource = nil
        if dataFD >= 0 { close(dataFD); dataFD = -1 }
        if controlFD >= 0 { close(controlFD); controlFD = -1 }
    }

    deinit { stop() }
}
