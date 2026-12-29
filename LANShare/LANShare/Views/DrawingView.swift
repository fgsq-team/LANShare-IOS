import SwiftUI
import Combine
import UIKit

/// 远程绘图 (Android: DrawingActivity + widget/DrawingView.java)
/// 协议与安卓 / 网页端完全一致：坐标为 0.0~1.0 归一化值，颜色为 0xAARRGGBB，
/// 事件 JSON 带 cmd=WSCmd.DRAW_EVENT(4)、action/x/y/color/strokeWidth/from。
struct DrawingView: View {
    @StateObject private var service = LANService.shared
    @StateObject private var canvas = LDrawCanvas()
    @Environment(\.dismiss) private var dismiss

    @State private var mode: LDrawSyncManager.SyncMode = .web
    @State private var colorHex = 0xFFFF_0000
    @State private var strokeWidth: Float = 5
    @State private var connectedName = ""
    @State private var statusText = "同步到网页端"
    @State private var showDevicePicker = false
    @State private var showColorPicker = false
    @State private var pickerColor = Color.red

    private let palette: [(String, Int)] = [
        ("红色", 0xFFFF_0000), ("黑色", 0xFF00_0000), ("蓝色", 0xFF0A_84FF),
        ("绿色", 0xFF34_C759), ("黄色", 0xFFFF_CC00), ("白色", 0xFFFF_FFFF),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            canvasView
            controlPanel
        }
        .navigationTitle("远程绘图")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("退出") { leave() }
            }
        }
        .onAppear(perform: attach)
        .onDisappear {
            manager.onRemoteDraw = nil
            manager.onReceiverBound = nil
            manager.onConnected = nil
            manager.onConnectFailed = nil
            manager.onDisconnected = nil
            if mode == .device { manager.disconnect() }
        }
        .sheet(isPresented: $showDevicePicker) {
            DeviceSelectSheet(title: "选择同步设备", showAllDevices: false) { device in
                if let device { bind(device) }
            }
        }
        .sheet(isPresented: $showColorPicker) {
            colorPickerSheet
        }
    }

    private var manager: LDrawSyncManager { service.drawSyncManager }

    // MARK: - 顶部状态

    private var header: some View {
        HStack(spacing: 10) {
            Picker("", selection: $mode) {
                Text("网页同步").tag(LDrawSyncManager.SyncMode.web)
                Text("设备同步").tag(LDrawSyncManager.SyncMode.device)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)
            .onChange(of: mode) { _, value in switchMode(value) }

            if mode == .device {
                Button(connectedName.isEmpty ? "选择设备" : connectedName) { showDevicePicker = true }
                    .buttonStyle(.bordered)
            }
            Spacer()
            Text(statusText).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - 画布

    private var canvasView: some View {
        GeometryReader { geo in
            Canvas { context, size in
                for stroke in canvas.allStrokes {
                    guard stroke.points.count > 1 else { continue }
                    var path = Path()
                    path.move(to: Self.scale(stroke.points[0], size))
                    for point in stroke.points.dropFirst() {
                        path.addLine(to: Self.scale(point, size))
                    }
                    context.stroke(path, with: .color(stroke.uiColor),
                                   style: StrokeStyle(lineWidth: CGFloat(stroke.width),
                                                      lineCap: .round, lineJoin: .round))
                }
            }
            .background(Color(.systemBackground))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let nx = Float(value.location.x / max(geo.size.width, 1))
                        let ny = Float(value.location.y / max(geo.size.height, 1))
                        if !canvas.drawing {
                            canvas.begin(color: colorHex, width: strokeWidth, nx: nx, ny: ny)
                            emit(action: "start", x: nx, y: ny)
                        } else {
                            canvas.extend(nx: nx, ny: ny)
                            emit(action: "move", x: nx, y: ny)
                        }
                    }
                    .onEnded { value in
                        let nx = Float(value.location.x / max(geo.size.width, 1))
                        let ny = Float(value.location.y / max(geo.size.height, 1))
                        canvas.end(nx: nx, ny: ny)
                        emit(action: "end", x: nx, y: ny)
                    }
            )
        }
    }

    private static func scale(_ point: CGPoint, _ size: CGSize) -> CGPoint {
        CGPoint(x: point.x * size.width, y: point.y * size.height)
    }

    // MARK: - 控制面板

    private var controlPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(palette, id: \.0) { item in
                    Button {
                        colorHex = item.1
                    } label: {
                        Circle()
                            .fill(Color(uiColor: UIColor(hex: item.1)))
                            .frame(width: 24, height: 24)
                            .overlay(Circle().stroke(colorHex == item.1 ? Color.primary : Color.clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    pickerColor = Color(uiColor: UIColor(hex: colorHex))
                    showColorPicker = true
                } label: {
                    Label("自选", systemImage: "paintpalette")
                        .font(.caption)
                }
                Spacer()
                Button {
                    canvas.clear()
                    sendClear()
                } label: {
                    Label("清除画布", systemImage: "trash")
                }
            }
            HStack {
                Text("粗细")
                Slider(value: $strokeWidth, in: 1...30, step: 1)
                Text("\(Int(strokeWidth))px").font(.caption).frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text("当前画笔")
                Circle().fill(Color(uiColor: UIColor(hex: colorHex))).frame(width: CGFloat(strokeWidth), height: CGFloat(strokeWidth))
                Spacer()
                Text("对方笔迹会实时出现在画布上").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.bar)
    }

    private var colorPickerSheet: some View {
        VStack(spacing: 16) {
            Text("选择画笔颜色").font(.headline)
            ColorPicker("颜色", selection: $pickerColor, supportsOpacity: false)
                .labelsHidden()
            HStack {
                Spacer()
                Button("取消") { showColorPicker = false }
                Button("确定") {
                    colorHex = Self.argb(from: pickerColor)
                    showColorPicker = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .presentationDetents([.height(200)])
    }

    private static func argb(from color: Color) -> Int {
        let uiColor = UIColor(cgColor: color.cgColor ?? CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        uiColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (0xFF << 24) | (Int(min(max(r, 0), 1) * 255) << 16)
             | (Int(min(max(g, 0), 1) * 255) << 8) | Int(min(max(b, 0), 1) * 255)
    }

    // MARK: - 事件

    private func attach() {
        manager.onRemoteDraw = { event in
            DispatchQueue.main.async { self.canvas.apply(event: event) }
        }
        // 接收方接受同步请求后，Android 会把当前绘图页直接切到设备同步模式
        manager.onReceiverBound = { device in
            DispatchQueue.main.async {
                self.mode = .device
                self.connectedName = device.devName
                self.statusText = "已连接 \(device.devName)"
            }
        }
        manager.onConnected = { device in
            DispatchQueue.main.async {
                self.mode = .device
                self.connectedName = device.devName
                self.statusText = "已连接 \(device.devName)"
            }
        }
        manager.onConnectFailed = { _, reason in
            DispatchQueue.main.async {
                self.mode = .web
                self.connectedName = ""
                self.statusText = "连接失败：\(reason)"
            }
        }
        manager.onDisconnected = { device in
            DispatchQueue.main.async {
                self.mode = .web
                self.statusText = "\(device.devName) 已断开"
                self.connectedName = ""
            }
        }
        if let device = manager.device, manager.isConnected {
            mode = .device
            connectedName = device.devName
            statusText = "已连接 \(device.devName)"
        } else {
            statusText = service.httpServer == nil ? "网页服务未开启" : "同步到网页端"
        }
    }

    private func switchMode(_ value: LDrawSyncManager.SyncMode) {
        switch value {
        case .web:
            manager.disconnect()
            connectedName = ""
            statusText = service.httpServer == nil ? "网页服务未开启" : "同步到网页端"
        case .device:
            if let device = manager.device, manager.isConnected {
                connectedName = device.devName
                statusText = "已连接 \(device.devName)"
            } else {
                showDevicePicker = true
                statusText = "未连接"
            }
        }
    }

    private func bind(_ device: Device) {
        statusText = "正在连接 \(device.devName)…"
        manager.connect(to: device, service: service)
    }

    private func emit(action: String, x: Float, y: Float) {
        let event = LDrawEvent(action: action, x: x, y: y, color: colorHex, strokeWidth: strokeWidth)
        switch mode {
        case .device:
            manager.sendDrawEvent(json: event.jsonString)
        case .web:
            service.httpServer?.sendDrawEvent(event.jsonString)
        }
    }

    private func sendClear() {
        switch mode {
        case .device:
            manager.sendDrawEvent(json: LDrawEvent.clear.jsonString)
        case .web:
            service.httpServer?.sendClearDraw()
        }
    }

    private func leave() {
        manager.disconnect()
        dismiss()
    }
}

// MARK: - 画布数据（归一化坐标，与 Android DrawingView / 网页 Canvas 一致）

final class LDrawCanvas: ObservableObject {
    struct Stroke {
        var color: Int
        var width: Float
        /// 0.0~1.0 归一化坐标
        var points: [CGPoint]

        var uiColor: Color { Color(uiColor: UIColor(hex: color)) }
    }

    @Published private(set) var strokes: [Stroke] = []
    @Published private(set) var localCurrent: Stroke?
    @Published private(set) var remoteCurrent: Stroke?
    private(set) var drawing = false
    private var remoteDrawing = false

    var allStrokes: [Stroke] {
        strokes + [localCurrent, remoteCurrent].compactMap { $0 }
    }

    func begin(color: Int, width: Float, nx: Float, ny: Float) {
        drawing = true
        localCurrent = Stroke(color: color, width: width, points: [CGPoint(x: CGFloat(nx), y: CGFloat(ny))])
    }

    func extend(nx: Float, ny: Float) {
        guard drawing, var current = localCurrent else { return }
        current.points.append(CGPoint(x: CGFloat(nx), y: CGFloat(ny)))
        localCurrent = current
    }

    func end(nx: Float, ny: Float) {
        guard drawing else { return }
        extend(nx: nx, ny: ny)
        if let current = localCurrent { strokes.append(current) }
        localCurrent = nil
        drawing = false
    }

    func clear() {
        strokes.removeAll()
        localCurrent = nil
        remoteCurrent = nil
        drawing = false
        remoteDrawing = false
    }

    /// 应用来自网页或安卓设备的绘图事件（只本地渲染，不回播）
    func apply(event: LDrawEvent) {
        let point = CGPoint(x: CGFloat(event.x), y: CGFloat(event.y))
        let width = max(event.strokeWidth, 1)
        switch event.action {
        case "start":
            remoteDrawing = true
            remoteCurrent = Stroke(color: event.color, width: width, points: [point])
        case "move":
            guard remoteDrawing, var current = remoteCurrent else { return }
            current.color = event.color
            current.width = width
            current.points.append(point)
            remoteCurrent = current
        case "end":
            guard remoteDrawing, var current = remoteCurrent else { return }
            current.points.append(point)
            strokes.append(current)
            remoteCurrent = nil
            remoteDrawing = false
        case "clear":
            clear()
        default:
            break
        }
    }
}

extension UIColor {
    /// 0xAARRGGBB（与 Android DrawingActivity 的 color 字段一致）
    convenience init(hex: Int) {
        let a = CGFloat((hex >> 24) & 0xFF) / 255
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        self.init(red: r, green: g, blue: b, alpha: a)
    }
}
