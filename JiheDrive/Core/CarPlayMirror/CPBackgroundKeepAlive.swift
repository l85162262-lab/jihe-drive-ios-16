import AVFoundation

/// 锁屏 / 离开 App 后保持 CarPlay 会话存活。
/// 原理与 CarWithin 的 BackgroundKeepAlive 一致：循环播放 1 秒静音 WAV，
/// 让 App 获得 audio 后台执行时间；不改变 CarPlay 已选的音频类别，只补 mixWithOthers。
/// 注意：Info.plist 必须声明 UIBackgroundModes = audio。
final class CPBackgroundKeepAlive {
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restarts = 0
    private(set) var isRunning = false
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false

    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }

    private static func setHolding(_ value: Bool) {
        lock.lock(); holding = value; lock.unlock()
    }

    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }
        Self.setHolding(true)
        guard play(reason: nil) else {
            Self.setHolding(false)
            return false
        }
        isRunning = true
        restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                self?.revive(reason: "音频中断结束")
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                self?.player = nil
                self?.revive(reason: "系统媒体服务重置")
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isRunning, self.player?.isPlaying != true else { return }
                self.revive(reason: "音频路由变化")
            },
        ]
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, self.player?.isPlaying != true else { return }
            self.revive(reason: "检测到静音播放已停止")
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        onLog?("锁屏与后台保持已开启")
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        Self.setHolding(false)
        watchdog?.invalidate()
        watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        onLog?("锁屏与后台保持已关闭")
    }

    private func revive(reason: String) {
        guard isRunning else { return }
        restarts += 1
        let ok = play(reason: reason)
        if restarts <= 3 || restarts % 10 == 0 {
            onLog?(ok ? "后台保持已恢复（\(reason)，第 \(restarts) 次）" : "后台保持恢复失败（\(reason)）")
        }
    }

    private func play(reason: String?) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            if reason == nil {
                onLog?("后台保持准备：类别 \(session.category.rawValue)，模式 \(session.mode.rawValue)，选项 \(session.categoryOptions.rawValue)")
            }
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                try session.setCategory(.playback, mode: session.mode,
                                        options: session.categoryOptions.union(.mixWithOthers))
            }
            try session.setActive(true)
            let player = try player ?? AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            self.player = player
            guard player.play() else {
                self.player = nil
                if reason == nil { onLog?("后台保持开启失败：系统拒绝播放") }
                return false
            }
            return true
        } catch {
            if reason == nil { onLog?("后台保持开启失败：\(error.localizedDescription)") }
            return false
        }
    }

    /// 1 秒 8 kHz 单声道 16-bit 静音 WAV。
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit { stop() }
}
