import AVFoundation
import SafariServices
import SwiftUI
import UIKit

// 身体检测: two more ways to find the band's key, next to the Mi Fitness folder.
// 1. Scan the pairing QR code the band shows: it identifies the band (MAC, model). The key itself
//    is not in the QR; it comes from the folder or the account, and the scan picks the right one.
// 2. Sign in with the Xiaomi account (UNOFFICIAL): reads the key from the Mi Fitness cloud.

/// What a band's pairing QR code tells about the band.
struct BandQR: Equatable {
    var mac: String?
    var model: String?
    var did: String?
    var raw: String

    var macSuffix: String? {
        guard let mac else { return nil }
        let hex = mac.uppercased().filter(\.isHexDigit)
        return hex.count >= 4 ? String(hex.suffix(4)) : nil
    }

    /// Accepts a URL with query items (mac=, model=, did=, ...) or any text with a MAC in it.
    static func parse(_ text: String) -> BandQR {
        var qr = BandQR(raw: text)
        if let c = URLComponents(string: text), let items = c.queryItems {
            for item in items {
                let name = item.name.lowercased()
                guard let value = item.value, !value.isEmpty else { continue }
                if name.contains("mac") || name == "m" { qr.mac = normaliseMAC(value) ?? qr.mac }
                if name.contains("model") || name == "pid" { qr.model = value }
                if name == "did" || name.contains("deviceid") { qr.did = value }
            }
        }
        if qr.mac == nil {
            let pattern = "([0-9A-Fa-f]{2}[:\\-]){5}[0-9A-Fa-f]{2}"
            if let r = text.range(of: pattern, options: .regularExpression) {
                qr.mac = normaliseMAC(String(text[r]))
            } else if let r = text.range(of: "(?<![0-9A-Fa-f])[0-9A-Fa-f]{12}(?![0-9A-Fa-f])", options: .regularExpression) {
                qr.mac = normaliseMAC(String(text[r]))
            }
        }
        return qr
    }

    static func normaliseMAC(_ s: String) -> String? {
        let hex = s.uppercased().filter(\.isHexDigit)
        guard hex.count == 12 else { return nil }
        var parts: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let n = hex.index(i, offsetBy: 2)
            parts.append(String(hex[i..<n]))
            i = n
        }
        return parts.joined(separator: ":")
    }
}

// MARK: QR scanner

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var delivered = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async { ok ? self?.configure() : self?.showDenied() }
            }
        }

        private func configure() {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return showDenied() }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            preview = layer
            DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
        }

        private func showDenied() {
            let label = UILabel()
            label.text = "无法使用相机。请在 设置 › 身体检测 中允许相机。"
            label.textColor = .white
            label.numberOfLines = 0
            label.textAlignment = .center
            label.frame = view.bounds.insetBy(dx: 24, dy: 0)
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(label)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { if s.isRunning { s.stopRunning() } }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !delivered, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            delivered = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(code)
        }
    }
}

struct QRScanSheet: View {
    let onResult: (BandQR) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .bottom) {
            QRScannerView { code in
                onResult(BandQR.parse(code))
                dismiss()
            }
            .ignoresSafeArea()
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(.white.opacity(0.9), lineWidth: 3)
                .frame(width: 240, height: 240)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            VStack(spacing: FBSpace.s) {
                Text("对准手环屏幕上的配对二维码")
                    .textStyle(.body)
                    .foregroundStyle(.white)
                Button("取消") { dismiss() }
                    .buttonStyle(.fbSecondary(fullWidth: true))
            }
            .padding(FBSpace.m)
            .modifier(FBGlassCard())
            .padding(FBSpace.gutter)
        }
    }
}

// MARK: Xiaomi account (unofficial)

struct SafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct XiaomiLoginSheet: View {
    let onKeys: ([BandKey]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var status: String?
    @State private var web: XiaomiCloud.WebLogin?
    @State private var showsWeb = false
    @State private var task: Task<Void, Never>?
    @State private var http = XiaomiCloud.HTTP()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "小米账号登录") { task?.cancel(); dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: FBSpace.m) {
                    Card {
                        HStack(alignment: .firstTextBaseline, spacing: FBSpace.s) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.low)
                            Text("非官方功能：直接调用小米运动健康的云端接口读取手环密钥，小米随时可能改动导致失效。账号密码只发往 account.xiaomi.com，不会保存；只有密钥存进本机钥匙串。请用小米运动健康里登录的同一个账号，第三方（Google/微信）登录的账号需先在小米账号设置密码。")
                                .textStyle(.subhead)
                                .foregroundStyle(.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    SectionHeader(title: "方式一：在小米网页登录（推荐）")
                    Text("在小米官方登录页完成登录，支持短信验证和验证码。登录后回到这里，会自动读取密钥。")
                        .textStyle(.body).foregroundStyle(.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("打开小米登录页") { startWeb() }
                        .buttonStyle(.fbSecondary(fullWidth: true))
                        .disabled(busy)
                    if let qr = web?.qrImageURL {
                        HStack {
                            Spacer()
                            AsyncImage(url: qr) { image in
                                image.resizable().interpolation(.none).scaledToFit()
                            } placeholder: { ProgressView() }
                            .frame(width: 160, height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            Spacer()
                        }
                        Footnote("也可以用另一台已登录小米账号的手机扫描这个二维码。")
                    }

                    SectionHeader(title: "方式二：账号密码")
                    VStack(spacing: FBSpace.xs) {
                        TextField("小米账号 / 手机号 / 邮箱", text: $user)
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .modifier(FBGlassCard(radius: 14))
                        SecureField("密码", text: $password)
                            .textContentType(.password)
                            .padding(12)
                            .modifier(FBGlassCard(radius: 14))
                    }
                    Button("登录并读取密钥") { startPassword() }
                        .buttonStyle(.fbPrimary)
                        .disabled(busy || user.isEmpty || password.isEmpty)

                    if let status {
                        HStack(spacing: FBSpace.s) {
                            if busy { ProgressView() }
                            Text(status).textStyle(.body).foregroundStyle(.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, FBSpace.gutter)
                .padding(.bottom, FBSpace.l)
                .animation(FBMotion.standard, value: status)
            }
        }
        .fbSheet(.form)
        .sheet(isPresented: $showsWeb) {
            if let url = web?.loginURL { SafariView(url: url).ignoresSafeArea() }
        }
        .onDisappear { task?.cancel() }
    }

    private func startWeb() {
        task?.cancel()
        busy = true
        status = "正在打开小米登录页…"
        task = Task {
            do {
                let w = try await XiaomiCloud.startWebLogin(http: http)
                web = w
                showsWeb = true
                status = "等待你在小米页面完成登录…"
                let login = try await XiaomiCloud.waitForWebLogin(w, http: http)
                showsWeb = false
                await finish(login)
            } catch is CancellationError {
            } catch {
                fail(error)
            }
        }
    }

    private func startPassword() {
        task?.cancel()
        busy = true
        status = "正在登录…"
        let u = user.trimmingCharacters(in: .whitespaces), p = password
        task = Task {
            do {
                let login = try await XiaomiCloud.login(user: u, password: p, http: http)
                await finish(login)
            } catch {
                fail(error)
            }
        }
    }

    private func finish(_ login: XiaomiCloud.Login) async {
        do {
            status = "已登录，正在读取手环…"
            let token = try await XiaomiCloud.serviceToken(login, http: http)
            let devices = try await XiaomiCloud.devices(login, token: token, http: http)
            let keys = devices.compactMap { d -> BandKey? in
                guard let k = d.key else { return nil }
                return BandKey(name: d.name.isEmpty ? "Xiaomi Smart Band 10" : d.name, mac: d.mac, hex: k)
            }
            guard !keys.isEmpty else { throw XiaomiCloud.Failure.noDevices }
            busy = false
            status = "找到 \(keys.count) 个密钥。"
            password = ""
            onKeys(keys)
            dismiss()
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        busy = false
        status = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
