import Foundation
import CoreFoundation

/// 免 App Group 的跨进程总线：Darwin 通知名里带 base64 负载。
/// 免费证书拿不到 application-groups，主 App 与投屏扩展靠这条通道传状态/指令。
enum MirrorBus {

    private static let center = CFNotificationCenterGetDarwinNotifyCenter()
    static let statusPrefix = "com.liruixin.jihedrive.bus.sts."
    static let configPrefix = "com.liruixin.jihedrive.bus.cfg."
    static let requestName = "com.liruixin.jihedrive.bus.req"

    private final class Box {
        let name: String?
        let prefix: String?
        let handler: (String) -> Void
        init(name: String?, prefix: String?, handler: @escaping (String) -> Void) {
            self.name = name
            self.prefix = prefix
            self.handler = handler
        }
    }

    private static var boxes: [UUID: Box] = [:]
    private static let lock = NSLock()

    static func encode(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> String? {
        var value = text
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "-", with: "+")
        while value.count % 4 != 0 { value += "=" }
        guard let data = Data(base64Encoded: value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func post(_ base: String, payload: String? = nil) {
        let name = payload.map { base + encode($0) } ?? base
        CFNotificationCenterPostNotification(center,
                                             CFNotificationName(rawValue: name as CFString),
                                             nil, nil, true)
    }

    @discardableResult
    static func observe(name: String? = nil,
                        prefix: String? = nil,
                        _ handler: @escaping (String) -> Void) -> UUID {
        let box = Box(name: name, prefix: prefix, handler: handler)
        let id = UUID()
        lock.lock()
        boxes[id] = box
        lock.unlock()
        CFNotificationCenterAddObserver(center,
                                        Unmanaged.passUnretained(box).toOpaque(),
                                        { (_, observer, notificationName, _, _) in
            guard let observer, let notificationName else { return }
            let box = Unmanaged<Box>.fromOpaque(observer).takeUnretainedValue()
            let raw = notificationName.rawValue as String
            if let name = box.name, raw == name {
                box.handler("")
            } else if let prefix = box.prefix, raw.hasPrefix(prefix) {
                box.handler(String(raw.dropFirst(prefix.count)))
            }
        }, nil, nil, .deliverImmediately)
        return id
    }
}
