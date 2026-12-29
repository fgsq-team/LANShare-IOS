import Foundation
import AVFoundation
import CoreMedia
import Combine
import UIKit

/// 软件内投屏 V5 直连观看端 (Android: stream/ScreenCastReceiver.java)
/// 握手：V5(-3) + 本机 JSON + FS_SCREEN_SHARE(1114) + config JSON → FS_AGREE(1102)
/// 之后每条帧为 int type; int length; byte[length]（大端序，与 DataOutputStream 一致）。
final class LStreamReceiver: ObservableObject {
    static let shared = LStreamReceiver()

    @Published private(set) var isConnected = false
    @Published private(set) var isSending = false
    @Published private(set) var peerName: String = ""
    @Published private(set) var statusText: String = "未连接"
    @Published private(set) var videoWidth: Int = 0
    @Published private(set) var videoHeight: Int = 0
    @Published private(set) var controlEnabled = false
    @Published private(set) var audioMuted = false
    /// 对端指针输入模型："touch"(安卓/手机) / "cursor"(电脑触摸板)，来自 TYPE_CONTROL_STATUS
    @Published private(set) var inputModel: String = "touch"
    /// 对端远程键盘通道："ime" / "node" / "none"，来自 TYPE_CONTROL_STATUS
    @Published private(set) var keyboardMode: String = "none"

    /// SwiftUI 视图把 AVSampleBufferDisplayLayer 挂到此处
    var videoLayer: AVSampleBufferDisplayLayer? {
        didSet {
            let newRenderer = videoLayer?.sampleBufferRenderer
            videoQueue.async { [weak self] in
                guard let self else { return }
                if self.renderer !== newRenderer {
                    self.renderer?.stopRequestingMediaData()
                }
                self.renderer = newRenderer
                self.pendingFrames.removeAll(keepingCapacity: true)
                self.requestingMediaData = false
                self.waitForIDR = true
                self.layerFailLogged = false
                self.videoEnqueued = false
                self.videoStatAt = 0
                self.readyFalseAt = 0
            }
        }
    }
    /// socket 只做阻塞读和帧边界拆分，不做 H.264 扫描/拷贝。
    /// 大画面变化时单帧会突然变大，若在收包线程里转 AVCC、建 CMSampleBuffer，
    /// 内核接收缓冲不能及时排空，对端就会丢帧降码率，表现为运动画面卡 1~2 秒。
    private let receiveQueue = DispatchQueue(label: "fgsqw.lanshare.cast.receive", qos: .userInteractive)
    /// 控制帧按发送顺序串行写出；不能每次触摸都向全局并发池扔一个任务。
    private let sendQueue = DispatchQueue(label: "fgsqw.lanshare.cast.send", qos: .userInitiated)
    /// 音频状态只在 audioQueue 上访问。
    /// 关键原因：AVSampleBufferAudioRenderer.enqueue 在未就绪时会阻塞调用线程，
    /// 以前在 DispatchQueue.main 上入队——网络抖动让一批音频帧集中到达时，主线程被卡住 1~2 秒，
    /// 界面和画面一起停住；现在独立队列 + 就绪检查 + 丢旧帧追赶（对齐 Android AUDIO_QUEUE_LIMIT）。
    private let audioQueue = DispatchQueue(label: "fgsqw.lanshare.cast.audio", qos: .userInteractive)
    private var audioRenderer: AVSampleBufferAudioRenderer?
    private var audioSynchronizer: AVSampleBufferRenderSynchronizer?
    /// 只存裸 AAC 包；CMSampleBuffer 与其 PTS 在 renderer 真正要收的那一刻才创建（pumpAudio），
    /// 否则"收帧时分配 PTS + 队列丢最旧"会让播放时间轴出现大空洞（启动期攒批时尤其明显）。
    private var audioPackets: [Data] = []
    private var audioRequesting = false
    /// 音频侧每秒诊断（仅 audioQueue）：区分"对端根本没推 AAC"和"本机没播出来"
    private var audioStatAt: TimeInterval = 0
    private var statAudioConfigs = 0
    private var statAudioFrames = 0
    private var statAudioEnqueued = 0
    private var statAudioDropped = 0
    private var statAudioMaxPending = 0
    private var statAudioCatchups = 0
    /// 一帧 AAC-LC = 1024 samples @48kHz；对齐 Android decodeAudio 的 audioInputPtsUs += 21333
    private static let audioFrameUs: Int64 = 21_333
    /// 播放预缓冲（对齐 Android AudioTrack 低延迟缓冲 ~50ms）
    private static let audioLeadUs: Int64 = 60_000
    /// 领先播放时钟超过这个值说明突发堆积，重新锚定避免越播越晚
    private static let audioMaxLeadUs: Int64 = 400_000
    /// 播放时间轴是否已锚定到同步器时钟
    private var audioClockAnchored = false
    /// 音视频格式只在各自串行队列访问，避免收包线程与渲染线程竞争。
    private var audioFormat: CMAudioFormatDescription?
    private var videoFormat: CMVideoFormatDescription?
    private var stream: LTcpStream?
    private let gate = NSLock()
    private var running = false
    private var session = 0
    private var audioMutedFlag = false
    private var config: LStreamCastConfig?
    /// 以下视频时间轴、参数集和格式状态仅 videoQueue 访问。
    /// 对端 MONOTONIC 微秒 → 本机 0 起始媒体时间（对齐 Android ScreenCastReceiver.toRenderPts）
    private var remotePtsBaseUs: Int64?
    private var lastMediaPtsUs: Int64 = 0
    private var audioPtsUs: Int64 = 0
    private var currentWidth = 0
    private var currentHeight = 0
    /// 上一次的 SPS/PPS，用来判断 videoConfig 是真的变了还是重复下发
    private var lastParameterSets: [Data]?
    /// 视频串行队列同时负责 Annex-B → AVCC、CMSampleBuffer 创建与按显示层节奏 enqueue。
    /// 收包线程不再做这些随帧大小增长的工作，避免大帧处理期间堵死 TCP 读取。
    private let videoQueue = DispatchQueue(label: "fgsqw.lanshare.cast.video", qos: .userInteractive)
    private let keyReqLock = NSLock()
    private var lastKeyFrameRequestAt: TimeInterval = 0
    // 以下状态仅 videoQueue 访问
    private var renderer: AVSampleBufferVideoRenderer?
    private var pendingFrames: [LPendingVideo] = []
    /// 参数集变化 / 解码失败 / 丢过参考帧后，必须等下一个 IDR 才能继续喂
    private var waitForIDR = true
    /// 是否已向 renderer 注册 requestMediaDataWhenReady 拉取回调
    private var requestingMediaData = false
    /// 已显示的首帧/失败等诊断，便于从日志确认黑屏卡在哪一步
    private var videoEnqueued = false
    private var layerFailLogged = false
    /// 渲染侧每秒诊断（仅 videoQueue）：入队帧数 / 整段丢弃次数 / 峰值积压 / 关键帧请求数
    private var videoStatAt: TimeInterval = 0
    private var statEnqueued = 0
    private var statDropped = 0
    private var statMaxPending = 0
    private var statKeyReqs = 0
    private var readyFalseAt: TimeInterval = 0
    private var statNotReadyMs: Double = 0
    private var statMaxNotReadyMs: Double = 0
    private var statParsed = 0
    private var statParseMs: Double = 0
    private var statMaxParseMs: Double = 0
    private var statMaxScheduleMs: Double = 0
    /// 触控帧自增序号（对齐 Android TouchController.handleLiveTouch 的 seq 丢点自检）
    private var touchSeq = 0
    // 以下仅收包线程访问：每秒收包统计
    private var recvStatAt: TimeInterval = 0
    private var recvFrames = 0
    private var recvBytes = 0
    private var recvKeys = 0

    /// 排队等待喂给显示层的视频样本；arrivedAt 用来按"落后多久"判断该不该跳帧
    private struct LPendingVideo {
        let sample: CMSampleBuffer
        let isKey: Bool
        let arrivedAt: TimeInterval
    }

    struct LStreamCastConfig {
        var audio: Bool = true
        var name: String = ""
        var highQuality: Bool = true
    }

    // MARK: - 观看端

    /// 向对端发起投屏请求并进入接收循环
    func startViewer(device: Device, service: LANService, config: LStreamCastConfig? = nil) {
        stop()
        gate.lock()
        session += 1
        running = true
        remotePtsBaseUs = nil
        lastMediaPtsUs = 0
        currentWidth = 0
        currentHeight = 0
        lastParameterSets = nil
        audioPtsUs = 0
        touchSeq = 0
        controlEnabled = false
        inputModel = "touch"
        keyboardMode = "none"
        self.config = config ?? LStreamCastConfig(audio: true, name: LSettings.shared.devName, highQuality: true)
        let mySession = session
        gate.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == mySession else { return }
            self.statusText = "正在连接 \(device.devName)…"
        }
        receiveQueue.async { [weak self] in
            self?.runViewer(device: device, service: service, session: mySession)
        }
    }

    private func runViewer(device: Device, service: LANService, session mySession: Int) {
        let port = device.devPort > 0 ? Int(device.devPort) : Int(LSettings.shared.tcpPort)
        let stream: LTcpStream
        do {
            stream = try LTcpStream.connect(host: device.devIP, port: port, timeoutSeconds: 8)
        } catch {
            finish("连接失败：\(error.localizedDescription)", session: mySession)
            return
        }
        gate.lock()
        guard running, session == mySession else {
            gate.unlock()
            stream.close()
            return
        }
        self.stream = stream
        gate.unlock()

        do {
            // 与 Android LANService.makeSocket 一致：TCP 连接建立后必须先写 4 字节 magic，
            // 服务端 TcpServerManager.snoop 才认得这是 LAN 二进制协议；漏写会被直接断开。
            try stream.writeInt(LConst.magicNum)
            var local = service.deviceManager.matchLocalDevice(for: device)
                ?? service.deviceManager.selfDevices.first
                ?? device
            local.devMode = LSelfDeviceType.value
            try stream.writeInt(LCmd.newVersion5)
            try stream.writeString(local.jsonString)
            try stream.writeInt(LCmd.fsScreenShare)
            let cfg = self.config ?? LStreamCastConfig(audio: true, name: LSettings.shared.devName, highQuality: true)
            try stream.writeString(LJSON.string([
                "audio": cfg.audio,
                "name": cfg.name,
                "highQuality": cfg.highQuality,
            ]))
            // 安卓被控方要弹确认框让用户同意，给足等待时间；同意后再恢复无超时的实时读
            stream.setReadTimeout(seconds: 120)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == mySession else { return }
                self.statusText = "等待 \(device.devName) 同意投屏…"
            }
            let response = try stream.readInt()
            stream.setReadTimeout(seconds: 0)
            guard response == LCmd.fsAgree else {
                finish("对方拒绝了投屏请求", session: mySession)
                return
            }
        } catch {
            finish("投屏握手失败：\(error.localizedDescription)", session: mySession)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == mySession else { return }
            self.isConnected = true
            self.isSending = true
            self.peerName = device.devName
            self.statusText = "投屏中"
            self.setupAudioIfNeeded()
        }
        sendFrame(type: ScreenCastProtocol.keyFrameRequest, payload: Data())
        recvStatAt = 0
        recvFrames = 0
        recvBytes = 0
        recvKeys = 0

        while isActive(session: mySession) {
            do {
                // 帧头 8 字节一次读完，省一次 recv；载荷直接读进 Data
                let header = try stream.readFully(8)
                let type = LByte.bytesToInt(header, 0)
                let length = LByte.bytesToInt(header, 4)
                guard length >= 0, length <= 32 * 1024 * 1024 else { break }
                let payload = length > 0 ? try stream.readData(Int(length)) : Data()
                handleFrame(type: type, payload: payload, session: mySession)
            } catch {
                break
            }
        }
        finish("投屏已结束", session: mySession)
    }

    private func isActive(session mySession: Int) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        return running && session == mySession
    }

    // MARK: - 帧解析

    private func handleFrame(type: Int32, payload: Data, session mySession: Int) {
        switch type {
        case ScreenCastProtocol.videoConfig, ScreenCastProtocol.videoFrame:
            if type == ScreenCastProtocol.videoFrame, payload.count >= 9 {
                recvFrames += 1
                recvBytes += payload.count
                if payload[0] != 0 { recvKeys += 1 }
                logRecvStatsIfNeeded()
            }
            let receivedAt = ProcessInfo.processInfo.systemUptime
            // 网络线程立即返回继续 recv；所有随帧大小增长的解析/拷贝都在 videoQueue。
            videoQueue.async { [weak self] in
                guard let self, self.session == mySession else { return }
                self.handleVideoOnQueue(type: type, payload: payload, receivedAt: receivedAt, session: mySession)
            }

        case ScreenCastProtocol.audioConfig, ScreenCastProtocol.audioFrame:
            // AAC 样本创建也不再占用 socket 收包线程。
            audioQueue.async { [weak self] in
                guard let self, self.session == mySession else { return }
                self.handleAudioOnQueue(type: type, payload: payload)
            }

        case ScreenCastProtocol.controlStatus:
            // {"enabled":bool,"input":"touch"/"cursor","kb":"ime"/"node"/"none"}
            guard let json = LJSON.object(from: String(decoding: payload, as: UTF8.self)) else { return }
            let enabled = (json["enabled"] as? NSNumber)?.boolValue ?? false
            let input = json["input"] as? String ?? "touch"
            let kb = json["kb"] as? String ?? "none"
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == mySession else { return }
                self.controlEnabled = enabled
                self.inputModel = input
                self.keyboardMode = kb
            }

        case ScreenCastProtocol.stop:
            finish("对方已停止投屏", session: mySession)

        default:
            break
        }
    }

    /// H.264 配置与帧解析，仅在 videoQueue 调用。
    private func handleVideoOnQueue(type: Int32, payload: Data, receivedAt: TimeInterval, session mySession: Int) {
        let scheduleMs = max(0, (ProcessInfo.processInfo.systemUptime - receivedAt) * 1000)
        statMaxScheduleMs = max(statMaxScheduleMs, scheduleMs)

        if type == ScreenCastProtocol.videoConfig {
            // int width; int height; Annex-B SPS+PPS（Android ScreenCastSender.onVideoConfig）
            guard payload.count >= 8 else { return }
            let width = Int(Self.readBE32(payload, 0))
            let height = Int(Self.readBE32(payload, 4))
            let nals = Self.annexBParameterSets(payload, offset: 8)
            // 安卓部分编码器会把同一套参数集输出两遍（SPS,SPS,PPS,PPS）或混入 SEI；
            // 按 NAL 类型挑第一份 SPS + 第一份 PPS，顺序固定。
            let parameterSets = Self.pickParameterSets(nals)
            guard !parameterSets.isEmpty else {
                LLog.error("投屏 videoConfig 未解析出参数集 nals=\(nals.count)")
                return
            }
            var fmt: CMVideoFormatDescription?
            let pointers = parameterSets.toUnsafePointers()
            defer { pointers.forEach { $0.deallocate() } }
            let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: parameterSets.count,
                parameterSetPointers: pointers.map { UnsafePointer($0) },
                parameterSetSizes: parameterSets.map { $0.count },
                nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            guard status == noErr, let fmt else {
                LLog.error("投屏 videoConfig 创建格式描述失败 status=\(status) sets=\(parameterSets.count)")
                return
            }
            let sizeChanged = currentWidth != 0 && (currentWidth != width || currentHeight != height)
            let setsChanged = lastParameterSets != parameterSets
            let changed = currentWidth == 0 || sizeChanged || setsChanged
            currentWidth = width
            currentHeight = height
            lastParameterSets = parameterSets
            videoFormat = fmt
            if sizeChanged || remotePtsBaseUs == nil {
                remotePtsBaseUs = nil
                lastMediaPtsUs = 0
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == mySession else { return }
                self.videoWidth = width
                self.videoHeight = height
            }
            applyVideoConfig(changed: changed)
            return
        }

        // byte keyFrame; long ptsUs; Annex-B。网络缓冲不再先切片复制成另一份 Data。
        guard payload.count >= 9, let fmt = videoFormat else { return }
        let isKey = payload[0] != 0
        let ptsUs = toMediaPts(Self.readBE64(payload, 1))
        let parseStart = ProcessInfo.processInfo.systemUptime
        guard let sample = Self.makeSampleBuffer(data: payload, offset: 9,
                                                 format: fmt, ptsUs: ptsUs,
                                                 isKeyFrame: isKey) else {
            LLog.error("投屏视频帧构造 CMSampleBuffer 失败 len=\(payload.count) key=\(isKey)")
            return
        }
        let parseMs = (ProcessInfo.processInfo.systemUptime - parseStart) * 1000
        statParsed += 1
        statParseMs += parseMs
        statMaxParseMs = max(statMaxParseMs, parseMs)
        deliverVideo(sample, isKey: isKey, arrivedAt: receivedAt)
    }

    /// AAC 配置与样本创建，仅在 audioQueue 调用。
    private func handleAudioOnQueue(type: Int32, payload: Data) {
        if type == ScreenCastProtocol.audioConfig {
            statAudioConfigs += 1
            logAudioStatsIfNeeded()
            guard payload.count > 8 else {
                LLog.error("投屏音频配置帧过短 len=\(payload.count)")
                return
            }
            setupAudioOnQueue(asc: payload, offset: 8)
            return
        }
        statAudioFrames += 1
        logAudioStatsIfNeeded()
        guard !audioMutedFlag, payload.count > 8, audioFormat != nil else { return }
        // 收包线程/audioQueue 只切出裸 AAC 包并入队，不分配播放时间、不建 CMSampleBuffer。
        enqueueAudioPacket(Data(payload[8...]))
    }

    /// 每秒一行音频诊断：收帧=0 说明被控端没开内录（Android Q+ / RECORD_AUDIO / 未被静音），
    /// 收帧正常但入队=0 → 本机格式或渲染器问题；状态=2 或时间不走 → AVAudioSession 未激活/渲染失败。
    private func logAudioStatsIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        if audioStatAt == 0 {
            audioStatAt = now
            return
        }
        let dt = now - audioStatAt
        guard dt >= 1.0 else { return }
        let r = audioRenderer
        let err = r?.error.map { "\($0)" } ?? "nil"
        let time = audioSynchronizer.map { String(format: "%.2f", CMTimeGetSeconds($0.currentTime())) } ?? "-"
        let nowUs = Int64(CMTimeGetSeconds(audioSynchronizer?.currentTime() ?? .zero) * 1_000_000)
        let leadMs = audioClockAnchored ? (audioPtsUs - nowUs) / 1000 : 0
        LLog.debug(String(format: "投屏音频 配置=%d 收帧=%d/s 入队=%d 丢旧=%d 峰值积压=%d 追赶=%d 提前=%lldms 状态=%d 时间=%@s 格式=%@ 错误=%@",
                          statAudioConfigs, statAudioFrames, statAudioEnqueued, statAudioDropped,
                          statAudioMaxPending, statAudioCatchups, leadMs,
                          r?.status.rawValue ?? -1, time,
                          audioFormat != nil ? "有" : "无", err))
        audioStatAt = now
        statAudioFrames = 0
        statAudioConfigs = 0
        statAudioEnqueued = 0
        statAudioDropped = 0
        statAudioMaxPending = 0
        statAudioCatchups = 0
    }

    /// 生成下一帧的播放时间轴（仅 audioQueue）。
    /// Android 用 AudioTrack.write(PCM) 按播放速度驱动、PTS 只给解码器排序，落后 120ms 就 flush 追赶；
    /// iOS 的 AVSampleBufferAudioRenderer 则按 sample 的 presentationTimeStamp 对照
    /// AVSampleBufferRenderSynchronizer 的墙钟时钟排期。若像以前那样让 PTS 从 0 按"收到的帧数"
    /// 递增，网络攒批/抖动一来 PTS 就落后于时钟，样本被判迟到丢弃、时间轴出现空洞，
    /// 表现就是断续且每帧只剩一小段"嘟"声。这里让 PTS 始终锚定当前播放时钟并连续递增。
    private func nextAudioPtsUs() -> Int64 {
        let nowUs = Int64(CMTimeGetSeconds(audioSynchronizer?.currentTime() ?? .zero) * 1_000_000)
        let floor = nowUs + Self.audioLeadUs
        if !audioClockAnchored {
            audioPtsUs = floor
            audioClockAnchored = true
        } else if audioPtsUs < floor || audioPtsUs > nowUs + Self.audioMaxLeadUs {
            // 落后或突发堆积：清掉带旧 PTS 的积压样本，把时间轴接到当前时刻之后。
            // 清队列不会在 renderer 侧留下空洞——被清掉的都是尚未入队且 PTS 已过期的样本。
            audioPackets.removeAll(keepingCapacity: true)
            audioPtsUs = floor
            statAudioCatchups += 1
        }
        let pts = audioPtsUs
        audioPtsUs += Self.audioFrameUs
        return pts
    }

    // MARK: - 视频渲染（仅 videoQueue 访问）

    /// 参数集/分辨率真的变了：清掉积压、flush 解码会话，等下一个 IDR 重建参考链
    private func applyVideoConfig(changed: Bool) {
        guard changed else { return }
        pendingFrames.removeAll(keepingCapacity: true)
        waitForIDR = true
        layerFailLogged = false
        videoEnqueued = false
        renderer?.flush()
        requestKeyFrameThrottled()
    }

    /// 排队上限：攒到 0.6 秒还没喂进显示层（解码器或显示层已经跟不上）才整段丢弃等关键帧。
    /// 参考 Android ScreenCastReceiver：MediaCodec 输入缓冲拿不到才丢帧+要关键帧，
    /// 从不因为"暂时忙一下"就丢整段；以前 8 帧（60fps 下仅 130ms）就清队等 IDR，
    /// 画面一大面积变化解码稍慢就触发，每次都要等编码器重新出 IDR → 卡 1~2 秒。
    private static let maxPendingFrames = 36
    private static let maxPendingAge: TimeInterval = 0.6

    /// 收包线程把建好的样本交到这里排队；真正的入队由 renderer 的就绪回调按它的节奏拉取。
    private func deliverVideo(_ sample: CMSampleBuffer, isKey: Bool, arrivedAt: TimeInterval) {
        guard let renderer else { return }
        logVideoStatsIfNeeded(renderer)
        let now = ProcessInfo.processInfo.systemUptime
        if renderer.status == .failed {
            logRendererFailure(renderer)
            renderer.stopRequestingMediaData()
            requestingMediaData = false
            renderer.flush()
            pendingFrames.removeAll(keepingCapacity: true)
            waitForIDR = true
            requestKeyFrameThrottled()
        }
        if waitForIDR && !isKey { return }
        let tooOld = pendingFrames.first.map { now - $0.arrivedAt > Self.maxPendingAge } ?? false
        if tooOld || pendingFrames.count >= Self.maxPendingFrames {
            pendingFrames.removeAll(keepingCapacity: true)
            statDropped += 1
            if !isKey {
                waitForIDR = true
                requestKeyFrameThrottled()
                return
            }
        }
        pendingFrames.append(LPendingVideo(sample: sample, isKey: isKey, arrivedAt: arrivedAt))
        statMaxPending = max(statMaxPending, pendingFrames.count)
        startMediaDataRequestIfNeeded()
    }

    private func startMediaDataRequestIfNeeded() {
        guard let renderer, !requestingMediaData else { return }
        requestingMediaData = true
        renderer.requestMediaDataWhenReady(on: videoQueue) { [weak self] in
            self?.pumpVideo()
        }
    }

    /// renderer 就绪时调用：把它现在能接收的帧一次喂完，喂不动就等下一次回调，绝不丢帧
    private func pumpVideo() {
        guard let renderer else {
            requestingMediaData = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if renderer.isReadyForMoreMediaData, readyFalseAt != 0 {
            let span = now - readyFalseAt
            statNotReadyMs += span * 1000
            statMaxNotReadyMs = max(statMaxNotReadyMs, span * 1000)
            readyFalseAt = 0
        }
        while renderer.isReadyForMoreMediaData {
            if renderer.status == .failed {
                logRendererFailure(renderer)
                renderer.stopRequestingMediaData()
                requestingMediaData = false
                renderer.flush()
                pendingFrames.removeAll(keepingCapacity: true)
                waitForIDR = true
                requestKeyFrameThrottled()
                return
            }
            guard !pendingFrames.isEmpty else {
                requestingMediaData = false
                renderer.stopRequestingMediaData()
                return
            }
            let next = pendingFrames.removeFirst()
            if waitForIDR {
                guard next.isKey else { continue }
                waitForIDR = false
            }
            renderer.enqueue(next.sample)
            statEnqueued += 1
            if !videoEnqueued {
                videoEnqueued = true
                LLog.debug("投屏首帧已入队 key=\(next.isKey)")
            }
        }
        // 出循环：显示层此刻忙，记下开始时间，下次就绪时统计阻塞时长
        if readyFalseAt == 0 { readyFalseAt = now }
    }

    /// 每秒一行渲染侧诊断，直接从 Console（subsystem fgsqw.lanshare）就能判断卡在哪：
    /// 收包 fps/码率 正常但 notReadyMs 高 → 解码/显示层跟不上；dropped 涨 → 队列积压被整段跳帧；
    /// keyReq 频繁 → 关键帧请求风暴（会拖垮发送端码率）。
    private func logVideoStatsIfNeeded(_ renderer: AVSampleBufferVideoRenderer) {
        let now = ProcessInfo.processInfo.systemUptime
        if videoStatAt == 0 {
            videoStatAt = now
            return
        }
        let dt = now - videoStatAt
        guard dt >= 1.0 else { return }
        if statEnqueued > 0 || statDropped > 0 || statKeyReqs > 0 || renderer.status != .unknown {
            LLog.debug(String(format: "投屏渲染 入队=%d/s 丢弃=%d 峰值积压=%d 未就绪=%.0fms(最长%.0fms) 解析=%d帧/%.1fms(最长%.1fms) 调度最长=%.1fms 关键帧请求=%d 状态=%d 待IDR=%@",
                              statEnqueued, statDropped, statMaxPending, statNotReadyMs, statMaxNotReadyMs,
                              statParsed, statParseMs, statMaxParseMs, statMaxScheduleMs,
                              statKeyReqs, renderer.status.rawValue, waitForIDR ? "是" : "否"))
        }
        videoStatAt = now
        statEnqueued = 0
        statDropped = 0
        statMaxPending = 0
        statKeyReqs = 0
        statNotReadyMs = 0
        statMaxNotReadyMs = 0
        statParsed = 0
        statParseMs = 0
        statMaxParseMs = 0
        statMaxScheduleMs = 0
    }

    /// 收包侧每秒一行：fps / 码率 / 关键帧数（仅收包线程）
    private func logRecvStatsIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        if recvStatAt == 0 {
            recvStatAt = now
            return
        }
        let dt = now - recvStatAt
        guard dt >= 1.0 else { return }
        LLog.debug(String(format: "投屏收包 fps=%.0f %.0fKB/s 关键帧=%d 帧=%d",
                          Double(recvFrames) / dt, Double(recvBytes) / dt / 1024, recvKeys, recvFrames))
        recvStatAt = now
        recvFrames = 0
        recvBytes = 0
        recvKeys = 0
        // 视频有在收时每秒也报一次音频状态：即使一帧 AAC 都没来，也能从日志看出
        // "对端没推" 而不是 "本机没播"。
        audioQueue.async { [weak self] in self?.logAudioStatsIfNeeded() }
    }

    private func logRendererFailure(_ renderer: AVSampleBufferVideoRenderer) {
        guard !layerFailLogged else { return }
        layerFailLogged = true
        let err = renderer.error.map { "\($0)" } ?? "nil"
        LLog.error("投屏显示层解码失败(\(err))，刷新并等待关键帧")
    }

    private func resetVideoPipeline() {
        pendingFrames.removeAll(keepingCapacity: true)
        requestingMediaData = false
        renderer?.stopRequestingMediaData()
        renderer?.flush()
        waitForIDR = true
        layerFailLogged = false
        videoEnqueued = false
        videoStatAt = 0
        readyFalseAt = 0
        statEnqueued = 0
        statDropped = 0
        statMaxPending = 0
        statKeyReqs = 0
        statNotReadyMs = 0
        statMaxNotReadyMs = 0
        statParsed = 0
        statParseMs = 0
        statMaxParseMs = 0
        statMaxScheduleMs = 0
        keyReqLock.lock()
        lastKeyFrameRequestAt = 0
        keyReqLock.unlock()
    }

    /// 关键帧请求限流：500ms 内最多一次（对齐 Android ScreenCastReceiver.requestKeyFrame）
    private func requestKeyFrameThrottled() {
        let now = ProcessInfo.processInfo.systemUptime
        keyReqLock.lock()
        let allow = now - lastKeyFrameRequestAt >= 0.5
        if allow { lastKeyFrameRequestAt = now }
        keyReqLock.unlock()
        guard allow else { return }
        statKeyReqs += 1
        sendFrame(type: ScreenCastProtocol.keyFrameRequest, payload: Data())
    }

    /// 把对端 MONOTONIC 微秒转换为本机 0 起始媒体时间轴（对齐 Android ScreenCastReceiver.toRenderPts）
    private func toMediaPts(_ remoteUs: Int64) -> Int64 {
        if let base = remotePtsBaseUs {
            var media = remoteUs - base
            if media < 0 || media - lastMediaPtsUs > 300_000 {
                media = lastMediaPtsUs + 16_000
                remotePtsBaseUs = remoteUs - media
            }
            if media <= lastMediaPtsUs { media = lastMediaPtsUs + 1 }
            lastMediaPtsUs = media
            return media
        }
        remotePtsBaseUs = remoteUs
        lastMediaPtsUs = 0
        return 0
    }

    // MARK: - 反向控制帧

    /// 整帧一次写入，避免多个控制帧的 8 字节头与载荷在并发写时交错
    func sendFrame(type: Int32, payload: Data) {
        gate.lock()
        let stream = self.stream
        let active = running
        gate.unlock()
        guard active, let stream else { return }
        var frame = Data()
        frame.append(contentsOf: Self.be32(type))
        frame.append(contentsOf: Self.be32(Int32(payload.count)))
        frame.append(payload)
        sendQueue.async { try? stream.writeData(frame) }
    }

    private static func be32(_ value: Int32) -> [UInt8] {
        let u = UInt32(bitPattern: value)
        return [UInt8((u >> 24) & 0xFF), UInt8((u >> 16) & 0xFF), UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)]
    }

    func requestKeyFrame() {
        keyReqLock.lock()
        lastKeyFrameRequestAt = ProcessInfo.processInfo.systemUptime
        keyReqLock.unlock()
        sendFrame(type: ScreenCastProtocol.keyFrameRequest, payload: Data())
    }

    func setAudioMuted(_ muted: Bool) {
        audioMutedFlag = muted
        DispatchQueue.main.async { [weak self] in self?.audioMuted = muted }
        let json = LJSON.string(["enabled": !muted])
        sendFrame(type: ScreenCastProtocol.audioMute, payload: Data(json.utf8))
    }

    /// 触控采样，字段与 Android ScreenCastViewerActivity.sendTouchPoint / TouchController.handleLiveTouch 一致
    /// btn: 鼠标指针模式的键位号（0 左键 / 2 右键），普通触摸固定 0
    func sendTouch(phase: String, id: Int, x: Double, y: Double, dt: Int64,
                   pts: [[Double]]? = nil, via: String? = nil, btn: Int = 0) {
        gate.lock()
        touchSeq += 1
        let seq = touchSeq
        gate.unlock()
        var dict: [String: Any] = [
            "phase": phase,
            "id": id,
            "x": min(max(x, 0), 1),
            "y": min(max(y, 0), 1),
            "dt": max(0, dt),
            "t": Int64(ProcessInfo.processInfo.systemUptime * 1000),
            "seq": seq,
            "btn": btn,
        ]
        if let via { dict["via"] = via }
        if let pts { dict["pts"] = pts }
        sendFrame(type: ScreenCastProtocol.touch, payload: Data(LJSON.string(dict).utf8))
    }

    func sendKey(_ key: String) {
        sendFrame(type: ScreenCastProtocol.key, payload: Data(LJSON.string(["key": key]).utf8))
    }

    func sendText(_ text: String) {
        sendFrame(type: ScreenCastProtocol.text, payload: Data(LJSON.string(["text": text]).utf8))
    }

    func sendKeyEvent(_ dict: [String: Any]) {
        sendFrame(type: ScreenCastProtocol.keyEvent, payload: Data(LJSON.string(dict).utf8))
    }

    func sendScroll(x: Double, y: Double, dx: Double, dy: Double) {
        let dict: [String: Any] = [
            "x": min(max(x, 0), 1), "y": min(max(y, 0), 1),
            "dx": dx, "dy": dy,
        ]
        sendFrame(type: ScreenCastProtocol.scroll, payload: Data(LJSON.string(dict).utf8))
    }

    func stopSending() { stop() }

    func stop() {
        gate.lock()
        session += 1
        running = false
        let stream = self.stream
        self.stream = nil
        gate.unlock()
        if let stream {
            // 结束帧同步写出后再关连接，保证对端收到明确的 TYPE_STOP
            try? stream.writeInt(ScreenCastProtocol.stop)
            try? stream.writeInt(0)
            stream.close()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isConnected = false
            self.isSending = false
            self.controlEnabled = false
            self.statusText = "未连接"
            self.videoQueue.async { [weak self] in
                guard let self else { return }
                self.resetVideoPipeline()
                self.videoFormat = nil
                self.lastParameterSets = nil
                self.remotePtsBaseUs = nil
                self.lastMediaPtsUs = 0
            }
            self.teardownAudio()
        }
    }

    private func finish(_ text: String, session mySession: Int) {
        gate.lock()
        guard session == mySession else {
            gate.unlock()
            return
        }
        running = false
        let stream = self.stream
        self.stream = nil
        gate.unlock()
        stream?.close()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == mySession else { return }
            self.isConnected = false
            self.isSending = false
            self.controlEnabled = false
            self.statusText = text
            self.videoQueue.async { [weak self] in
                guard let self else { return }
                self.resetVideoPipeline()
                self.videoFormat = nil
                self.lastParameterSets = nil
                self.remotePtsBaseUs = nil
                self.lastMediaPtsUs = 0
            }
            self.teardownAudio()
        }
    }

    // MARK: - AAC 音频渲染（状态仅 audioQueue 访问）

    /// 连接建立后预建音频渲染器；真正重建在 audioQueue 上串行进行
    private func setupAudioIfNeeded() {
        audioQueue.async { [weak self] in
            guard let self, self.audioRenderer == nil else { return }
            self.installAudioOnQueue()
        }
    }

    private func installAudioOnQueue() {
        // AVSampleBufferAudioRenderer 走 AVAudioSession 输出：不显式设成 .playback 并激活，
        // iOS 默认 SoloAmbient 会被静音键/铃声开关掐掉，且自定义渲染拿不到输出通路 → 完全无声。
        // 对齐 Android 接收端 AudioTrack 的 STREAM_MUSIC 行为：投屏期间独占播放类别。
        activateAudioSession()
        let renderer = AVSampleBufferAudioRenderer()
        let synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.addRenderer(renderer)
        renderer.volume = 1.0
        audioRenderer = renderer
        audioSynchronizer = synchronizer
        audioPackets.removeAll(keepingCapacity: true)
        audioRequesting = false
        audioClockAnchored = false
        // 同步器时钟从 0 起步；第一帧 PTS 会锚定到当前时钟 + 预缓冲（nextAudioPtsUs）
        synchronizer.setRate(1, time: .zero)
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            LLog.debug("投屏音频会话已激活 category=\(session.category.rawValue) rate=\(session.sampleRate)")
        } catch {
            LLog.error("投屏音频会话激活失败：\(error.localizedDescription)")
        }
    }

    /// 卸载音频渲染器（只在 audioQueue 上调用）
    private func removeAudioOnQueue() {
        audioRequesting = false
        audioRenderer?.stopRequestingMediaData()
        audioSynchronizer?.setRate(0, time: .zero)
        audioRenderer?.flush()
        audioPackets.removeAll(keepingCapacity: true)
        audioRenderer = nil
        audioSynchronizer = nil
        audioFormat = nil
        audioPtsUs = 0
        audioStatAt = 0
        statAudioConfigs = 0
        statAudioFrames = 0
        statAudioEnqueued = 0
        statAudioDropped = 0
        statAudioMaxPending = 0
        statAudioCatchups = 0
        audioClockAnchored = false
        lastAudioRebuildAt = 0
    }

    private func teardownAudio() {
        audioQueue.async { [weak self] in
            self?.removeAudioOnQueue()
            // 会话结束再让出音频会话，避免投屏期间来回激活/停用造成断续
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                LLog.error("投屏音频会话停用失败：\(error.localizedDescription)")
            }
        }
    }

    /// 音频就绪时由渲染器回调驱动：一次把能收的帧喂完，喂不动就等下次回调，绝不阻塞
    private func startAudioRequestIfNeeded() {
        guard let renderer = audioRenderer, !audioRequesting else { return }
        audioRequesting = true
        renderer.requestMediaDataWhenReady(on: audioQueue) { [weak self] in
            self?.pumpAudio()
        }
    }

    private func pumpAudio() {
        guard let renderer = audioRenderer else {
            audioRequesting = false
            return
        }
        while renderer.isReadyForMoreMediaData {
            guard !audioPackets.isEmpty, let fmt = audioFormat else {
                audioRequesting = false
                renderer.stopRequestingMediaData()
                return
            }
            let aac = audioPackets.removeFirst()
            // PTS 在这一刻才分配：丢包不会在时间轴上留下空洞，且始终锚定当前播放时钟。
            guard let sample = Self.makeAudioSample(data: aac, offset: 0,
                                                    format: fmt, ptsUs: nextAudioPtsUs()) else { continue }
            renderer.enqueue(sample)
            statAudioEnqueued += 1
        }
    }

    /// 渲染器失败重建的限流时间（仅 audioQueue）
    private var lastAudioRebuildAt: TimeInterval = 0

    /// 收帧时只把裸 AAC 包排进短队列（audioQueue）。
    /// 积压时丢最旧的包追赶，对齐 Android ScreenCastReceiver 的 AUDIO_QUEUE_LIMIT：宁可声音跳一下也不能越拖越晚。
    private func enqueueAudioPacket(_ aac: Data) {
        guard let renderer = audioRenderer else { return }
        if renderer.status == .failed {
            let err = renderer.error.map { "\($0)" } ?? "nil"
            LLog.error("投屏音频渲染失败(\(err))，重建渲染器")
            // 不能像以前那样 removeAudioOnQueue() 把 audioFormat 一起清掉：
            // 安卓只在开播时发一次 audioConfig，清掉之后就再也不会有音频帧被处理，声音永久消失。
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastAudioRebuildAt >= 0.5 else { return }
            lastAudioRebuildAt = now
            audioRequesting = false
            renderer.stopRequestingMediaData()
            audioSynchronizer?.setRate(0, time: .zero)
            renderer.flush()
            audioPackets.removeAll(keepingCapacity: true)
            audioRenderer = nil
            audioSynchronizer = nil
            audioPtsUs = 0
            installAudioOnQueue()
            return
        }
        // 对齐 Android AUDIO_QUEUE_LIMIT=4（~85ms）：音频缓冲越小越不容易音画脱节
        if audioPackets.count >= 4 {
            audioPackets.removeFirst()
            statAudioDropped += 1
        }
        audioPackets.append(aac)
        statAudioMaxPending = max(statAudioMaxPending, audioPackets.count)
        startAudioRequestIfNeeded()
    }

    /// AudioSpecificConfig: objectType(5) sampleRateIndex(4) channelConfig(4)。
    /// 直接使用网络 Data 的只读指针作为 magicCookie，不再先切出一份音频 Data。
    private func setupAudioOnQueue(asc: Data, offset: Int) {
        guard offset >= 0, offset + 2 <= asc.count else { return }
        let byte0 = asc[offset]
        let byte1 = asc[offset + 1]
        let srIndex = Int((byte0 & 0x07) << 1 | (byte1 >> 7))
        let channels = Int((byte1 >> 3) & 0x0F)
        let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                           16000, 12000, 11025, 8000, 7350]
        guard srIndex < sampleRates.count else { return }
        let sampleRate = sampleRates[srIndex]
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(max(1, channels)),
            mBitsPerChannel: 0,
            mReserved: 0)
        var fmt: CMAudioFormatDescription?
        let cookieSize = asc.count - offset
        let status = asc.withUnsafeBytes { raw -> OSStatus in
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd,
                    layoutSize: 0, layout: nil, magicCookieSize: cookieSize,
                    magicCookie: raw.baseAddress!.advanced(by: offset), extensions: nil,
                    formatDescriptionOut: &fmt)
        }
        guard status == noErr, let fmt else { return }
        removeAudioOnQueue()
        audioFormat = fmt
        audioPtsUs = 0
        installAudioOnQueue()
    }

    /// 从任意只读缓冲构造 CMBlockBuffer；网络 Data 只在收包时持有一次，这里直接复制进解码缓冲。
    private static func makeBlockBuffer(_ bytes: UnsafeRawPointer, count: Int) -> CMBlockBuffer? {
        guard count > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
                blockLength: count, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: count,
                flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block,
                                                   offsetIntoDestination: 0, dataLength: count)
        return copied == noErr ? block : nil
    }

    /// Annex-B 直接从网络载荷转成 AVCC CMBlockBuffer。
    /// 旧路径：Data 切片复制 → 每个 NAL 再切片复制 → 拼接 Data → 整块复制进 CMBlockBuffer。
    /// 新路径只预扫描一次计算精确大小，再把每个 NAL 直接写进最终解码缓冲。
    private static func makeAnnexBBlockBuffer(_ bytes: UnsafePointer<UInt8>, count: Int)
        -> (block: CMBlockBuffer, size: Int)? {
        var outputSize = 0
        var cursor = 0
        while cursor < count {
            guard let start = findStartCode(bytes, count: count, from: cursor) else { break }
            let nalStart = start.offset + start.length
            let next = findStartCode(bytes, count: count, from: nalStart)
            let nalEnd = next?.offset ?? count
            let length = nalEnd - nalStart
            if length > 0, bytes[nalStart] & 0x1F != 7, bytes[nalStart] & 0x1F != 8 {
                outputSize += 4 + length
            }
            guard let next else { break }
            cursor = next.offset
        }
        guard outputSize > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
                blockLength: outputSize, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: outputSize,
                flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }

        cursor = 0
        var destination = 0
        while cursor < count {
            guard let start = findStartCode(bytes, count: count, from: cursor) else { break }
            let nalStart = start.offset + start.length
            let next = findStartCode(bytes, count: count, from: nalStart)
            let nalEnd = next?.offset ?? count
            let length = nalEnd - nalStart
            if length > 0, bytes[nalStart] & 0x1F != 7, bytes[nalStart] & 0x1F != 8 {
                var bigEndianLength = UInt32(length).bigEndian
                let prefixStatus = withUnsafeBytes(of: &bigEndianLength) { raw in
                    CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                                  offsetIntoDestination: destination, dataLength: 4)
                }
                let dataStatus = CMBlockBufferReplaceDataBytes(with: bytes + nalStart, blockBuffer: block,
                                                                offsetIntoDestination: destination + 4,
                                                                dataLength: length)
                guard prefixStatus == noErr, dataStatus == noErr else { return nil }
                destination += 4 + length
            }
            guard let next else { break }
            cursor = next.offset
        }
        return destination == outputSize ? (block, outputSize) : nil
    }

    private static func makeSampleBuffer(data: Data, offset: Int, format: CMVideoFormatDescription,
                                         ptsUs: Int64, isKeyFrame: Bool) -> CMSampleBuffer? {
        guard offset >= 0, offset < data.count else { return nil }
        return data.withUnsafeBytes { raw -> CMSampleBuffer? in
            let bytes = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            guard let converted = makeAnnexBBlockBuffer(bytes + offset, count: data.count - offset) else { return nil }
            var timing = CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
                decodeTimeStamp: .invalid)
            var size = converted.size
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreate(allocator: nil, dataBuffer: converted.block, dataReady: true,
                    makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                    sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
                  let sample else { return nil }
            setAttachments(sample, isKeyFrame: isKeyFrame)
            return sample
        }
    }

    private static func makeAudioSample(data: Data, offset: Int, format: CMAudioFormatDescription,
                                        ptsUs: Int64) -> CMSampleBuffer? {
        guard offset >= 0, offset < data.count else { return nil }
        let size = data.count - offset
        return data.withUnsafeBytes { raw -> CMSampleBuffer? in
            guard let block = makeBlockBuffer(raw.baseAddress!.advanced(by: offset), count: size) else { return nil }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: Self.audioFrameUs, timescale: 1_000_000),
                presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
                decodeTimeStamp: .invalid)
            var sampleSize = size
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true,
                    makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                    sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                    sampleBufferOut: &sample) == noErr else { return nil }
            return sample
        }
    }

    // MARK: - Annex-B / AVCC 转换

    /// 从 Annex-B 中拆出 SPS/PPS 裸 NAL（不含起始码）；配置帧很小，这里保留 Data 形式。
    private static func annexBParameterSets(_ data: Data, offset: Int) -> [Data] {
        var result: [Data] = []
        var i = max(0, offset)
        while i < data.count {
            guard let start = findStartCode(data, from: i) else { break }
            let nalStart = start.offset + start.length
            let next = findStartCode(data, from: nalStart)
            let nalEnd = next.map { $0.offset } ?? data.count
            let nal = Data(data[nalStart..<nalEnd])
            if !nal.isEmpty { result.append(nal) }
            if let next { i = next.offset } else { break }
        }
        return result
    }

    /// 按 NAL 类型挑出参数集：第一份 SPS + 第一份 PPS（顺序固定）。
    /// 安卓编码器会输出 SPS,SPS,PPS,PPS；原样传给 VideoToolbox 会创建格式描述失败。
    private static func pickParameterSets(_ nals: [Data]) -> [Data] {
        var sps: Data?
        var pps: Data?
        for nal in nals {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7: if sps == nil { sps = nal }
            case 8: if pps == nil { pps = nal }
            default: break
            }
        }
        if let sps, let pps { return [sps, pps] }
        if let sps { return [sps] }
        if let pps { return [pps] }
        return []
    }

    private static func findStartCode(_ data: Data, from index: Int) -> (offset: Int, length: Int)? {
        var i = index
        while i + 2 < data.count {
            if data[i] == 0 && data[i + 1] == 0 {
                if data[i + 2] == 1 { return (i, 3) }
                if i + 3 < data.count && data[i + 3] == 1 { return (i, 4) }
            }
            i += 1
        }
        return nil
    }

    /// 指针版用于大视频帧，避免 Data 下标和切片带来的额外开销。
    private static func findStartCode(_ bytes: UnsafePointer<UInt8>, count: Int, from index: Int)
        -> (offset: Int, length: Int)? {
        var i = max(0, index)
        while i + 2 < count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 { return (i, 3) }
                if i + 3 < count && bytes[i + 3] == 1 { return (i, 4) }
            }
            i += 1
        }
        return nil
    }

    /// 样本附件：关键帧与 P 帧都要求立刻显示（实时投屏不按时钟排期，避免 PTS 与图层时钟对不上时一直不出画），
    /// 非关键帧额外标记 NotSync，避免显示层把它当 IDR 解。
    private static func setAttachments(_ sample: CMSampleBuffer, isKeyFrame: Bool) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        if !isKeyFrame {
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync as CFString).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately as CFString).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }

    private static func readBE32(_ data: Data, _ offset: Int) -> Int32 {
        guard offset + 4 <= data.count else { return 0 }
        return Int32(bitPattern: (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3]))
    }

    private static func readBE64(_ data: Data, _ offset: Int) -> Int64 {
        var value: UInt64 = 0
        for i in 0..<8 where offset + i < data.count {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return Int64(bitPattern: value)
    }
}

private extension Array where Element == Data {
    func toUnsafePointers() -> [UnsafeMutablePointer<UInt8>] {
        map { data in
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
            data.withUnsafeBytes { raw in
                ptr.update(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: data.count)
            }
            return ptr
        }
    }
}
