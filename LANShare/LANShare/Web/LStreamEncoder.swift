import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox

/// 实时 H.264 编码器：AVFoundation 采集 + VideoToolbox 硬编码 + fMP4 分片推网页
/// (Android: CameraCaptureService.java + H264Encoder.java + ScreenCaptureService.java)
final class LStreamEncoder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let camera = LStreamEncoder(manager: .camera)
    static let screen = LStreamEncoder(manager: .screen)

    private let manager: LStreamManager
    private let muxer = LFmp4Muxer()
    private let captureSession = AVCaptureSession()
    private var videoInput: AVCaptureDeviceInput?
    private var compressionSession: VTCompressionSession?
    private let encodeQueue = DispatchQueue(label: "fgsqw.lanshare.stream.encode")
    private let captureQueue = DispatchQueue(label: "fgsqw.lanshare.stream.capture")
    private let gate = NSLock()
    private var running = false
    private var front = false
    private var muxerConfigured = false
    private var lastPtsUs: Int64 = 0

    init(manager: LStreamManager) {
        self.manager = manager
        super.init()
    }

    var isRunning: Bool {
        gate.lock()
        defer { gate.unlock() }
        return running
    }

    // MARK: - 远程相机

    func startCamera(front: Bool) {
        stop()
        gate.lock()
        running = true
        self.front = front
        gate.unlock()

        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.manager.update(status: LStreamManager.statusError, message: "没有相机权限")
                return
            }
            self.captureQueue.async { self.setupCameraCapture(front: front) }
        }
    }

    func switchCamera() {
        gate.lock()
        let next = !front
        gate.unlock()
        if isRunning { startCamera(front: next) }
    }

    private func setupCameraCapture(front: Bool) {
        captureSession.beginConfiguration()
        captureSession.sessionPreset = .medium
        for input in captureSession.inputs { captureSession.removeInput(input) }
        for output in captureSession.outputs { captureSession.removeOutput(output) }

        let position: AVCaptureDevice.Position = front ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            manager.update(status: LStreamManager.statusError, message: "无法打开摄像头")
            return
        }
        captureSession.addInput(input)
        videoInput = input

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: captureQueue)
        guard captureSession.canAddOutput(output) else {
            manager.update(status: LStreamManager.statusError, message: "无法初始化相机输出")
            return
        }
        captureSession.addOutput(output)
        if let connection = output.connection(with: .video) {
            connection.videoOrientation = .portrait
        }
        captureSession.commitConfiguration()
        captureSession.startRunning()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard isRunning, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        encode(pixelBuffer: image, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    // MARK: - 软件内投屏像素输入（可由 ReplayKit / 应用内画面驱动）

    func pushScreenFrame(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard isRunning else { return }
        encode(pixelBuffer: pixelBuffer, pts: pts)
    }

    // MARK: - 编码

    func startEncoder(width: Int, height: Int) {
        guard compressionSession == nil else { return }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { refCon, _, status, _, sampleBuffer in
                guard let refCon else { return }
                let encoder = Unmanaged<LStreamEncoder>.fromOpaque(refCon).takeUnretainedValue()
                encoder.onEncoded(status: status, sampleBuffer: sampleBuffer)
            },
            refcon: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            manager.update(status: LStreamManager.statusError, message: "H.264 编码器初始化失败")
            return
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: 20))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: 1_500_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: 60))
        VTCompressionSessionPrepareToEncodeFrames(session)
        compressionSession = session
        gate.lock()
        muxerConfigured = false
        gate.unlock()
    }

    private func encode(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if compressionSession == nil {
            encodeQueue.async { [weak self] in
                guard let self else { return }
                self.startEncoder(width: width, height: height)
                self.encodeFrame(pixelBuffer: pixelBuffer, pts: pts)
            }
        } else {
            encodeFrame(pixelBuffer: pixelBuffer, pts: pts)
        }
    }

    private func encodeFrame(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let session = compressionSession else { return }
        let ptsUs = Int64(pts.seconds * 1_000_000)
        var flags: VTEncodeInfoFlags = []
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: CMTime(value: 50_000, timescale: 1_000_000),
            frameProperties: nil, infoFlagsOut: &flags
        ) { [weak self] status, _, sampleBuffer in
            self?.onEncoded(status: status, sampleBuffer: sampleBuffer)
        }
        if status != noErr { LLog.error("VTCompressionSessionEncodeFrame failed: \(status)") }
        _ = ptsUs
    }

    private func onEncoded(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr, let sampleBuffer,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer, length > 0 else { return }
        let avcc = Data(bytes: pointer, count: length)

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs = Int64(pts.seconds * 1_000_000)
        let durationUs = Int32(CMSampleBufferGetDuration(sampleBuffer).seconds * 1_000_000)
        let keyFrame = Self.isKeyFrame(sampleBuffer)

        gate.lock()
        let needInit = !muxerConfigured
        var initData: Data?
        if needInit {
            initData = muxer.configure(formatDescription: format)
            muxerConfigured = initData != nil
        }
        let fragment = muxer.fragment(sampleData: avcc, ptsUs: ptsUs,
                                      durationUs: durationUs > 0 ? durationUs : 50_000,
                                      isKeyFrame: keyFrame)
        let mime = muxer.mimeType
        let w = Int(muxer.width)
        let h = Int(muxer.height)
        gate.unlock()

        if needInit, let initData {
            manager.update(status: LStreamManager.statusStreaming,
                           mime: mime, width: w, height: h, rotate: 90,
                           front: manager.camera)
            manager.broadcast(type: LStreamFrameType.videoInit, payload: initData)
        }
        guard let fragment else { return }
        manager.broadcast(type: LStreamFrameType.videoFragment, payload: fragment)
    }

    private static func isKeyFrame(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]], let first = attachments.first else { return true }
        return first[kCMSampleAttachmentKey_NotSync as CFString] as? Bool != true
    }

    // MARK: - 停止

    func stop() {
        gate.lock()
        let wasRunning = running
        running = false
        muxerConfigured = false
        gate.unlock()
        guard wasRunning else { return }
        captureSession.stopRunning()
        for input in captureSession.inputs { captureSession.removeInput(input) }
        videoInput = nil
        encodeQueue.async { [weak self] in
            guard let self else { return }
            if let session = self.compressionSession {
                VTCompressionSessionInvalidate(session)
                self.compressionSession = nil
            }
        }
    }
}
