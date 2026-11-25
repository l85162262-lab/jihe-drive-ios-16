import Foundation
import Network

/// NWConnection 的薄封装：带缓冲的定长读取（首字节可长等、续读限时）
/// 与异步写入。投屏会话的每条 TCP 通道各持一个实例。
final class ZeehoMirrorChannel {

    enum ChannelError: LocalizedError, CustomStringConvertible {
        case closed(String)
        case timeout(String)
        case network(String, String)

        var errorDescription: String? {
            switch self {
            case .closed(let what): return "\(what)已关闭"
            case .timeout(let what): return "\(what)等待超时"
            case .network(let what, let detail): return "\(what)：\(detail)"
            }
        }

        var description: String { errorDescription ?? "通道错误" }
    }

    private struct PendingRead {
        let need: Int
        var firstByteSeen: Bool
        let continuation: CheckedContinuation<Data, Error>
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var closed = false
    private var pendingRead: PendingRead?
    private var timeoutWorkItem: DispatchWorkItem?
    private var receiveActive = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func startPump() {
        queue.async { [weak self] in self?.pump() }
    }

    /// 连接目标地址并等待就绪。`localIP` 不为空时显式绑定 Wi-Fi 源地址，
    /// 避免 iOS 在蜂窝 + 热点同时在线时选错源地址，导致仪表按错误 IP 回连。
    static func connect(host: String, port: UInt16, name: String,
                        localIP: String? = nil,
                        timeout: TimeInterval = 5) async throws -> ZeehoMirrorChannel {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw ChannelError.network("\(name)连接", "端口非法 \(port)")
        }
        let queue = DispatchQueue(label: "zeeho.mirror.\(name)")
        let parameters = NWParameters.tcp
        if let localIP, !localIP.isEmpty {
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(localIP),
                                                        port: .any)
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            var timeoutItem: DispatchWorkItem!
            let finish: (Result<ZeehoMirrorChannel, Error>) -> Void = { result in
                lock.lock()
                let already = resumed
                resumed = true
                lock.unlock()
                guard !already else { return }
                timeoutItem.cancel()
                continuation.resume(with: result)
            }
            timeoutItem = DispatchWorkItem {
                connection.cancel()
                finish(.failure(ChannelError.timeout("\(name)连接")))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let channel = ZeehoMirrorChannel(connection: connection, queue: queue)
                    finish(.success(channel))
                    channel.startPump()
                case .failed(let error):
                    finish(.failure(ChannelError.network("\(name)连接", error.localizedDescription)))
                case .cancelled:
                    finish(.failure(ChannelError.closed("\(name)连接")))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                if let error {
                    let wrapped = ChannelError.network("写入", error.localizedDescription)
                    self?.fail(wrapped)
                    continuation.resume(throwing: wrapped)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// 定长读取。`waitForFirstByte` 为 true 时首字节不限时（通道可长时间静默），
    /// 一旦开始接收就在 `timeout` 内读完剩余部分。
    func readExactly(_ count: Int, timeout: TimeInterval = 5, waitForFirstByte: Bool = false) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { return }
                guard !self.closed else {
                    continuation.resume(throwing: ChannelError.closed("通道"))
                    return
                }
                if self.buffer.count >= count {
                    let data = Data(self.buffer.prefix(count))
                    self.buffer.removeFirst(count)
                    continuation.resume(returning: data)
                    return
                }
                self.pendingRead = PendingRead(need: count, firstByteSeen: !waitForFirstByte, continuation: continuation)
                self.armTimeout(count: count, gracePeriod: waitForFirstByte)
            }
        }
    }

    private func armTimeout(count: Int, gracePeriod: Bool) {
        timeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.pendingRead, pending.need == count else { return }
            self.pendingRead = nil
            pending.continuation.resume(throwing: ChannelError.timeout("仪表数据"))
        }
        timeoutWorkItem = item
        let interval: TimeInterval = gracePeriod ? max(120, 0) : 5
        queue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    /// 收到数据就往缓冲里灌，凑够 pendingRead 的量就唤醒等待方。
    private func pump() {
        guard !closed, !receiveActive else { return }
        receiveActive = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                self.receiveActive = false
                guard !self.closed else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    if let pending = self.pendingRead, !pending.firstByteSeen {
                        self.pendingRead?.firstByteSeen = true
                        self.armTimeout(count: pending.need, gracePeriod: false)
                    }
                    self.deliverIfPossible()
                }
                if let error {
                    self.fail(ChannelError.network("接收", error.localizedDescription))
                    return
                }
                if isComplete {
                    self.fail(ChannelError.closed("连接"))
                    return
                }
                self.pump()
            }
        }
    }

    private func deliverIfPossible() {
        guard let pending = pendingRead, buffer.count >= pending.need else { return }
        pendingRead = nil
        timeoutWorkItem?.cancel()
        let data = Data(buffer.prefix(pending.need))
        buffer.removeFirst(pending.need)
        pending.continuation.resume(returning: data)
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        closed = true
        timeoutWorkItem?.cancel()
        if let pending = pendingRead {
            pendingRead = nil
            pending.continuation.resume(throwing: error)
        }
        connection.cancel()
    }

    func close() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.closed = true
            self.timeoutWorkItem?.cancel()
            if let pending = self.pendingRead {
                self.pendingRead = nil
                pending.continuation.resume(throwing: ChannelError.closed("通道"))
            }
            self.connection.cancel()
        }
    }
}

/// 监听仪表回连的 TCP 服务端。
final class ZeehoMirrorListener {

    struct ListenerError: LocalizedError {
        let port: UInt16
        var errorDescription: String? { "端口 \(port) 监听失败" }
    }

    private var listener: NWListener?
    private let queue: DispatchQueue
    var onLog: ((String) -> Void)?
    private(set) var isReady = false
    private var stopped = false
    private var retryCount = 0

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// 新连接在监听队列上回调（连接已 start 并开始收包）。
    func start(port: UInt16, onConnection: @escaping (ZeehoMirrorChannel) -> Void) throws {
        guard let portValue = NWEndpoint.Port(rawValue: port) else { throw ListenerError(port: port) }
        stopped = false
        isReady = false
        retryCount = 0
        try createListener(port: port, portValue: portValue, onConnection: onConnection)
    }

    private func createListener(port: UInt16, portValue: NWEndpoint.Port,
                                onConnection: @escaping (ZeehoMirrorChannel) -> Void) throws {
        let parameters = NWParameters.tcp
        // 旧监听/旧连接刚关闭时端口会短暂处于占用状态；允许本地端口复用，
        // 否则 10922 会在“已监听”后异步失败，仪表永远连不上控制通道。
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: portValue)
        } catch {
            throw ListenerError(port: port)
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                self?.isReady = true
                self?.onLog?("TCP\(port) 监听就绪")
            case .failed(let error):
                self?.isReady = false
                self?.onLog?("TCP\(port) 监听失败：\(error.localizedDescription)")
                if port == 10922 {
                    self?.onLog?("TCP10922 控制端口被占用，请强制退出 CarWithin / 官方极核 App 或停止系统广播后重试")
                }
                guard let self, !self.stopped, self.retryCount < 2 else { return }
                self.retryCount += 1
                listener?.cancel()
                self.listener = nil
                self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, !self.stopped else { return }
                    try? self.createListener(port: port, portValue: portValue, onConnection: onConnection)
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let channel = ZeehoMirrorChannel(connection: connection, queue: self.queue)
            connection.stateUpdateHandler = { [weak self] state in
                if state == .ready {
                    channel.startPump()
                    self?.queue.async { onConnection(channel) }
                } else if case .failed = state {
                    channel.close()
                }
            }
            connection.start(queue: self.queue)
        }
        listener.start(queue: queue)
    }

    func stop() {
        stopped = true
        isReady = false
        listener?.cancel()
        listener = nil
    }
}
