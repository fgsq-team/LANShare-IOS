import SwiftUI
import AVFoundation
import UIKit

/// AVSampleBufferDisplayLayer 容器 (Android: widget/JpegStreamView.java 对应的原生解码显示)
struct LVideoDisplayView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> LVideoLayerHostView {
        LVideoLayerHostView(videoLayer: layer)
    }

    func updateUIView(_ uiView: LVideoLayerHostView, context: Context) {
        // 尺寸在 layoutSubviews 里跟随 bounds 更新；这里只兜底防止图层被重新挂载后尺寸丢失
        if uiView.videoLayer !== layer {
            uiView.attach(layer)
        }
        uiView.setNeedsLayout()
    }
}

/// 用 layoutSubviews 同步子图层尺寸：SwiftUI 的 makeUIView/updateUIView 往往发生在布局之前，
/// 那时 bounds 还是 .zero，若只在 updateUIView 里赋值，图层可能一直是 0 尺寸 → 只听到声音看不到画面（黑屏）
final class LVideoLayerHostView: UIView {
    private(set) var videoLayer: AVSampleBufferDisplayLayer

    init(videoLayer: AVSampleBufferDisplayLayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        backgroundColor = .black
        isOpaque = true
        attach(videoLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(_ layer: AVSampleBufferDisplayLayer) {
        if videoLayer !== layer {
            videoLayer.removeFromSuperlayer()
            videoLayer = layer
        }
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.contentsScale = UIScreen.main.scale
        if layer.superlayer !== self.layer {
            self.layer.addSublayer(layer)
        }
        layer.frame = bounds
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }
}

/// 投屏交互层：把 UIKit 触摸/多指手势转成 ScreenCastProtocol 反向控制帧。
/// 对齐 Android ScreenCastViewerActivity 的三套输入：
/// - 安卓等触摸端：逐指 begin/move/end 归一化坐标
/// - 电脑触摸模式：同样的触摸帧，额外带 via:"touch" 走原生触摸注入
/// - 电脑鼠标指针模式：整块画面当触摸板，单指相对移动光标、单击左键、双击右键、双指滚动
final class LStreamTouchUIView: UIView {
    /// phase, pointerId, x(0~1), y(0~1), dt(ms), 历史点 [[x,y,dt]], via, btn(0 左/2 右)
    var onTouch: ((String, Int, Double, Double, Int64, [[Double]]?, String?, Int) -> Void)?
    var onScroll: ((Double, Double, Double, Double) -> Void)?

    /// 视频宽高比（宽/高），用于计算 aspect-fit 后的有效内容区
    var videoAspect: CGFloat = 0 { didSet { if videoAspect != oldValue { setNeedsLayout() } } }
    /// 对面是电脑且用户选择了鼠标指针模式
    var cursorMode: Bool = false {
        didSet { if cursorMode != oldValue { resetPad() } }
    }
    /// 对面是否为桌面设备（决定触摸模式是否带 via:"touch"）
    var targetIsDesktop: Bool = false

    private var contentRect: CGRect = .zero
    private var downTimeByTouch: [ObjectIdentifier: TimeInterval] = [:]
    private var idByTouch: [ObjectIdentifier: Int] = [:]
    private var nextTouchId = 1

    // 触摸板 / 滚动状态
    private var activeTouchKeys = Set<ObjectIdentifier>()
    private var padX = 0.5
    private var padY = 0.5
    private var padDownPoint = CGPoint.zero
    private var padLastPoint = CGPoint.zero
    private var padDownTime: TimeInterval = 0
    private var padDragged = false
    private var padSingleKey: ObjectIdentifier?
    private var scrollMode = false
    private var scrollLastMid = CGPoint.zero
    private var scrollDx = 0.0
    private var scrollDy = 0.0
    private var lastScrollSent: TimeInterval = 0
    private var pendingClick: DispatchWorkItem?
    private var lastClickUp = CGPoint.zero

    private let padGain: CGFloat = 1.8
    private let doubleTapWindow: TimeInterval = 0.28
    private let scrollInterval: TimeInterval = 0.06
    private let scrollMax = 0.5
    private let touchSlop: CGFloat = 10

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        contentRect = computeContentRect()
    }

    /// 与 AVSampleBufferDisplayLayer.resizeAspect 一致的居中内容区
    private func computeContentRect() -> CGRect {
        let b = bounds
        guard videoAspect > 0, b.width > 0, b.height > 0 else { return b }
        let viewAspect = b.width / b.height
        if videoAspect > viewAspect {
            let h = b.width / videoAspect
            return CGRect(x: 0, y: (b.height - h) / 2, width: b.width, height: h)
        }
        let w = b.height * videoAspect
        return CGRect(x: (b.width - w) / 2, y: 0, width: w, height: b.height)
    }

    private var activeRect: CGRect {
        contentRect.width > 0 && contentRect.height > 0 ? contentRect : bounds
    }

    private func normalize(_ point: CGPoint) -> (Double, Double) {
        let rect = activeRect
        guard rect.width > 0, rect.height > 0 else { return (0, 0) }
        let x = Double((point.x - rect.minX) / rect.width)
        let y = Double((point.y - rect.minY) / rect.height)
        return (min(max(x, 0), 1), min(max(y, 0), 1))
    }

    // MARK: - 触摸事件入口

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if cursorMode {
            for t in touches { activeTouchKeys.insert(ObjectIdentifier(t)) }
            if activeTouchKeys.count >= 2 {
                beginScroll(event: event)
            } else if let t = touches.first {
                beginPadDrag(t)
            }
        } else {
            for t in touches { emitTouch("begin", t) }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if cursorMode {
            if activeTouchKeys.count >= 2 || scrollMode {
                if let mid = twoFingerMid(event: event) { moveScroll(mid: mid) }
            } else if let t = touches.first {
                movePadDrag(t)
            }
        } else {
            for t in touches { emitMove(t, event: event) }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if cursorMode {
            endCursorTouches(touches, event: event, cancelled: false)
        } else {
            for t in touches { emitTouch("end", t) }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if cursorMode {
            endCursorTouches(touches, event: event, cancelled: true)
        } else {
            for t in touches { emitTouch("end", t) }
        }
    }

    // MARK: - 直接触摸模式

    private func touchId(_ t: UITouch) -> Int {
        let key = ObjectIdentifier(t)
        if let id = idByTouch[key] { return id }
        let id = nextTouchId
        nextTouchId += 1
        idByTouch[key] = id
        return id
    }

    private func emitTouch(_ phase: String, _ t: UITouch, pts: [[Double]]? = nil) {
        let key = ObjectIdentifier(t)
        if phase == "begin" {
            downTimeByTouch[key] = t.timestamp
        }
        let down = downTimeByTouch[key] ?? t.timestamp
        let dt = Int64(max(0, (t.timestamp - down) * 1000))
        let (x, y) = normalize(t.location(in: self))
        let via: String? = (targetIsDesktop && !cursorMode) ? "touch" : nil
        onTouch?(phase, touchId(t), x, y, dt, pts, via, 0)
        if phase == "end" {
            downTimeByTouch[key] = nil
            idByTouch[key] = nil
        }
    }

    private func emitMove(_ t: UITouch, event: UIEvent?) {
        var history = [[Double]]()
        if let coalesced = event?.coalescedTouches(for: t), coalesced.count > 1 {
            let down = downTimeByTouch[ObjectIdentifier(t)] ?? t.timestamp
            for c in coalesced.dropLast() {
                let (x, y) = normalize(c.location(in: self))
                history.append([x, y, Double(max(0, (c.timestamp - down) * 1000))])
            }
        }
        emitTouch("move", t, pts: history.isEmpty ? nil : history)
    }

    // MARK: - 触摸板（鼠标指针）模式

    private func resetPad() {
        pendingClick?.cancel()
        pendingClick = nil
        activeTouchKeys.removeAll()
        padDragged = false
        padSingleKey = nil
        scrollMode = false
        scrollDx = 0
        scrollDy = 0
        padX = 0.5
        padY = 0.5
    }

    private func beginPadDrag(_ t: UITouch) {
        padSingleKey = ObjectIdentifier(t)
        padDownPoint = t.location(in: self)
        padLastPoint = padDownPoint
        padDownTime = t.timestamp
        padDragged = false
        scrollMode = false
    }

    private func movePadDrag(_ t: UITouch) {
        let p = t.location(in: self)
        let rect = activeRect
        guard rect.width > 0, rect.height > 0 else { return }
        let dx = Double((p.x - padLastPoint.x) * padGain / rect.width)
        let dy = Double((p.y - padLastPoint.y) * padGain / rect.height)
        padLastPoint = p
        if hypot(p.x - padDownPoint.x, p.y - padDownPoint.y) > touchSlop {
            padDragged = true
        }
        guard dx != 0 || dy != 0 else { return }
        padX = min(max(padX + dx, 0), 1)
        padY = min(max(padY + dy, 0), 1)
        let dt = Int64(max(0, (t.timestamp - padDownTime) * 1000))
        onTouch?("move", 0, padX, padY, dt, nil, nil, 0)
    }

    private func endCursorTouches(_ touches: Set<UITouch>, event: UIEvent?, cancelled: Bool) {
        let wasScrolling = scrollMode || activeTouchKeys.count >= 2
        for t in touches { activeTouchKeys.remove(ObjectIdentifier(t)) }
        if wasScrolling {
            // 双指里抬起一根或全部抬起：结算这一段滚动，剩余手指继续移动光标、不当点击
            flushScroll()
            scrollMode = false
            if activeTouchKeys.isEmpty {
                padSingleKey = nil
                padDragged = false
            } else if let rest = activeTouch(in: event) {
                padSingleKey = ObjectIdentifier(rest)
                padLastPoint = rest.location(in: self)
                padDownPoint = padLastPoint
                padDownTime = rest.timestamp
                padDragged = true
            }
            return
        }
        if cancelled {
            pendingClick?.cancel()
            pendingClick = nil
            padSingleKey = nil
            padDragged = false
            return
        }
        guard let t = touches.first else { return }
        let up = t.location(in: self)
        let key = ObjectIdentifier(t)
        if padSingleKey == key, !padDragged {
            scheduleClick(up: up)
        }
        if activeTouchKeys.isEmpty {
            padSingleKey = nil
            padDragged = false
        }
    }

    private func activeTouch(in event: UIEvent?) -> UITouch? {
        (event?.allTouches ?? []).first {
            activeTouchKeys.contains(ObjectIdentifier($0)) &&
            ($0.phase == .began || $0.phase == .moved || $0.phase == .stationary)
        }
    }

    /// 单击延迟 280ms 发出；窗口内同位置第二笔抬指则改为右键（对齐 Android scheduleClick）
    private func scheduleClick(up: CGPoint) {
        let near = abs(up.x - lastClickUp.x) < 36 && abs(up.y - lastClickUp.y) < 36
        if let pending = pendingClick, near {
            pending.cancel()
            pendingClick = nil
            sendPadClick(button: 2)
            lastClickUp = up
            return
        }
        pendingClick?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingClick = nil
            self.sendPadClick(button: 0)
        }
        pendingClick = work
        lastClickUp = up
        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
    }

    private func sendPadClick(button: Int) {
        onTouch?("begin", 0, padX, padY, 0, nil, nil, button)
        onTouch?("end", 0, padX, padY, 0, nil, nil, button)
    }

    private func beginScroll(event: UIEvent?) {
        pendingClick?.cancel()
        pendingClick = nil
        padSingleKey = nil
        padDragged = true
        scrollMode = true
        scrollDx = 0
        scrollDy = 0
        if let mid = twoFingerMid(event: event) { scrollLastMid = mid }
    }

    private func twoFingerMid(event: UIEvent?) -> CGPoint? {
        // 从当前活跃触摸里取前两指的中点；touches 集合本身不保证稳定，用 allTouches
        let all = (event?.allTouches ?? []).filter {
            activeTouchKeys.contains(ObjectIdentifier($0)) &&
            ($0.phase == .began || $0.phase == .moved || $0.phase == .stationary)
        }
        let list = Array(all)
        guard list.count >= 2 else { return nil }
        let a = list[0].location(in: self)
        let b = list[1].location(in: self)
        return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    private func moveScroll(mid: CGPoint) {
        let rect = activeRect
        guard rect.width > 0, rect.height > 0 else { return }
        scrollDx += Double((mid.x - scrollLastMid.x) / rect.width)
        scrollDy += Double((mid.y - scrollLastMid.y) / rect.height)
        scrollLastMid = mid
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastScrollSent >= scrollInterval {
            flushScroll()
        }
    }

    private func flushScroll() {
        guard scrollDx != 0 || scrollDy != 0 else { return }
        let dx = min(max(scrollDx, -scrollMax), scrollMax)
        let dy = min(max(scrollDy, -scrollMax), scrollMax)
        scrollDx = 0
        scrollDy = 0
        lastScrollSent = ProcessInfo.processInfo.systemUptime
        onScroll?(padX, padY, dx, dy)
    }
}

struct LStreamTouchOverlay: UIViewRepresentable {
    let videoAspect: CGFloat
    let cursorMode: Bool
    let targetIsDesktop: Bool
    let onTouch: (String, Int, Double, Double, Int64, [[Double]]?, String?, Int) -> Void
    let onScroll: (Double, Double, Double, Double) -> Void

    func makeUIView(context: Context) -> LStreamTouchUIView {
        let view = LStreamTouchUIView()
        view.onTouch = onTouch
        view.onScroll = onScroll
        view.videoAspect = videoAspect
        view.cursorMode = cursorMode
        view.targetIsDesktop = targetIsDesktop
        return view
    }

    func updateUIView(_ view: LStreamTouchUIView, context: Context) {
        view.onTouch = onTouch
        view.onScroll = onScroll
        view.targetIsDesktop = targetIsDesktop
        view.cursorMode = cursorMode
        if view.videoAspect != videoAspect {
            view.videoAspect = videoAspect
            view.setNeedsLayout()
        }
    }
}

/// 软件内投屏观看端 (Android: activity/ScreenCastViewerActivity.java)
struct ScreenCastView: View {
    @StateObject private var receiver = LStreamReceiver.shared
    @StateObject private var service = LANService.shared
    let device: Device
    @Environment(\.dismiss) private var dismiss
    @State private var displayLayer = AVSampleBufferDisplayLayer()
    @State private var localText = ""
    @State private var cursorMode = false
    /// 悬浮菜单（顶部状态栏 / 控制面板 / 底部退出栏 / 导航栏）是否显示，可隐藏为沉浸模式
    @State private var hudVisible = true
    @FocusState private var textFocused: Bool

    private var targetIsDesktop: Bool {
        device.devMode == DevMode.windows.rawValue
            || device.devMode == DevMode.linux.rawValue
            || device.devMode == DevMode.macOs.rawValue
    }

    private var effectiveCursorMode: Bool {
        // 对面以状态帧上报的输入模型为准，未上报时按设备类型判断（对齐 Android desktopTarget）
        let desktop = receiver.isConnected ? receiver.inputModel == "cursor" : targetIsDesktop
        return desktop && cursorMode
    }

    private var videoAspect: CGFloat {
        guard receiver.videoWidth > 0, receiver.videoHeight > 0 else { return 0 }
        return CGFloat(receiver.videoWidth) / CGFloat(receiver.videoHeight)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            LVideoDisplayView(layer: displayLayer)
                .ignoresSafeArea()

            LStreamTouchOverlay(
                videoAspect: videoAspect,
                cursorMode: effectiveCursorMode,
                targetIsDesktop: targetIsDesktop,
                onTouch: { phase, id, x, y, dt, pts, via, btn in
                    receiver.sendTouch(phase: phase, id: id, x: x, y: y, dt: dt,
                                       pts: pts, via: via, btn: btn)
                },
                onScroll: { x, y, dx, dy in
                    receiver.sendScroll(x: x, y: y, dx: dx, dy: dy)
                }
            )
            .ignoresSafeArea()

            if hudVisible {
                VStack(spacing: 10) {
                    topBar
                    Spacer()
                    if receiver.isConnected && receiver.controlEnabled {
                        controlPanel
                    }
                    bottomBar
                }
                .transition(.opacity)
            }

            // 悬浮显隐按钮：贴在右侧边缘中段，体积小且半透明，不遮挡画面主体与触摸操作
            HStack {
                Spacer()
                Button {
                    toggleHud()
                } label: {
                    Image(systemName: hudVisible ? "chevron.right.circle.fill" : "chevron.left.circle.fill")
                        .font(.system(size: 26))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.white.opacity(hudVisible ? 0.75 : 0.55))
                        .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                        .frame(width: 44, height: 64)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hudVisible ? "隐藏悬浮菜单" : "显示悬浮菜单")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.trailing, 2)
        }
        .animation(.easeInOut(duration: 0.2), value: hudVisible)
        .navigationTitle("控制 · \(device.devName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(hudVisible ? .visible : .hidden, for: .navigationBar)
        .statusBarHidden(!hudVisible)
        .onAppear {
            receiver.videoLayer = displayLayer
            receiver.startViewer(device: device, service: service)
        }
        .onDisappear {
            receiver.stop()
            receiver.videoLayer = nil
        }
        .onChange(of: receiver.inputModel) { _, model in
            if model != "cursor" { cursorMode = false }
        }
    }

    private func toggleHud() {
        if hudVisible {
            // 隐藏前先收起键盘，避免输入框焦点残留
            textFocused = false
        }
        hudVisible.toggle()
    }

    // MARK: - 顶部状态

    private var topBar: some View {
        HStack(spacing: 8) {
            Label(statusLine, systemImage: receiver.isConnected ? "rectangle.on.tv.angled" : "wifi.exclamationmark")
                .font(.footnote)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            Spacer()
            if receiver.isConnected {
                Button {
                    receiver.requestKeyFrame()
                    service.showToast("已请求关键帧")
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
                Button {
                    receiver.setAudioMuted(!receiver.audioMuted)
                } label: {
                    Image(systemName: receiver.audioMuted ? "speaker.slash" : "speaker.wave.2")
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
                Button {
                    toggleHud()
                } label: {
                    Image(systemName: "eye.slash")
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("隐藏悬浮菜单")
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
    }

    private var statusLine: String {
        if !receiver.isConnected { return receiver.statusText }
        if receiver.controlEnabled {
            let input = receiver.inputModel == "cursor" ? "鼠标指针" : "触摸"
            return "\(receiver.statusText) · 可控(\(input))"
        }
        return "\(receiver.statusText) · 对方未开启控制"
    }

    // MARK: - 控制面板

    private var controlPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                keyButton("返回") { receiver.sendKey("back") }
                keyButton("主页") { receiver.sendKey("home") }
                keyButton("多任务") { receiver.sendKey("recents") }
                Spacer()
                if receiver.inputModel == "cursor" || targetIsDesktop {
                    Button {
                        cursorMode.toggle()
                    } label: {
                        Label(cursorMode ? "鼠标指针" : "触摸", systemImage: cursorMode ? "cursorarrow" : "hand.point.up.left")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack(spacing: 8) {
                TextField(cursorMode ? "输入文本并发送到对端输入框" : "发送文本到对端输入框", text: $localText)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .focused($textFocused)
                Button("回车") { receiver.sendKeyEvent(["type": "down", "code": "Enter", "key": "", "mods": 0]) }
                    .buttonStyle(.bordered)
                Button("退格") { receiver.sendKeyEvent(["type": "down", "code": "Backspace", "key": "", "mods": 0]) }
                    .buttonStyle(.bordered)
                Button("发送") {
                    guard !localText.isEmpty else { return }
                    receiver.sendText(localText)
                    localText = ""
                }
                .buttonStyle(.borderedProminent)
            }
            if receiver.keyboardMode == "node" || receiver.keyboardMode == "none" {
                Text(receiver.keyboardMode == "node"
                     ? "对端未启用 LANShare 输入法：按键不可用，文本仍会送入焦点输入框"
                     : "对端输入通道不可用，可能无法收到文字输入")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
    }

    private func keyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        HStack {
            if receiver.isConnected && !receiver.controlEnabled {
                Text("对端未开启无障碍/控制权限，触摸无响应属正常")
                    .font(.caption2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            Spacer()
            Button("退出控制", role: .destructive) {
                receiver.stop()
                dismiss()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal)
        .padding(.bottom, 12)
    }
}

/// 远程相机采集开关 (Android: activity/CameraCaptureActivity.java + CameraCaptureService.java)
/// 打开后网页端访问 `/camera` 即可观看并切换前后摄像头。
struct CameraCastView: View {
    @State private var casting = false
    @State private var front = false
    @State private var status = LStreamManager.camera.status
    @StateObject private var service = LANService.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "camera.fill")
                .font(.system(size: 56))
                .foregroundStyle(LColor.accent)
            Text(casting ? "相机正在推流" : "相机未开启")
                .font(.title3.weight(.semibold))
            Text("开启后，局域网内通过网页客户端的「远程相机」即可查看画面并切换前后摄像头。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            LabeledContent("状态", value: status)
                .padding(.horizontal, 24)
            HStack(spacing: 14) {
                Button(casting ? "停止推流" : "开启远程相机") {
                    if casting {
                        LStreamEncoder.camera.stop()
                        LStreamManager.camera.update(status: LStreamManager.statusStopped)
                        casting = false
                    } else {
                        casting = true
                        LStreamManager.camera.update(status: LStreamManager.statusStarting)
                        LStreamEncoder.camera.startCamera(front: front)
                    }
                }
                .buttonStyle(.borderedProminent)
                if casting {
                    Button("切换摄像头") {
                        front.toggle()
                        LStreamEncoder.camera.switchCamera()
                    }
                    .buttonStyle(.bordered)
                }
            }
            if let url = service.deviceManager.selfDevices.first {
                Text("网页地址：http://\(url.devIP):\(LSettings.shared.tcpPort)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .navigationTitle("远程相机")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            status = LStreamManager.camera.status
        }
        .onDisappear {
            LStreamEncoder.camera.stop()
            LStreamManager.camera.update(status: LStreamManager.statusStopped)
        }
    }
}
