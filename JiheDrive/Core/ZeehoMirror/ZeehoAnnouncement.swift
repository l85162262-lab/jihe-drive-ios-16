import Foundation

/// 极核 10930 公告通道。直接复用 CarWithin 已验证的 BSD TCP 实现：
/// 显式 bind 本机 Wi-Fi 地址、同步 connect/write/read，不再经过 NWConnection。
enum ZeehoAnnouncement {

    static func notify(targetIP: String, localIP: String, packageName: String) throws {
        let socket = try ZeehoAnnouncementSocket.create()
        defer { socket.close() }

        try socket.connect(localIP: localIP, remoteIP: targetIP, port: 10930, timeout: 3)

        let payload = try ZeehoMirrorFrame.json([
            "phoneType": "iOS",
            "packageName": packageName,
        ])
        let request = try ZeehoMirrorFrame.encodeControl(command: 0x70000010, payload: payload)
        try socket.write(request)

        let reply = try ZeehoMirrorFrame.decodeControl { count in
            try socket.readExactly(count, timeout: 3)
        }
        guard reply.command == 0x70000011,
              let status = try? ZeehoMirrorFrame.object(reply.payload)["status"] as? Bool,
              status else {
            throw ZeehoAnnouncementError.protocolFailure(
                "仪表未接受 iOS 投屏请求（应答 0x\(String(reply.command, radix: 16))）")
        }
    }
}
