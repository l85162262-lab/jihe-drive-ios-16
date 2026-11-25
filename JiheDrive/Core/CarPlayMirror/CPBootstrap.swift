import Foundation
import UIKit

/// 同机 CarPlay 引导会话：通过 CoreAccessories 直连传输跑 iAP2
/// （在线探测 → SYN → 配件认证 0xAA00-05 → 识别 0x1D00/1D02 →
/// CarPlay 可用 0x4300 → StartSession 0x4301），
/// iPhone 收到 0x4301 后会向本机 7000 端口发起 CarPlay RTSP 连接。
final class CPBootstrap {

    enum Stage: Equatable {
        case idle
        case transportReady
        case linkConnected
        case authenticated
        case identified
        case sessionRequested
        case controlConnected
        case failed(String)
        case finished(String)
    }

    var onStage: ((Stage) -> Void)?
    var onLog: ((String) -> Void)?

    /// 传输层诊断（iOS 16 上传输类型/标识形态），直接给投屏页显示。
    var diagText: String { transport.diag }

    /// 6 秒仍无回包时，换 transportType 8 重新发布端点试一次。
    private func retryWithTransport(type: Int) {
        guard let identity = identity, let configuration = configuration else { return }
        _ = identity
        do {
            try transport.start(withIdentifier: configuration.deviceID, transportType: type)
            try transport.send(CPIAP2.presence)
            let syn = CPIAP2.Packet(control: 0x80, sequence: sequence, acknowledgement: 0, session: 0,
                                    payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
            try transport.send(try syn.encoded())
            stage("6 秒无回包，已改用 transportType \(type) 重新发布端点并重发 SYN")
        } catch {
            stage("transportType \(type) 重试失败：\(error.localizedDescription)")
        }
    }

    private let transport = CPDirectAccessoryTransport()
    private var parser = CPIAP2.Parser()
    private var identity: CPAccessoryIdentity?
    private var configuration: CPInfo.Configuration?
    private var airPlayPublicKey = ""
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var requested = false
    private var controlConnected = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var session: UInt8 = 1
    private var lastPayloadSequence: UInt8?
    private var messageBytes = Data()
    private var workItems: [DispatchWorkItem] = []

    /// iPhone 打开 CarPlay 控制连接（由 CPReceiver 的 onControlConnected 转入）。
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        stage(.controlConnected)
        stage("CarPlay 控制连接已建立")
    }

    func start(configuration: CPInfo.Configuration, identity: CPAccessoryIdentity,
               airPlayPublicKey: String = "") {
        stop()
        self.configuration = configuration
        self.identity = identity
        self.airPlayPublicKey = airPlayPublicKey
        active = true
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            // start() 内部会先 stop() 清理旧端点；这里再兜底重挂一次回调，
            // 避免接收通道被清理逻辑顺手断开。
            transport.onData = { [weak self] data in self?.receive(data) }
            stage(.transportReady)
            stage("已创建本机配件端点（Wi-Fi 直连），正在建立 iAP2")
            stage("本机 Wi-Fi 地址：\(CPMirrorDiagnostics.localIPv4() ?? "无")；热点预设：\(CPWiFiDefaults.validated()?.ssid ?? "未保存")")
            try transport.send(CPIAP2.presence)
            stage("已发送 iAP2 在线探测（\(CPIAP2.presence.count) 字节），等待 iOS 响应")
            let syn = CPIAP2.Packet(control: 0x80, sequence: sequence, acknowledgement: 0, session: 0,
                payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
            schedule(after: 0.1) { [weak self] in
                guard let self, self.active else { return }
                do {
                    let bytes = try syn.encoded()
                    try self.transport.send(bytes)
                    self.stage("已发送 iAP2 SYN（\(bytes.count) 字节），传输 \(self.transport.diag)")
                } catch {
                    self.finish("iAP2 SYN 写入失败：\(error.localizedDescription)")
                }
            }
            // 2.5 秒无响应就用字符串标识重发一次，用于区分「iOS 没回」还是「标识类型不匹配」
            schedule(after: 2.5) { [weak self] in
                guard let self, self.active, !self.linked else { return }
                do {
                    let bytes = try syn.encoded()
                    try self.transport.send(bytes, asStringIdentifier: true)
                    self.stage("iOS 2.5 秒无响应，已改用字符串标识重发 SYN")
                } catch {
                    self.stage("字符串标识重发失败：\(error.localizedDescription)")
                }
            }
            for step in 1...14 {
                schedule(after: Double(step) * 2) { [weak self] in
                    guard let self, self.active, !self.linked else { return }
                    self.stage("等待 iOS 响应 \(step * 2)s（链路=\(self.linked)）")
                }
            }
            schedule(after: 6) { [weak self] in
                guard let self, self.active, !self.linked else { return }
                self.retryWithTransport(type: 8)
            }
            schedule(after: 55) { [weak self] in
                guard let self, self.active, !self.requested else { return }
                self.finish("会话启动超时（链路=\(self.linked)，认证=\(self.authenticated)，识别=\(self.identified)）")
            }
            schedule(after: 70) { [weak self] in
                guard let self, self.active, !self.controlConnected else { return }
                let ip = CPMirrorDiagnostics.localIPv4() ?? "无"
                let ssid = CPWiFiDefaults.validated()?.ssid ?? "未保存"
                self.finish("Apple 未回连 \(ip):\(self.configuration?.port ?? 7000)（热点预设：\(ssid)）。请确认手机仍在仪表热点、且 StartSession 已带上 Wi-Fi 组")
            }
        } catch {
            finish("本机配件传输失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        active = false
        workItems.forEach { $0.cancel() }
        workItems.removeAll()
        transport.stop()
        transport.onData = nil
        parser = CPIAP2.Parser()
        identity = nil
        configuration = nil
        airPlayPublicKey = ""
        messageBytes = Data()
        sequence = 0x10
        acknowledgement = 0
        session = 1
        lastPayloadSequence = nil
        linked = false
        authenticated = false
        identified = false
        requested = false
        controlConnected = false
    }

    private func schedule(after seconds: TimeInterval, _ block: @escaping () -> Void) {
        let item = DispatchWorkItem(block: block)
        workItems.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func stage(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog?(text) }
    }

    private func stage(_ value: Stage) {
        DispatchQueue.main.async { [weak self] in self?.onStage?(value) }
    }

    private func finish(_ message: String) {
        stage(message)
        stop()
        DispatchQueue.main.async { [weak self] in self?.onStage?(.finished(message)) }
    }

    // MARK: - iAP2 收包处理

    private func receive(_ data: Data) {
        guard active else { return }
        let hex = data.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
        stage("收到本机 iAP2 数据（\(data.count) 字节）：\(hex)")
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence:
                    stage("本机 iOS 服务已响应 iAP2 在线探测")
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 {
                        throw CPError.rejected("iOS 重置了 iAP2 链路")
                    }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw CPError.malformed("iAP2 SYN 长度不足") }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true
                        try ack()
                        stage(.linkConnected)
                        stage("本机 iAP2 链路已连接，等待配件认证")
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else {
                        throw CPError.limitExceeded("iAP2 控制消息重组")
                    }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256
                            + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw CPError.malformed("控制消息长度") }
                        guard messageBytes.count >= count else { break }
                        let message = try CPIAP2.Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch {
            finish("本机配件会话失败：\(error.localizedDescription)")
        }
    }

    private func ack() throws {
        try transport.send(CPIAP2.Packet(control: 0x40, sequence: sequence,
                                         acknowledgement: acknowledgement, session: 0,
                                         payload: Data()).encoded())
    }

    private func send(_ message: CPIAP2.Message) throws {
        sequence &+= 1
        try transport.send(CPIAP2.Packet(control: 0x40, sequence: sequence,
                                         acknowledgement: acknowledgement, session: session,
                                         payload: message.encoded()).encoded())
        stage(String(format: "发送 iAP2 消息 0x%04X", message.id))
    }

    private func handle(_ message: CPIAP2.Message) throws {
        guard let identity, let configuration else { return }
        switch message.id {
        case 0xaa00:
            try send(CPIAP2.Message(id: 0xaa01,
                parameters: [CPIAP2.Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else {
                throw CPError.malformed("缺少认证挑战")
            }
            try send(CPIAP2.Message(id: 0xaa03,
                parameters: [CPIAP2.Parameter(id: 0, value: try identity.sign(challenge: challenge))]))
        case 0xaa04:
            finish("iOS 拒绝了配件认证（0xAA04）——身份证书可能无效")
        case 0xaa05:
            authenticated = true
            stage(.authenticated)
            stage("iOS 已接受配件认证")
        case 0x1d00:
            try send(CPIAP2.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02:
            identified = true
            stage(.identified)
            stage("iOS 已接受配件识别，等待 CarPlay 可用通知")
        case 0x1d03:
            let rejected = message.parameters.map {
                String(format: "%04X:%@", $0.id,
                       $0.value.prefix(32).map { String(format: "%02X", $0) }.joined())
            }.joined(separator: ",")
            finish("iOS 拒绝了配件识别（0x1D03）：\(rejected)")
        case 0x4300:
            guard authenticated, identified else {
                throw CPError.malformed("认证或识别完成前收到 CarPlay 可用通知")
            }
            for group in message.parameters {
                if let nested = try? CPIAP2.Parameter.parse(group.value),
                   let value = nested.first(where: { $0.id == 0 })?.value.first {
                    stage(String(format: "CarPlay 可用传输 %d：%d", group.id, value))
                }
            }
            if controlConnected || requested { return }
            try requestSession(configuration, includeWiFi: true)
            if !requested {
                // CarWithin 的做法：交替「带 Wi-Fi / 不带 Wi-Fi」重发，窗口拉到 42 秒
                let plan: [(Double, Bool)] = [(3, false), (6, true), (9, false), (12, true),
                                              (18, false), (24, true), (30, false), (36, true), (42, false)]
                for (delay, wifi) in plan {
                    schedule(after: delay) { [weak self] in
                        guard let self, self.active, !self.controlConnected,
                              let config = self.configuration else { return }
                        do {
                            try self.requestSession(config, includeWiFi: wifi)
                        } catch {
                            self.stage("会话重试失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
            requested = true
            stage(.sessionRequested)
            stage("已请求在 \(configuration.address.isEmpty ? "本机" : configuration.address):\(configuration.port) 启动 CarPlay")
        case 0x5702, 0x4e0e:
            // iOS 16 会单独索要配件 Wi-Fi 配置，不回会导致 CarPlay 控制连接不建立
            guard let wifi = CPWiFiDefaults.validated() else {
                stage(String(format: "iOS 请求配件 Wi-Fi（0x%04X），但本机未保存热点密码，跳过", message.id))
                return
            }
            try send(try CPIAP2.accessoryWiFiConfiguration(ssid: wifi.ssid,
                                                           password: wifi.password,
                                                           channel: wifi.channel))
            stage(String(format: "已响应 iOS 的 Wi-Fi 配置请求 0x%04X", message.id))
        default:
            stage(String(format: "未处理的配件消息 0x%04X", message.id))
        }
    }

    private func requestSession(_ configuration: CPInfo.Configuration, includeWiFi: Bool = true) throws {
        // 地址必须用「此刻」的 en0 地址：开始投屏后 Wi-Fi 可能重连并换 IP，
        // 用启动时缓存的地址会让 iPhone 回连一个已经不存在的端点（表现为一直黑屏）。
        let liveAddress = CPMirrorDiagnostics.localIPv4()
        guard let address = liveAddress, !address.isEmpty else {
            stage("本机当前没有 Wi-Fi 地址，跳过本次 StartSession（请先加入仪表热点）")
            return
        }
        let preset = includeWiFi ? CPWiFiDefaults.validated() : nil
        if includeWiFi, preset == nil {
            stage("未保存热点名称/密码，本次 StartSession 改为不带 Wi-Fi 组")
        }
        let wifiInfo = preset.map { CPIAP2.WiFiInfo(ssid: $0.ssid, password: $0.password, channel: $0.channel) }
        let message = try CPIAP2.carPlayStartSession(address: address,
                                                     port: configuration.port,
                                                     deviceID: configuration.deviceID,
                                                     wifi: wifiInfo,
                                                     publicKey: airPlayPublicKey)
        stage("CarPlayStartSession 变体：\(wifiInfo == nil ? "不带 Wi-Fi" : "带 Wi-Fi（\(wifiInfo!.ssid)）")，公钥 \(airPlayPublicKey.isEmpty ? "缺失" : "已带")，目标 \(address):\(configuration.port)")
        try send(message)
    }
}

// MARK: - Wi-Fi 预设存取（同机 CarPlay 需要 SSID/密码/信道）

enum CPWiFiDefaults {
    struct Preset {
        var ssid: String
        var password: String
        var channel: UInt8
    }

    private static let defaults = UserDefaults.standard

    static func validated() -> Preset? {
        guard let ssid = defaults.string(forKey: "cp.wifi.ssid"), !ssid.isEmpty else { return nil }
        let password = defaults.string(forKey: "cp.wifi.password") ?? ""
        let channel = UInt8(defaults.integer(forKey: "cp.wifi.channel")) == 0
            ? 36
            : UInt8(defaults.integer(forKey: "cp.wifi.channel"))
        return Preset(ssid: ssid, password: password, channel: channel)
    }

    static func save(ssid: String, password: String, channel: UInt8) {
        defaults.set(ssid, forKey: "cp.wifi.ssid")
        defaults.set(password, forKey: "cp.wifi.password")
        defaults.set(Int(channel), forKey: "cp.wifi.channel")
    }

    static func clear() {
        defaults.removeObject(forKey: "cp.wifi.ssid")
        defaults.removeObject(forKey: "cp.wifi.password")
        defaults.removeObject(forKey: "cp.wifi.channel")
    }
}

/// 本机稳定配件 ID（MAC 形式，识别消息与 Bonjour 共用）。
enum CPDeviceID {
    static func persistent() -> String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "cp.deviceID") { return existing }
        var bytes = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, 6, &bytes)
        bytes[0] = (bytes[0] & 0xFE) | 0x02 // 本地管理位
        let mac = bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        defaults.set(mac, forKey: "cp.deviceID")
        return mac
    }
}
