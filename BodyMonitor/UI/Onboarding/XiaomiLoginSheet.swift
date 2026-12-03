import SwiftUI
import UIKit
import WebKit

// 身体检测: Xiaomi account sign-in (UNOFFICIAL) that reads the band key from the Mi Fitness cloud.
// Works on one iPhone: Xiaomi's own page inside the app (WKWebView), or account + password with
// 2FA opened in the same page. The QR code needs a second device and is only a fallback.

// MARK: web view

/// What the in-app Xiaomi page leaves behind once the account is signed in.
struct XiaomiWebResult {
    var cookies: [HTTPCookie]
    /// The STS callback the page tried to open (kept, not followed).
    var stsURL: URL?
    /// ssecurity, when a response carried it in the extension-pragma header.
    var ssecurity: String?
    var manual: Bool
}

struct XiaomiWebTarget: Identifiable {
    let id = UUID()
    let url: URL
    let cookies: [HTTPCookie]
    let reason: String
}

@MainActor
final class XiaomiWebController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let log: XiaomiCloud.Log
    let onDone: (XiaomiWebResult) -> Void
    @Published var loading = true
    @Published var hasPassToken = false
    private(set) var webView: WKWebView!
    private var done = false
    private var stsURL: URL?
    private var ssecurity: String?

    init(log: XiaomiCloud.Log, onDone: @escaping (XiaomiWebResult) -> Void) {
        self.log = log
        self.onDone = onDone
        super.init()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func start(_ target: XiaomiWebTarget, deviceID: String) {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        var cookies = target.cookies
        for domain in [".xiaomi.com", ".mi.com"] where !cookies.contains(where: { $0.name == "deviceId" && $0.domain == domain }) {
            if let c = HTTPCookie(properties: [.domain: domain, .path: "/", .name: "deviceId", .value: deviceID, .secure: "TRUE"]) {
                cookies.append(c)
            }
        }
        log.add("[网页] 打开 \(XiaomiCloud.short(target.url))（\(target.reason)），预置 Cookie \(cookies.map(\.name).joined(separator: ","))")
        Task {
            for c in cookies { await store.setCookie(c) }
            webView.load(URLRequest(url: target.url))
        }
    }

    /// Called by the page's redirect to STS, by passToken appearing, or by the 「我已登录」 button.
    func finish(manual: Bool) {
        guard !done else { return }
        done = true
        log.add("[网页] 结束网页登录（\(manual ? "手动" : "自动")）")
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            self.onDone(XiaomiWebResult(cookies: cookies, stsURL: self.stsURL, ssecurity: self.ssecurity, manual: manual))
        }
    }

    private func isSTS(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host.hasSuffix("io.mi.com") && url.path.lowercased().contains("sts")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.allow); return }
        if action.targetFrame?.isMainFrame ?? true {
            log.add("[网页] → \(XiaomiCloud.short(url))")
        }
        if isSTS(url) {
            stsURL = url
            if ssecurity == nil, let s = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "ssecurity" })?.value { ssecurity = s }
            log.add("[网页] 捕获到 STS 回调，登录已完成")
            decisionHandler(.cancel)
            finish(manual: false)
            return
        }
        if let scheme = url.scheme?.lowercased(), scheme != "https", scheme != "http", scheme != "about", scheme != "blob", scheme != "data" {
            log.add("[网页] 拦截外部跳转 \(scheme)://")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let r = response.response as? HTTPURLResponse {
            for (k, v) in r.allHeaderFields where (k as? String)?.lowercased() == "extension-pragma" {
                if let s = v as? String, let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                   let sec = obj["ssecurity"] as? String, !sec.isEmpty {
                    ssecurity = sec
                    log.add("[网页] 响应头里有 ssecurity")
                }
            }
            if response.isForMainFrame, r.statusCode >= 400 {
                log.add("[网页] \(XiaomiCloud.short(r.url)) HTTP \(r.statusCode)")
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { loading = true }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        checkPassToken()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        failed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        failed(error)
    }

    private func failed(_ error: Error) {
        let ns = error as NSError
        // Cancelled loads (our STS cancel, frame load interrupted) are expected.
        if ns.code == NSURLErrorCancelled || ns.code == 102 { return }
        log.add("[网页] 加载失败 \(ns.domain) \(ns.code)")
        checkPassToken()
    }

    /// target=_blank links open in the same view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let url = action.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    private func checkPassToken() {
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self, !self.done else { return }
            let has = cookies.contains { $0.name == "passToken" && !$0.value.isEmpty && $0.domain.hasSuffix("xiaomi.com") }
            if has, !self.hasPassToken {
                self.hasPassToken = true
                self.log.add("[网页] 检测到 passToken，2 秒后自动继续")
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    self.finish(manual: false)
                }
            }
        }
    }
}

struct XiaomiWebView: UIViewRepresentable {
    let controller: XiaomiWebController
    func makeUIView(context: Context) -> WKWebView { controller.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

struct XiaomiWebSheet: View {
    let target: XiaomiWebTarget
    let deviceID: String
    @StateObject var controller: XiaomiWebController
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("取消", action: onCancel)
                Spacer()
                if controller.loading { ProgressView().padding(.trailing, 6) }
                Text("小米账号登录").font(.headline)
                Spacer()
                Button("我已登录") { controller.finish(manual: true) }
                    .fontWeight(.semibold)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Text(controller.hasPassToken ? "已登录，正在继续…" : "在下面的小米官方页面登录（支持短信验证）。登录完成后会自动返回；若没有自动返回，点右上角「我已登录」。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            Divider()
            XiaomiWebView(controller: controller)
        }
        .onAppear { controller.start(target, deviceID: deviceID) }
    }
}

// MARK: sheet

struct XiaomiLoginSheet: View {
    let onKeys: ([BandKey]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var status: String?
    @State private var failed = false
    @State private var task: Task<Void, Never>?
    @State private var log = XiaomiCloud.Log()
    @State private var http: XiaomiCloud.HTTP?
    @State private var webTarget: XiaomiWebTarget?
    @State private var copied = false
    // QR (fallback)
    @State private var showsQR = false
    @State private var qr: XiaomiCloud.WebLogin?
    @State private var qrImage: UIImage?
    @State private var qrSaved: String?

    static let webStart = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=\(XiaomiCloud.sid)&_locale=zh_CN")!

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "小米账号登录") { task?.cancel(); dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: FBSpace.m) {
                    Card {
                        HStack(alignment: .firstTextBaseline, spacing: FBSpace.s) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.low)
                            Text("非官方功能：调用小米运动健康的云端接口读取手环密钥，小米随时可能改动导致失效。账号密码只发往 account.xiaomi.com，不会保存；只有密钥存进本机钥匙串。请用小米运动健康里登录的同一个账号。")
                                .textStyle(.subhead)
                                .foregroundStyle(.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    SectionHeader(title: "方式一：在小米网页登录（推荐）")
                    Text("在 App 内打开小米官方登录页，只需这一台 iPhone，支持短信/邮箱验证。登录完成后自动读取密钥。")
                        .textStyle(.body).foregroundStyle(.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("打开小米登录页") { openWeb(Self.webStart, cookies: [], reason: "网页登录") }
                        .buttonStyle(.fbPrimary)
                        .disabled(busy)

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
                        .buttonStyle(.fbSecondary(fullWidth: true))
                        .disabled(busy || user.isEmpty || password.isEmpty)
                    Footnote("需要短信验证时会自动打开小米验证页面。用微信/Google 登录的账号请先在小米账号里设置密码，或用方式一。")

                    if let status {
                        HStack(alignment: .top, spacing: FBSpace.s) {
                            if busy { ProgressView() }
                            Text(status).textStyle(.body)
                                .foregroundStyle(failed ? Color.red : Color.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .transition(.opacity)
                    }
                    if status != nil {
                        Button(copied ? "已复制调试信息" : "复制调试信息") {
                            UIPasteboard.general.string = log.text
                            copied = true
                        }
                        .buttonStyle(.fbSecondary(fullWidth: true))
                        Footnote("调试信息只含步骤、网址路径、状态码，已隐藏所有令牌、密钥和密码，可以直接发给帮你排查的人。")
                    }

                    DisclosureGroup(isExpanded: $showsQR) {
                        VStack(alignment: .leading, spacing: FBSpace.s) {
                            Text("需要另一台已登录小米账号的手机（小米/米家/小米运动健康 App 扫码）。只有一台 iPhone 时请用方式一。")
                                .textStyle(.subhead).foregroundStyle(.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button(qr == nil ? "生成二维码" : "重新生成二维码") { startQR() }
                                .buttonStyle(.fbSecondary(fullWidth: true))
                                .disabled(busy && qr == nil)
                            if let qrImage {
                                HStack {
                                    Spacer()
                                    Image(uiImage: qrImage).resizable().interpolation(.none).scaledToFit()
                                        .frame(width: 180, height: 180)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Spacer()
                                }
                                Button("保存二维码到相册") { saveQR(qrImage) }
                                    .buttonStyle(.fbSecondary(fullWidth: true))
                                if let qrSaved { Footnote(qrSaved) }
                            }
                        }
                        .padding(.top, FBSpace.s)
                    } label: {
                        Text("方式三：二维码（需要另一台设备）").textStyle(.headline).foregroundStyle(.textPrimary)
                    }
                }
                .padding(.horizontal, FBSpace.gutter)
                .padding(.bottom, FBSpace.l)
                .animation(FBMotion.standard, value: status)
            }
        }
        .fbSheet(.form)
        .fullScreenCover(item: $webTarget) { target in
            XiaomiWebSheet(target: target, deviceID: http?.deviceID ?? "",
                           controller: XiaomiWebController(log: log) { result in
                               webTarget = nil
                               webFinished(result)
                           },
                           onCancel: {
                               log.add("[网页] 用户取消")
                               webTarget = nil
                               busy = false
                               status = "已取消网页登录。"
                           })
        }
        .onDisappear { task?.cancel() }
    }

    // MARK: actions

    /// One HTTP session per sheet: the web page, 2FA and API calls share its device id and cookies.
    private func session() -> XiaomiCloud.HTTP {
        if let http { return http }
        let h = XiaomiCloud.HTTP(log: log)
        http = h
        return h
    }

    private func begin(_ what: String) {
        task?.cancel()
        busy = true
        failed = false
        copied = false
        status = what
        log.add("==== \(what) ====")
    }

    private func openWeb(_ url: URL, cookies: [HTTPCookie], reason: String) {
        begin("等待你在小米页面完成登录…")
        _ = session()
        webTarget = XiaomiWebTarget(url: url, cookies: cookies, reason: reason)
    }

    private func webFinished(_ result: XiaomiWebResult) {
        let http = session()
        busy = true
        status = "第2步：正在获取 ssecurity…"
        task = Task {
            do {
                http.importCookies(result.cookies)
                let names = Dictionary(grouping: result.cookies.filter { $0.domain.contains("mi") }, by: \.domain)
                    .map { "\($0.key)[\($0.value.map(\.name).sorted().joined(separator: ","))]" }
                    .sorted().joined(separator: " ")
                log.add("[网页] Cookie 名称：\(names)")
                let pass = result.cookies.last { $0.name == "passToken" && !$0.value.isEmpty }?.value
                let uid = result.cookies.last { $0.name == "userId" && !$0.value.isEmpty }?.value ?? ""
                var login: XiaomiCloud.Login?
                var stepError: Error?
                if let pass {
                    do { login = try await XiaomiCloud.loginWithPassToken(userID: uid, passToken: pass, http: http) } catch { stepError = error }
                }
                if login == nil, let sts = result.stsURL, let sec = result.ssecurity {
                    log.add("[网页] 改用捕获的 STS 回调 + 响应头 ssecurity")
                    login = XiaomiCloud.Login(userID: uid, cUserID: http.cookie("cUserId") ?? "", ssecurity: sec,
                                              location: sts.absoluteString, nonce: nil, passToken: pass)
                }
                guard let login else {
                    if let stepError { throw stepError }
                    throw XiaomiCloud.StageError(
                        step: 1, title: "网页登录后没有拿到登录凭证（passToken）",
                        detail: result.manual ? "看起来还没有登录完成。请在小米页面登录成功后再点「我已登录」。" : "请重试，或把调试信息发给我。")
                }
                await finish(login, http: http)
            } catch is CancellationError {
            } catch {
                fail(error)
            }
        }
    }

    private func startPassword() {
        begin("第1步：正在登录小米账号…")
        let http = session()
        let u = user.trimmingCharacters(in: .whitespaces), p = password
        task = Task {
            do {
                let login = try await XiaomiCloud.login(user: u, password: p, http: http)
                await finish(login, http: http)
            } catch XiaomiCloud.Failure.needsVerification(let url) {
                status = "小米要求二次验证，请在打开的页面完成验证…"
                webTarget = XiaomiWebTarget(url: url, cookies: http.jar.cookies ?? [], reason: "二次验证")
            } catch XiaomiCloud.Failure.needsCaptcha {
                status = "小米要求图形验证码，请在打开的小米页面登录…"
                webTarget = XiaomiWebTarget(url: Self.webStart, cookies: http.jar.cookies ?? [], reason: "验证码")
            } catch is CancellationError {
            } catch {
                fail(error)
            }
        }
    }

    private func startQR() {
        begin("正在生成二维码…")
        let http = session()
        qrImage = nil
        qrSaved = nil
        task = Task {
            do {
                let w = try await XiaomiCloud.startQRLogin(http: http)
                qr = w
                if let u = w.qrImageURL, let res = try? await URLSession.shared.data(from: u) {
                    qrImage = UIImage(data: res.0)
                }
                status = "等待另一台设备扫码确认…"
                let login = try await XiaomiCloud.waitForQRLogin(w, http: http)
                await finish(login, http: http)
            } catch is CancellationError {
            } catch {
                fail(error)
            }
        }
    }

    private func saveQR(_ image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        qrSaved = "已保存到相册（如果没有，请在 设置 › 身体检测 › 照片 里允许添加照片）。"
    }

    private func finish(_ login: XiaomiCloud.Login, http: XiaomiCloud.HTTP) async {
        do {
            status = "第3步：正在获取服务令牌…"
            let token = try await XiaomiCloud.serviceToken(login, http: http)
            log.add("[第3步] 成功拿到服务令牌")
            status = "第4步：正在读取手环和密钥…"
            let devices = try await XiaomiCloud.devices(login, token: token, http: http)
            let keys = devices.compactMap { d -> BandKey? in
                guard let k = d.key else { return nil }
                return BandKey(name: d.name.isEmpty ? "Xiaomi Smart Band 10" : d.name, mac: d.mac, hex: k)
            }
            guard !keys.isEmpty else {
                throw XiaomiCloud.StageError(step: 4, title: "没有找到手环密钥", detail: "")
            }
            log.add("[第4步] 找到 \(keys.count) 个密钥")
            busy = false
            status = "找到 \(keys.count) 个密钥。"
            password = ""
            onKeys(keys)
            dismiss()
        } catch is CancellationError {
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        busy = false
        failed = true
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        log.add("失败：\(text)")
        status = text + "\n\n可点「复制调试信息」发给我排查。"
    }
}
