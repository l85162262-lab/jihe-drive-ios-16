import Foundation
import CryptoKit

/// 直接移植 CarWithin v1.0.4 `App/CarPlayMediaSession.swift` 的媒体会话：
/// 初始 SETUP 的事件/时钟通道、屏幕流 SETUP、加密事件通道、HID 触控/按键、
/// 关键帧恢复、enabledFeatures 与 SETUP 字段日志。
/// 音频流（100/101/102）只在本地开 UDP 哑端口收包并丢弃，
/// 既不播放也不改变 iPhone 媒体路由；媒体音频仍留在 iPhone。
/// 来源：https://github.com/xmz28/CarWithin/blob/v1.0.4/App/CarPlayMediaSession.swift
final class CPCarPlayMediaSession {
    private let queue: DispatchQueue
    private let secret: SymmetricKey
    private let peerAddress: String
    private var eventListener: CPMediaTCPListener?
    private var videoListener: CPMediaTCPListener?
    private var event: CPMediaTCPConnection?
    private var video: CPMediaTCPConnection?
    private var timing: CPMediaTiming?
    private var eventCipher: CPControlCipher?
    private var eventParser = CPRTSPParser(allowResponses: true)
    private var screen: CPScreenStream?
    private var audioSinks: [CPAudioSilentSink] = []
    private var cseq = 0
    private var videoPackets = 0
    private var videoPictures = 0
    private var videoBytes = 0
    private var keyframeReceived = false

    var onLog: ((String) -> Void)?
    /// data / codec / 是否带图像 / 是否关键帧。配置记录和 SEI 也会上抛，
    /// 因为预览层需要参数集；上层只有 isPicture && isKeyframe 时才报“已收到视频”。
    var onVideo: ((Data, CPVideoCodec, Bool, Bool) -> Void)?

    init(queue: DispatchQueue, secret: SymmetricKey, peerAddress: String) {
        self.queue = queue
        self.secret = secret
        self.peerAddress = peerAddress
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog?(message) }
    }

    func setup(_ data: Data) throws -> Data {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CPError.malformed("SETUP 属性列表")
        }
        log("SETUP 字段：\(values.keys.sorted().joined(separator: ", "))")
        var response: [String: Any] = [:]
        if let streams = values["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                guard let type = stream["type"] as? NSNumber else { throw CPError.malformed("媒体流类型") }
                log("已请求媒体流 \(type.intValue)，音频格式 \((stream["audioFormat"] as? NSNumber)?.stringValue ?? "无")")
                // 音频流：开本地 UDP 哑端口收 RTP 后丢弃，不播放、不抢 iPhone 路由。
                if [100, 101, 102].contains(type.intValue) {
                    let sink = try CPAudioSilentSink(queue: queue)
                    audioSinks.append(sink)
                    var reply: [String: Any] = ["type": type.intValue,
                                                "dataPort": sink.dataPort,
                                                "controlPort": sink.controlPort]
                    if let connectionID = stream["streamConnectionID"] as? NSNumber {
                        reply["streamConnectionID"] = connectionID
                    }
                    replies.append(reply)
                    log("音频流 \(type.intValue) 已接住（UDP \(sink.dataPort)/\(sink.controlPort)，仅丢弃）")
                    continue
                }
                guard type.intValue == 110 else {
                    log("跳过未知媒体流 \(type.intValue)")
                    continue
                }
                guard let connectionID = stream["streamConnectionID"] as? NSNumber else {
                    throw CPError.malformed("屏幕流缺少 streamConnectionID")
                }
                guard eventListener != nil else { throw CPError.malformed("初始 SETUP 前请求了屏幕流") }
                video?.stop(); video = nil; videoListener?.stop()
                screen = CPScreenStream(secret: secret, connectionID: connectionID.uint64Value)
                videoPackets = 0
                videoPictures = 0
                videoBytes = 0
                keyframeReceived = false
                let listener = try CPMediaTCPListener(queue: queue, peerAddress: peerAddress)
                videoListener = listener
                listener.onConnection = { [weak self] connection in
                    guard let self, self.video == nil else { connection.stop(); return }
                    self.video = connection
                    self.log("视频 TCP 通道已连接")
                    connection.onBytes = { [weak self] bytes in
                        guard let self, let screen = self.screen else { return }
                        self.videoBytes += bytes.count
                        do {
                            for unit in try screen.append(bytes) {
                                self.videoPackets += 1
                                let nals = (try? CPAnnexB.units(in: unit)) ?? []
                                let picture = nals.contains { screen.codec.isPicture($0) }
                                let keyframe = picture && nals.contains { screen.codec.isRandomAccess($0) }
                                if picture { self.videoPictures += 1 }
                                if keyframe {
                                    self.keyframeReceived = true
                                    self.log("已收到关键帧（第 \(self.videoPackets) 个访问单元，\(unit.count) 字节）")
                                }
                                if self.videoPackets <= 2 {
                                    let kind = picture ? "画面" : "配置/SEI"
                                    self.log("已解码 \(screen.codec.displayName) 访问单元 \(self.videoPackets)（\(unit.count) 字节，\(kind)\(keyframe ? "，关键帧" : "")）")
                                }
                                self.onVideo?(unit, screen.codec, picture, keyframe)
                            }
                        } catch {
                            self.log("视频数据被拒绝：\(error)")
                            throw error
                        }
                    }
                    connection.onClose = { [weak self] in
                        self?.video = nil
                        self?.log("视频通道已关闭")
                    }
                    connection.start()
                    self.recoverFirstVideoUnit(on: connection, attempt: 1)
                }
                replies.append(["type": 110, "dataPort": listener.port])
                log("视频监听器已在端口 \(listener.port) 就绪")
            }
            response["streams"] = replies
        } else {
            guard eventListener == nil else { throw CPError.malformed("重复的初始 SETUP") }
            let timingPort = (values["timingPort"] as? NSNumber)?.intValue ?? 0
            guard (0...65535).contains(timingPort) else { throw CPError.malformed("时钟同步端口") }
            timing = try CPMediaTiming(queue: queue, peerAddress: peerAddress, peerPort: UInt16(timingPort))
            let listener = try CPMediaTCPListener(queue: queue, peerAddress: peerAddress)
            eventListener = listener
            listener.onConnection = { [weak self] connection in self?.acceptEvent(connection) }
            if let proposed = values["features"] as? [String] {
                log("iPhone 提议的会话功能：\(proposed.joined(separator: ", "))")
            }
            // 与 CarWithin 一致：不启用 hevc（JiheDrive 极核输出固定 H.264）。
            response = ["eventPort": listener.port, "timingPort": timing!.port,
                        "enabledFeatures": ["viewAreas"]]
            log("事件/时钟同步监听器已就绪：\(listener.port)/\(timing!.port)")
        }
        return try PropertyListSerialization.data(fromPropertyList: response, format: .binary, options: 0)
    }

    /// 与 CarWithin NativeReceiver 的 forceKeyFrame 语义一致：
    /// 2 秒后开始，每 1 秒重发一次，最多 8 次；只有真正的随机访问帧到达才停。
    /// 关键修复：配置记录 / SEI 也会计入 videoPackets，旧实现用 videoPackets == 0
    /// 判断“还没收到视频”，会在 avcC 配置到达后误判并停止请求，iPhone 于是停在
    /// 「等你请求关键帧」的状态（15:06 日志里 32 B + 133 B 后彻底没有新单元）。
    private func recoverFirstVideoUnit(on connection: CPMediaTCPConnection, attempt: Int) {
        queue.asyncAfter(deadline: .now() + (attempt == 1 ? 2 : 1)) { [weak self, weak connection] in
            guard let self, let connection, self.video === connection else { return }
            guard !self.keyframeReceived else { return }
            let sent = self.requestKeyFrame()
            self.log("等待关键帧：已读 \(self.videoBytes) 字节，\(self.videoPictures) 个画面单元，第 \(attempt) 次请求\(sent ? "已发送" : "未发送（事件通道未连接）")")
            if sent, attempt < 8 {
                self.recoverFirstVideoUnit(on: connection, attempt: attempt + 1)
            }
        }
    }

    private func acceptEvent(_ connection: CPMediaTCPConnection) {
        guard event == nil else { connection.stop(); return }
        event = connection
        eventCipher = CPControlCipher(
            readKey: CPPairVerify.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"),
            writeKey: CPPairVerify.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        log("加密事件通道已连接")
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection, let cipher = self.eventCipher else { return }
            for request in try self.eventParser.append(cipher.receive(bytes)) {
                if request.method.hasPrefix("RTSP/") || request.method.hasPrefix("HTTP/") {
                    if request.target != "200" {
                        self.log("iPhone 拒绝了事件命令（状态 \(request.target)，CSeq \(request.headers["cseq"] ?? "?")）")
                    }
                    continue
                }
                try connection.send(cipher.encrypt(CPRTSPResponse().encoded(for: request)))
            }
        }
        connection.onClose = { [weak self] in
            self?.event = nil
            self?.eventCipher = nil
            self?.log("事件通道已关闭")
        }
        connection.start()
    }

    var hasEventChannel: Bool { event != nil && eventCipher != nil }

    /// 全量多点触控状态：每个槽都上报，缺失槽上报抬起。
    func touch(_ contacts: [CPInfo.TouchContact]) {
        _ = sendHID(CPInfo.HID.touch, CPInfo.touchReport(contacts), label: "触控")
    }

    /// 瞬时按键：按下报告后紧跟释放报告。默认释放为旋钮全 0（3 字节）；
    /// 媒体键 / 电话键只有 1 字节，必须显式传入 Data([0])，否则报告长度不匹配。
    func pressHID(_ uuid: String, _ report: Data, release: Data? = nil, label: String) {
        guard sendHID(uuid, report, label: label) else { log("按键未发送：事件通道尚未连接"); return }
        _ = sendHID(uuid, release ?? CPInfo.knobReport(), label: "按键")
    }

    /// 旋钮类按键：select / home / back（JiheDrive 预览区按钮用）。
    func pressKnob(select: Bool = false, home: Bool = false, back: Bool = false) {
        pressHID(CPInfo.HID.knob, CPInfo.knobReport(select: select, home: home, back: back), label: "按键")
    }

    func requestSiri() {
        guard sendCommand(["type": "requestSiri", "params": ["siriAction": 2]], label: "Siri") else {
            log("Siri 未发送：事件通道尚未连接"); return
        }
        _ = sendCommand(["type": "requestSiri", "params": ["siriAction": 3]], label: "Siri")
    }

    /// 请求 iPhone 立即编码一个关键帧（解码恢复用）。
    @discardableResult
    func requestKeyFrame() -> Bool {
        sendCommand(["type": "forceKeyFrame"], label: "关键帧请求")
    }

    private func sendHID(_ uuid: String, _ report: Data, label: String) -> Bool {
        sendCommand(["type": "hidSendReport", "uuid": uuid, "hidReport": report], label: label)
    }

    @discardableResult
    private func sendCommand(_ command: [String: Any], label: String) -> Bool {
        guard let event, let eventCipher else { return false }
        do {
            let body = try PropertyListSerialization.data(fromPropertyList: command, format: .binary, options: 0)
            cseq += 1
            let header = "POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\n"
                + "Content-Length: \(body.count)\r\nCSeq: \(cseq)\r\n\r\n"
            try event.send(eventCipher.encrypt(Data(header.utf8) + body))
            return true
        } catch {
            log("\(label)写入失败：\(error)")
            event.stop()
            return false
        }
    }

    /// 哑音频流不推进渲染时钟，反馈留空；iPhone 的 /feedback 仍返回 200。
    func feedback() throws -> Data? { nil }

    /// 流级 TEARDOWN：只关闭对应通道。
    func teardown(_ body: Data) throws -> Bool {
        guard !body.isEmpty,
              let values = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else {
            stop()
            return true
        }
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            if type.intValue == 110 {
                video?.stop(); video = nil; videoListener?.stop(); videoListener = nil; screen = nil
            }
        }
        return false
    }

    func stop() {
        eventListener?.stop()
        videoListener?.stop()
        event?.stop()
        video?.stop()
        timing?.stop()
        audioSinks.forEach { $0.stop() }
        audioSinks.removeAll()
        eventListener = nil
        videoListener = nil
        event = nil
        video = nil
        timing = nil
        screen = nil
        eventCipher = nil
    }

    deinit { stop() }
}
