import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import PhotosUI
import SwiftUI
import UIKit
import Vision

// 身体检测: scanning the pairing QR the band shows on its small, very bright OLED screen.
// - The back camera that focuses closest (triple / dual-wide virtual device, so iOS switches to the
//   ultra-wide "macro" lens by itself when the band is close), continuous autofocus on the centre,
//   exposure pulled down so the bright screen doesn't bloom, highest preset.
// - Two decoders on the same frames: AVCaptureMetadataOutput (.qr) and a Vision fallback that also
//   tries a contrast-boosted and an inverted copy of the centre of the frame.
// - Zoom and brightness sliders, tap to focus, decode from a photo/screenshot, manual MAC entry.

// MARK: Decoding still images

enum QRDecoder {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// Tries the image as it is, then grey + contrast, inverted, smaller and sharpened copies.
    static func decode(_ image: CGImage) -> String? {
        if let s = vision(image) { return s }
        let ci = CIImage(cgImage: image)
        for variant in variants(of: ci) {
            if let s = ciDetector(variant) { return s }
            if let cg = context.createCGImage(variant, from: variant.extent), let s = vision(cg) { return s }
        }
        return nil
    }

    static func vision(_ image: CGImage) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return request.results?.compactMap(\.payloadStringValue).first { !$0.isEmpty }
    }

    static func vision(_ buffer: CVPixelBuffer, regionOfInterest: CGRect) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        request.regionOfInterest = regionOfInterest
        try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
        return request.results?.compactMap(\.payloadStringValue).first { !$0.isEmpty }
    }

    static func ciDetector(_ image: CIImage) -> String? {
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                  options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: image) ?? []
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first { !$0.isEmpty }
    }

    static func variants(of image: CIImage) -> [CIImage] {
        let grey = CIFilter.colorControls()
        grey.inputImage = image
        grey.saturation = 0
        grey.contrast = 1.8
        grey.brightness = -0.15
        guard let contrasted = grey.outputImage else { return [] }
        var out = [contrasted]
        let invert = CIFilter.colorInvert()
        invert.inputImage = contrasted
        if let inverted = invert.outputImage { out.append(inverted) }
        let sharpen = CIFilter.sharpenLuminance()
        sharpen.inputImage = contrasted
        sharpen.sharpness = 1.2
        if let sharp = sharpen.outputImage { out.append(sharp) }
        let longest = max(image.extent.width, image.extent.height)
        if longest > 1600 {
            let scale = 1200 / longest
            out.append(contrasted.transformed(by: CGAffineTransform(scaleX: scale, y: scale)))
        }
        return out
    }
}

// MARK: Camera

final class QRCamera: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate,
                      AVCaptureVideoDataOutputSampleBufferDelegate {
    enum State { case starting, running, denied, unavailable }

    let session = AVCaptureSession()
    var onCode: ((String) -> Void)?

    @Published private(set) var state: State = .starting
    /// Zoom as the Camera app shows it: 1 = main wide camera, 0.5 = ultra-wide.
    @Published var zoom: Double = 1.5 { didSet { if zoom != oldValue { applyZoom() } } }
    @Published private(set) var zoomRange: ClosedRange<Double> = 1...6
    /// Exposure target bias in EV; negative darkens the bright OLED screen.
    @Published var bias: Double = -1.7 { didSet { if bias != oldValue { applyBias() } } }
    @Published private(set) var biasRange: ClosedRange<Double> = -3...1
    @Published private(set) var lensName = ""

    private let sessionQueue = DispatchQueue(label: "com.ethan.shentijiance.qr.session")
    private let videoQueue = DispatchQueue(label: "com.ethan.shentijiance.qr.video")
    private var device: AVCaptureDevice?
    /// The device zoom factor that equals "1×" (the wide camera inside a virtual device).
    private var wideFactor: CGFloat = 1
    private var delivered = false
    private var lastVision = Date.distantPast
    private var visionTick = 0
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { self.configure() }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                if ok { self.sessionQueue.async { self.configure() } } else { self.publish(.denied) }
            }
        default:
            publish(.denied)
        }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    /// Tap to focus: a point in device coordinates (0...1).
    func focus(at point: CGPoint) {
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            else if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = point }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.unlockForConfiguration()
        }
    }

    private func publish(_ state: State) {
        DispatchQueue.main.async { self.state = state }
    }

    private static func bestBackCamera() -> AVCaptureDevice? {
        // Virtual devices with an ultra-wide lens switch to it for close focus (macro) on their own.
        let order: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera,
                                                    .builtInDualCamera, .builtInWideAngleCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: order, mediaType: .video, position: .back).devices
        for type in order { if let d = found.first(where: { $0.deviceType == type }) { return d } }
        return AVCaptureDevice.default(for: .video)
    }

    private func configure() {
        guard device == nil else {
            if !session.isRunning { session.startRunning() }
            return
        }
        guard let d = Self.bestBackCamera(), let input = try? AVCaptureDeviceInput(device: d) else {
            return publish(.unavailable)
        }
        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return publish(.unavailable)
        }
        session.addInput(input)
        for preset in [AVCaptureSession.Preset.hd4K3840x2160, .hd1920x1080, .high] where session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            break
        }

        let metadata = AVCaptureMetadataOutput()
        if session.canAddOutput(metadata) {
            session.addOutput(metadata)
            metadata.setMetadataObjectsDelegate(self, queue: .main)
            if metadata.availableMetadataObjectTypes.contains(.qr) { metadata.metadataObjectTypes = [.qr] }
        }
        let video = AVCaptureVideoDataOutput()
        video.alwaysDiscardsLateVideoFrames = true
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        if session.canAddOutput(video) {
            session.addOutput(video)
            video.setSampleBufferDelegate(self, queue: videoQueue)
        }
        session.commitConfiguration()

        device = d
        var wide: CGFloat = 1
        if d.isVirtualDevice, d.constituentDevices.first?.deviceType == .builtInUltraWideCamera,
           let first = d.virtualDeviceSwitchOverVideoZoomFactors.first {
            wide = CGFloat(truncating: first)
        }
        wideFactor = wide
        let minZoom = Double(d.minAvailableVideoZoomFactor / wide)
        let maxZoom = Double(min(d.maxAvailableVideoZoomFactor, wide * 8) / wide)
        let minBias = Double(max(d.minExposureTargetBias, -4))
        let maxBias = Double(min(d.maxExposureTargetBias, 2))
        let name: String
        switch d.deviceType {
        case .builtInTripleCamera: name = "三摄（近距离自动切换微距）"
        case .builtInDualWideCamera: name = "双摄（近距离自动切换微距）"
        case .builtInDualCamera: name = "双摄"
        default: name = "广角镜头"
        }

        let startZoom = min(max(1.5, minZoom), maxZoom)
        let startBias = min(max(-1.7, minBias), maxBias)
        if (try? d.lockForConfiguration()) != nil {
            let centre = CGPoint(x: 0.5, y: 0.5)
            if d.isVirtualDevice { d.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: []) }
            if d.isAutoFocusRangeRestrictionSupported { d.autoFocusRangeRestriction = .near }
            if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = false }
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = centre }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = centre }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.setExposureTargetBias(Float(startBias), completionHandler: nil)
            d.videoZoomFactor = min(max(CGFloat(startZoom) * wide, d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
            d.unlockForConfiguration()
        }
        session.startRunning()

        DispatchQueue.main.async {
            self.zoomRange = minZoom...max(maxZoom, minZoom + 0.1)
            self.biasRange = minBias...max(maxBias, minBias + 0.1)
            self.lensName = name
            self.zoom = startZoom
            self.bias = startBias
            self.state = .running
        }
    }

    private func applyZoom() {
        let value = CGFloat(zoom)
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            d.videoZoomFactor = min(max(value * self.wideFactor, d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
            d.unlockForConfiguration()
        }
    }

    private func applyBias() {
        let value = Float(bias)
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            d.setExposureTargetBias(min(max(value, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
            d.unlockForConfiguration()
        }
    }

    private func deliver(_ code: String) {
        DispatchQueue.main.async {
            guard !self.delivered else { return }
            self.delivered = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self.stop()
            self.onCode?(code)
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        for object in objects {
            if let code = (object as? AVMetadataMachineReadableCodeObject)?.stringValue, !code.isEmpty {
                return deliver(code)
            }
        }
    }

    /// Vision fallback, about four times a second, on the centre of the frame. Every other try
    /// uses a grey, contrast-boosted copy, alternating with an inverted one.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastVision) > 0.25, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastVision = now
        visionTick += 1
        let roi = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        if visionTick % 2 == 1 {
            if let code = QRDecoder.vision(buffer, regionOfInterest: roi) { deliver(code) }
            return
        }
        var image = CIImage(cvPixelBuffer: buffer)
        let e = image.extent
        image = image.cropped(to: CGRect(x: e.minX + e.width * 0.2, y: e.minY + e.height * 0.2,
                                         width: e.width * 0.6, height: e.height * 0.6))
        let variants = QRDecoder.variants(of: image)
        guard !variants.isEmpty else { return }
        let pick = (visionTick / 2) % 2 == 0 ? variants[0] : variants[min(1, variants.count - 1)]
        if let cg = ciContext.createCGImage(pick, from: pick.extent), let code = QRDecoder.vision(cg) { deliver(code) }
    }
}

// MARK: Preview

struct QRPreview: UIViewRepresentable {
    let camera: QRCamera

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        let camera = camera
        view.onTap = { [weak view] point in
            guard let view else { return }
            camera.focus(at: view.previewLayer.captureDevicePointConverted(fromLayerPoint: point))
            view.showFocus(at: point)
        }
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onTap: ((CGPoint) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            onTap?(gesture.location(in: self))
        }

        func showFocus(at point: CGPoint) {
            let ring = UIView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
            ring.center = point
            ring.layer.borderColor = UIColor.systemYellow.cgColor
            ring.layer.borderWidth = 1.5
            ring.layer.cornerRadius = 12
            ring.alpha = 0
            addSubview(ring)
            UIView.animate(withDuration: 0.15, animations: { ring.alpha = 1 }) { _ in
                UIView.animate(withDuration: 0.4, delay: 0.5, options: [], animations: { ring.alpha = 0 }) { _ in
                    ring.removeFromSuperview()
                }
            }
        }
    }
}

/// Darkens everything but the square scan frame.
private struct ScanMask: View {
    let side: CGFloat

    var body: some View {
        GeometryReader { geo in
            let rect = CGRect(x: (geo.size.width - side) / 2, y: (geo.size.height - side) / 2, width: side, height: side)
            ZStack {
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: geo.size))
                    p.addRoundedRect(in: rect, cornerSize: CGSize(width: 24, height: 24), style: .continuous)
                }
                .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.95), lineWidth: 2.5)
                    .frame(width: side, height: side)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

// MARK: Sheet

struct QRScanSheet: View {
    let onResult: (BandQR) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = QRCamera()
    @State private var showsPhotos = false
    @State private var photo: PhotosPickerItem?
    @State private var decoding = false
    @State private var message: String?
    @State private var asksMAC = false
    @State private var macText = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            QRPreview(camera: camera).ignoresSafeArea()
            ScanMask(side: 200).ignoresSafeArea().allowsHitTesting(false)

            if camera.state == .denied || camera.state == .unavailable {
                Text(camera.state == .denied ? "无法使用相机。请在 设置 › 身体检测 中允许相机，或用下方的「从相册选择」/「手动输入 MAC」。"
                                             : "这台设备没有可用的后置相机。")
                    .textStyle(.body)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(FBSpace.l)
            }

            VStack(spacing: 0) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .modifier(FBGlassCard(radius: 22))
                    }
                    .accessibilityLabel("关闭")
                    Spacer()
                    if !camera.lensName.isEmpty {
                        Text(camera.lensName)
                            .textStyle(.subhead)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .modifier(FBGlassCard(radius: 18))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, FBSpace.gutter)
                .padding(.top, FBSpace.s)

                Spacer()
                controls
                    .padding(.horizontal, FBSpace.gutter)
                    .padding(.bottom, FBSpace.s)
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            camera.onCode = { code in finish(code) }
            camera.start()
        }
        .onDisappear { camera.stop() }
        .photosPicker(isPresented: $showsPhotos, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            if let item { decode(item) }
        }
        .alert("手动输入 MAC", isPresented: $asksMAC) {
            TextField("例如 AA:BB:CC:DD:EE:FF", text: $macText)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("确定") { submitMAC() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("手环上 设置 › 关于（设备信息）里通常能看到蓝牙 MAC 地址，12 位十六进制。")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: FBSpace.s) {
            HStack(spacing: FBSpace.xs) {
                if decoding { ProgressView().tint(.white) }
                Text(message ?? "把手环屏幕放进方框，距离约 8–15 厘米。看不清就拉远一点、再放大；太亮就把亮度往左调。点画面可对焦。")
                    .textStyle(.subhead)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .animation(FBMotion.standard, value: message)
            }
            sliderRow(systemImage: "plus.magnifyingglass", title: "缩放", value: $camera.zoom, range: camera.zoomRange,
                      label: String(format: "%.1f×", camera.zoom))
            sliderRow(systemImage: "sun.max", title: "亮度", value: $camera.bias, range: camera.biasRange,
                      label: String(format: "%+.1f", camera.bias))
            HStack(spacing: FBSpace.xs) {
                Button("从相册选择") { showsPhotos = true }
                    .buttonStyle(.fbSecondary(fullWidth: true))
                    .disabled(decoding)
                Button("手动输入 MAC") { asksMAC = true }
                    .buttonStyle(.fbSecondary(fullWidth: true))
            }
        }
        .padding(FBSpace.m)
        .modifier(FBGlassCard())
    }

    private func sliderRow(systemImage: String, title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, label: String) -> some View {
        HStack(spacing: FBSpace.s) {
            Image(systemName: systemImage)
                .frame(width: 22)
                .foregroundStyle(.white)
                .accessibilityHidden(true)
            Slider(value: value, in: range)
                .tint(.white)
                .accessibilityLabel(title)
                .accessibilityValue(label)
            Text(label)
                .font(.system(size: 14, weight: .medium).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 48, alignment: .trailing)
        }
        .disabled(camera.state != .running)
    }

    private func finish(_ code: String) {
        onResult(BandQR.parse(code))
        dismiss()
    }

    private func decode(_ item: PhotosPickerItem) {
        decoding = true
        message = "正在识别图片里的二维码…"
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            guard let data, let image = UIImage(data: data)?.cgImage else {
                decoding = false
                message = "无法读取这张图片。"
                return
            }
            let code = await Task.detached(priority: .userInitiated) { QRDecoder.decode(image) }.value
            decoding = false
            photo = nil
            if let code {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                finish(code)
            } else {
                message = "这张图片里没有识别到二维码。换一张更清晰、二维码更大的照片或截图试试。"
            }
        }
    }

    private func submitMAC() {
        guard let mac = BandQR.normaliseMAC(macText) else {
            message = "MAC 格式不对：需要 12 位十六进制，例如 AA:BB:CC:DD:EE:FF。"
            return
        }
        onResult(BandQR(mac: mac, model: nil, did: nil, raw: "手动输入"))
        dismiss()
    }
}
