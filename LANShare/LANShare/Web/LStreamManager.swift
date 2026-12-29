import Foundation

/// 网页投屏 / 远程相机流分发中心 (Android: stream/StreamManager.java)
/// 每个客户端共享同一份 H.264 fMP4 帧；慢客户端直接丢帧，不阻塞编码线程。
final class LStreamManager {
    static let screen = LStreamManager(statusCmd: WSCmd.screenStatus, camera: false)
    static let camera = LStreamManager(statusCmd: WSCmd.cameraStatus, camera: true)

    static let statusIdle = "idle"
    static let statusStarting = "starting"
    static let statusStreaming = "streaming"
    static let statusStopped = "stopped"
    static let statusError = "error"

    let statusCmd: Int
    let camera: Bool
    private let gate = NSLock()
    private var clients: [LWebSocketServer] = []

    private(set) var status: String = statusIdle
    private(set) var message: String = ""
    private(set) var mimeType: String = ""
    private(set) var width: Int = 0
    private(set) var height: Int = 0
    private(set) var rotate: Int = 0
    private(set) var session: Int = 0
    private(set) var front: Bool = false
    private(set) var audioActive: Bool = false
    private(set) var controlEnabled: Bool = false
    private(set) var audioMime: String = ""

    /// 原生端请求状态变化（例如应用内主动停止投屏）
    var onStartRequested: (() -> Void)?
    var onStopRequested: (() -> Void)?
    var onAudioRequested: ((Bool) -> Void)?
    var onCameraSwitchRequested: (() -> Void)?
    var onControlRequested: ((Bool) -> Void)?

    private init(statusCmd: Int, camera: Bool) {
        self.statusCmd = statusCmd
        self.camera = camera
    }

    // MARK: - 客户端

    func addClient(_ ws: LWebSocketServer) {
        gate.lock()
        clients.removeAll { $0.isClosed }
        clients.append(ws)
        gate.unlock()
        sendStatus(to: ws)
    }

    func removeClient(_ ws: LWebSocketServer) {
        gate.lock()
        clients.removeAll { $0 === ws }
        gate.unlock()
    }

    var hasClients: Bool {
        gate.lock()
        defer { gate.unlock() }
        return clients.contains { !$0.isClosed }
    }

    /// 带上首字节类型发的二进制帧 (Android: withType)
    func broadcast(type: UInt8, payload: Data) {
        var frame = Data([type])
        frame.append(payload)
        gate.lock()
        let targets = clients.filter { !$0.isClosed }
        gate.unlock()
        for ws in targets {
            try? ws.sendBinary([UInt8](frame))
        }
    }

    func sendText(_ text: String, to ws: LWebSocketServer) {
        try? ws.sendString(text)
    }

    func broadcastStatus() {
        gate.lock()
        let targets = clients.filter { !$0.isClosed }
        gate.unlock()
        for ws in targets { sendStatus(to: ws) }
    }

    /// 与 Android StreamManager.sendStatus 字段一致
    func statusPayload() -> [String: Any] {
        var obj: [String: Any] = [
            "cmd": statusCmd,
            "status": status,
            "session": session,
        ]
        if camera {
            obj["front"] = front
        }
        if !message.isEmpty { obj["message"] = message }
        if !camera {
            obj["audio"] = audioActive
            obj["control"] = controlEnabled
            // iOS 与 Android 一样以触屏为指针输入模型
            obj["input"] = "touch"
            obj["kb"] = "none"
            if !audioMime.isEmpty { obj["amime"] = audioMime }
        }
        if !mimeType.isEmpty {
            obj["mime"] = mimeType
            obj["width"] = width
            obj["height"] = height
            obj["rotate"] = rotate
        }
        return obj
    }

    private func sendStatus(to ws: LWebSocketServer) {
        try? ws.sendString(LJSON.string(statusPayload()))
    }

    // MARK: - 状态更新（由编码器回调）

    func update(status: String, message: String = "", mime: String? = nil,
                width: Int? = nil, height: Int? = nil, rotate: Int? = nil,
                audioActive: Bool? = nil, audioMime: String? = nil, front: Bool? = nil) {
        gate.lock()
        self.status = status
        self.message = message
        if let mime { self.mimeType = mime }
        if let width { self.width = width }
        if let height { self.height = height }
        if let rotate { self.rotate = rotate }
        if let audioActive { self.audioActive = audioActive }
        if let audioMime { self.audioMime = audioMime }
        if let front { self.front = front }
        if status == LStreamManager.statusStreaming || status == LStreamManager.statusStarting { session += 1 }
        gate.unlock()
        broadcastStatus()
    }

    func setControlEnabled(_ value: Bool) {
        gate.lock()
        controlEnabled = value
        gate.unlock()
        broadcastStatus()
    }

    // MARK: - 网页命令

    func handleCommand(_ cmd: Int, json: [String: Any], ws: LWebSocketServer) {
        switch cmd {
        case WSCmd.screenStart, WSCmd.cameraStart:
            if status == LStreamManager.statusIdle || status == LStreamManager.statusStopped || status == LStreamManager.statusError {
                update(status: LStreamManager.statusStarting)
                onStartRequested?()
            }
        case WSCmd.screenStop, WSCmd.cameraStop:
            if status != LStreamManager.statusIdle {
                onStopRequested?()
                update(status: LStreamManager.statusStopped)
            }
        case WSCmd.cameraSwitch:
            onCameraSwitchRequested?()
        case WSCmd.screenAudio:
            let on = (json["on"] as? NSNumber)?.boolValue ?? false
            audioActive = on
            onAudioRequested?(on)
            broadcastStatus()
        case WSCmd.screenControlEnable:
            onControlRequested?(true)
        case WSCmd.screenControlDisable:
            onControlRequested?(false)
        case WSCmd.ping:
            try? ws.sendString(LJSON.string(["cmd": WSCmd.pong]))
        default:
            break
        }
    }
}
