import CryptoKit
import Foundation

/// 身体检测 — UNOFFICIAL Xiaomi account sign-in that reads the band's auth key from the Mi Fitness
/// cloud. Not an API Xiaomi documents; it can stop working whenever Xiaomi changes it.
///
/// Interoperability facts, as public tools describe them (Xiaomi-cloud-tokens-extractor (MIT),
/// huami-token (MIT), better-mi-fitness-sync, AstroBox, Gadgetbridge docs); written fresh here:
/// 1. Sign in to account.xiaomi.com for Mi Fitness (sid `miothealth`): in Xiaomi's own web page
///    inside the app (WKWebView), with account + password (`serviceLogin` → `serviceLoginAuth2`,
///    hash = MD5 upper hex), or by QR long poll. Whatever way, the account ends with a `passToken`.
/// 2. `GET /pass/serviceLogin?sid=miothealth&_json=true` with cookies userId + passToken returns
///    `ssecurity`, `nonce` and the STS `location`.
/// 3. `GET location&clientSign=base64(SHA1("nonce=<nonce>&<ssecurity>"))&_userIdNeedEncrypt=true`
///    answers with the `serviceToken` (Set-Cookie or a `miothealth_serviceToken` header).
/// 4. POST `/app/v1/source/get_source_list` on hlth.io.mi.com (China; regions as `<r>.hlth.io.mi.com`)
///    with "ENCRYPT-RC4" parameters; each `detail` carries `mac` and the key (`encrypt_key`, 32 hex).
///
/// Nothing is stored: the session lives only for this sign-in; only the keys go to the keychain.
/// The debug log keeps hosts, paths, HTTP codes, Xiaomi codes and field names, never values.
enum XiaomiCloud {
    struct Device: Identifiable, Equatable {
        var id: String { "\(host)|\(did)|\(key ?? "")" }
        let host: String
        let name: String
        let model: String
        let did: String
        let mac: String?
        let key: String?
    }

    /// A failure at one numbered step, in Chinese, with a short redacted detail.
    struct StageError: LocalizedError {
        let step: Int
        let title: String
        let detail: String
        var errorDescription: String? { detail.isEmpty ? "第\(step)步：\(title)" : "第\(step)步：\(title)\n\(detail)" }
    }

    enum Failure: LocalizedError {
        case wrongPassword(String)
        case needsVerification(URL)
        case needsCaptcha(URL?)
        case timeout

        var errorDescription: String? {
            switch self {
            case .wrongPassword(let d): "第1步：登录失败（\(d)）。请检查账号密码，或改用「在小米网页登录」。"
            case .needsVerification: "小米要求二次验证，正在打开验证页面…"
            case .needsCaptcha: "小米要求输入图形验证码，请改用「在小米网页登录」。"
            case .timeout: "登录超时。"
            }
        }
    }

    /// Everything needed after step 2.
    struct Login {
        var userID: String
        var cUserID: String
        var ssecurity: String
        var location: String
        var nonce: String?
        var passToken: String?
    }

    static let sid = "miothealth"
    static let callback = "https://sts-hlth.io.mi.com/healthapp/sts"
    static let mihomeAgent: String = {
        let lower = String((0..<18).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
        let upper = String((0..<13).map { _ in "ABCDE".randomElement()! })
        return "\(lower)-\(upper) APP/com.xiaomi.mihome APPV/10.5.201"
    }()
    static let fitnessAgent = "APP/com.xiaomi.miwatch.pro APPV/3.49.1 iosPassportSDK/4.2.64 iOS/18.7.8 MK/aVBob25lMTQsMw== DEVT/aVBob25l DEVS/aU9T BRA/QXBwbGU= L/zh_CN miHSTS"

    // MARK: debug log (redacted)

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private let start = Date()

        func add(_ line: String) {
            let t = String(format: "%6.1fs", Date().timeIntervalSince(start))
            lock.lock(); lines.append("\(t) \(XiaomiCloud.redact(line))"); lock.unlock()
        }

        var text: String {
            lock.lock(); defer { lock.unlock() }
            let head = "身体检测 小米登录调试信息（已隐藏令牌/密钥/密码）\n" +
                "iOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            return head + lines.joined(separator: "\n")
        }

        var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return lines.isEmpty }
    }

    /// Replaces anything that looks like a token, key, or long id with a placeholder.
    static func redact(_ s: String) -> String {
        var out = s
        // key=value pairs whose names carry secrets.
        let names = "(passToken|serviceToken|[a-z]*_serviceToken|ssecurity|psecurity|nonce|_nonce|clientSign|_ssign|sign|_sign|hash|password|pwd_hash|ticket|encrypt_key|encryptKey|auth_key|authKey|token|cUserId|userId|deviceId|PassportDeviceId|p_ts|d|slh|ph|context|step1Token)"
        if let re = try? NSRegularExpression(pattern: "(?i)\\b\(names)=([^&;\\s\"]+)") {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1=‹隐藏›")
        }
        if let re = try? NSRegularExpression(pattern: "(?i)\"\(names)\"\\s*:\\s*(\"[^\"]*\"|[0-9]+)") {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "\"$1\":‹隐藏›")
        }
        // Long opaque strings (base64 / hex / urlencoded).
        if let re = try? NSRegularExpression(pattern: "[A-Za-z0-9+/=_%\\-]{24,}") {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "‹隐藏›")
        }
        return out
    }

    /// host + path only, never the query.
    static func short(_ url: URL?) -> String {
        guard let url else { return "(无)" }
        return "\(url.host ?? "?")\(url.path)"
    }

    /// A one-line, redacted description of a response body for error messages and the log.
    static func brief(_ data: Data) -> String {
        if let obj = try? json(data) {
            var parts: [String] = []
            for k in ["code", "result", "desc", "description", "message", "msg"] {
                if let v = obj[k] { parts.append("\(k)=\(String(describing: v).prefix(60))") }
            }
            parts.append("字段: " + obj.keys.sorted().joined(separator: ","))
            return redact(parts.joined(separator: " "))
        }
        let text = String(decoding: data.prefix(400), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return redact(String(text.prefix(120)))
    }

    // MARK: HTTP

    /// One ephemeral session per sign-in: cookies live in memory only. Redirects are never followed
    /// automatically, so every hop's Set-Cookie and headers can be read.
    final class HTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private(set) var session: URLSession!
        let jar: HTTPCookieStorage
        let deviceID: String
        let log: Log

        init(log: Log = Log()) {
            self.log = log
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .always
            config.httpShouldSetCookies = true
            config.timeoutIntervalForRequest = 30
            jar = config.httpCookieStorage ?? HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "shentijiance.xiaomi.\(UUID().uuidString)")
            config.httpCookieStorage = jar
            deviceID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
            super.init()
            session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            for domain in [".xiaomi.com", ".mi.com"] {
                setCookie("sdkVersion", "accountsdk-18.8.15", domain: domain)
                setCookie("deviceId", deviceID, domain: domain)
            }
        }

        func setCookie(_ name: String, _ value: String, domain: String) {
            if let c = HTTPCookie(properties: [.domain: domain, .path: "/", .name: name, .value: value, .secure: "TRUE"]) {
                jar.setCookie(c)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (data, response) = try await session.data(for: request, delegate: self)
            guard let http = response as? HTTPURLResponse else {
                throw StageError(step: 0, title: "网络响应异常", detail: "")
            }
            // Store cookies ourselves too (some come on 30x hops).
            if let url = http.url, let fields = http.allHeaderFields as? [String: String] {
                for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) { jar.setCookie(c) }
            }
            return (data, http)
        }

        func request(_ url: URL, method: String = "GET", agent: String = XiaomiCloud.mihomeAgent,
                     form: [(String, String)]? = nil, cookieHeader: String? = nil, timeout: TimeInterval = 30) -> URLRequest {
            var r = URLRequest(url: url)
            r.httpMethod = method
            r.timeoutInterval = timeout
            r.setValue(agent, forHTTPHeaderField: "User-Agent")
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            if let form { r.httpBody = XiaomiCloud.formEncode(form).data(using: .utf8) }
            if let cookieHeader {
                r.httpShouldHandleCookies = false
                r.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            return r
        }

        func cookie(_ name: String) -> String? {
            jar.cookies?.last { $0.name == name && !$0.value.isEmpty }?.value
        }

        /// Copies web-view cookies (Xiaomi domains only) into this session's jar.
        func importCookies(_ cookies: [HTTPCookie]) {
            for c in cookies where c.domain.hasSuffix("xiaomi.com") || c.domain.hasSuffix("mi.com") { jar.setCookie(c) }
        }
    }

    // MARK: step 1+2 — password sign-in

    static func login(user: String, password: String, http: HTTP) async throws -> Login {
        let log = http.log
        log.add("[密码] 第1步 serviceLogin (sid=\(sid))")
        let url1 = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=\(sid)&_json=true")!
        let (d1, r1) = try await http.send(http.request(url1))
        log.add("[密码] serviceLogin HTTP \(r1.statusCode) \(brief(d1))")
        let first = (try? json(d1)) ?? [:]
        if let l = loginFrom(first, http: http) { return l }
        let hash = Insecure.MD5.hash(data: Data(password.utf8)).map { String(format: "%02X", $0) }.joined()
        let qs = (first["qs"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "%3Fsid%3D\(sid)%26_json%3Dtrue"
        let cb = (first["callback"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? callback
        let form: [(String, String)] = [
            ("sid", sid), ("hash", hash), ("callback", cb), ("qs", qs),
            ("user", user), ("_sign", str(first["_sign"])), ("_json", "true"),
        ]
        log.add("[密码] 第1步 serviceLoginAuth2")
        let (d2, r2) = try await http.send(http.request(URL(string: "https://account.xiaomi.com/pass/serviceLoginAuth2")!,
                                                         method: "POST", form: form))
        log.add("[密码] serviceLoginAuth2 HTTP \(r2.statusCode) \(brief(d2))")
        guard r2.statusCode == 200 else {
            throw StageError(step: 1, title: "登录小米账号失败", detail: "HTTP \(r2.statusCode) \(brief(d2))")
        }
        let auth = try json(d2)
        if let note = auth["notificationUrl"] as? String, !note.isEmpty,
           let u = URL(string: note.hasPrefix("http") ? note : "https://account.xiaomi.com\(note)") {
            log.add("[密码] 需要二次验证 → 打开 \(short(u))")
            throw Failure.needsVerification(u)
        }
        if let captcha = auth["captchaUrl"] as? String, !captcha.isEmpty {
            log.add("[密码] 需要图形验证码")
            throw Failure.needsCaptcha(URL(string: captcha.hasPrefix("http") ? captcha : "https://account.xiaomi.com\(captcha)"))
        }
        if let l = loginFrom(auth, http: http) { return l }
        // Signed in but no ssecurity in this answer: ask again with the passToken.
        if let pass = nonEmpty(auth["passToken"]) ?? http.cookie("passToken") {
            let uid = nonEmpty(auth["userId"]) ?? http.cookie("userId") ?? ""
            return try await loginWithPassToken(userID: uid, passToken: pass, http: http)
        }
        let code = str(auth["code"])
        throw Failure.wrongPassword(code == "70016" ? "账号或密码错误，code 70016" : "code \(code) \(str(auth["desc"]).prefix(40))")
    }

    /// Builds a Login from a serviceLogin-style JSON answer when it already carries the session.
    static func loginFrom(_ d: [String: Any], http: HTTP) -> Login? {
        guard let ssecurity = nonEmpty(d["ssecurity"]), ssecurity.count > 4,
              let location = nonEmpty(d["location"]) else { return nil }
        return Login(userID: nonEmpty(d["userId"]) ?? http.cookie("userId") ?? "",
                     cUserID: nonEmpty(d["cUserId"]) ?? http.cookie("cUserId") ?? "",
                     ssecurity: ssecurity, location: absURL(location), nonce: nonEmpty(d["nonce"]),
                     passToken: nonEmpty(d["passToken"]) ?? http.cookie("passToken"))
    }

    // MARK: step 2 — passToken → ssecurity + STS location

    /// Works with the passToken from any sign-in (web page, 2FA, QR, password).
    static func loginWithPassToken(userID: String, passToken: String, http: HTTP) async throws -> Login {
        let log = http.log
        var cookie = ["passToken=\(passToken)", "deviceId=\(http.deviceID)", "sdkVersion=accountsdk-18.8.15"]
        if !userID.isEmpty { cookie.insert("userId=\(userID)", at: 0) }
        if let c = http.cookie("cUserId") { cookie.append("cUserId=\(c)") }
        if let c = http.cookie("uLocale") { cookie.append("uLocale=\(c)") }
        let url = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=\(sid)&_json=true")!
        log.add("[第2步] serviceLogin + passToken (userId \(userID.isEmpty ? "无" : "有"))")
        let (data, response) = try await http.send(http.request(url, cookieHeader: cookie.joined(separator: "; ")))
        log.add("[第2步] HTTP \(response.statusCode) \(brief(data))")
        guard response.statusCode == 200 else {
            throw StageError(step: 2, title: "获取 ssecurity 失败", detail: "HTTP \(response.statusCode) \(brief(data))")
        }
        let d = (try? json(data)) ?? [:]
        func header(_ n: String) -> String? { response.value(forHTTPHeaderField: n) }
        // ssecurity can also come in the extension-pragma header.
        var dd = d
        if nonEmpty(dd["ssecurity"]) == nil, let ext = header("extension-pragma"),
           let obj = try? JSONSerialization.jsonObject(with: Data(ext.utf8)) as? [String: Any] {
            dd["ssecurity"] = obj["ssecurity"]
            log.add("[第2步] ssecurity 来自 extension-pragma 头")
        }
        if dd["cUserId"] == nil, let c = header("cUserId") { dd["cUserId"] = c }
        guard var login = loginFrom(dd, http: http) else {
            throw StageError(step: 2, title: "获取 ssecurity 失败",
                             detail: "HTTP \(response.statusCode) \(brief(data))（登录凭证可能已失效，请重新登录）")
        }
        if login.userID.isEmpty { login.userID = userID }
        if login.passToken == nil { login.passToken = passToken }
        log.add("[第2步] 成功：ssecurity ✓ location → \(short(URL(string: login.location))) nonce \(login.nonce == nil ? "无" : "有") cUserId \(login.cUserID.isEmpty ? "无" : "有")")
        return login
    }

    // MARK: QR long poll (needs a second device; kept as a secondary way)

    struct WebLogin {
        let qrImageURL: URL?
        let loginURL: URL
        let pollURL: URL
        let timeout: TimeInterval
    }

    static func startQRLogin(http: HTTP) async throws -> WebLogin {
        var c = URLComponents(string: "https://account.xiaomi.com/longPolling/loginUrl")!
        c.queryItems = [
            .init(name: "_qrsize", value: "480"),
            .init(name: "qs", value: "%3Fsid%3D\(sid)%26_json%3Dtrue"),
            .init(name: "callback", value: callback),
            .init(name: "_hasLogo", value: "false"),
            .init(name: "sid", value: sid),
            .init(name: "serviceParam", value: ""),
            .init(name: "_locale", value: "zh_CN"),
            .init(name: "_dc", value: String(Int(Date().timeIntervalSince1970 * 1000))),
        ]
        let (data, response) = try await http.send(http.request(c.url!))
        http.log.add("[二维码] loginUrl HTTP \(response.statusCode) \(brief(data))")
        guard response.statusCode == 200, let d = try? json(data),
              let lp = (d["lp"] as? String).flatMap(URL.init(string:)),
              let login = (d["loginUrl"] as? String).flatMap(URL.init(string:)) else {
            throw StageError(step: 1, title: "获取登录二维码失败", detail: "HTTP \(response.statusCode) \(brief(data))")
        }
        return WebLogin(qrImageURL: (d["qr"] as? String).flatMap(URL.init(string:)), loginURL: login, pollURL: lp,
                        timeout: (d["timeout"] as? Double) ?? 300)
    }

    static func waitForQRLogin(_ web: WebLogin, http: HTTP) async throws -> Login {
        let deadline = Date().addingTimeInterval(web.timeout)
        var rounds = 0
        while Date() < deadline {
            try Task.checkCancellation()
            rounds += 1
            do {
                let (data, response) = try await http.send(http.request(web.pollURL, timeout: 60))
                if response.statusCode == 200, let d = try? json(data) {
                    http.log.add("[二维码] 轮询返回 \(brief(data))")
                    if let l = loginFrom(d, http: http) { return l }
                    if let pass = nonEmpty(d["passToken"]) {
                        return try await loginWithPassToken(userID: nonEmpty(d["userId"]) ?? "", passToken: pass, http: http)
                    }
                } else if rounds % 5 == 1 {
                    http.log.add("[二维码] 轮询 HTTP \(response.statusCode)")
                }
            } catch let e as URLError where e.code == .timedOut {
                continue
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw Failure.timeout
    }

    // MARK: step 3 — STS → serviceToken

    static func clientSign(nonce: String, ssecurity: String) -> String {
        Data(Insecure.SHA1.hash(data: Data("nonce=\(nonce)&\(ssecurity)".utf8))).base64EncodedString()
    }

    static func serviceToken(_ login: Login, http: HTTP) async throws -> String {
        let log = http.log
        guard let base = URL(string: login.location) else {
            throw StageError(step: 3, title: "获取服务令牌失败", detail: "location 无效")
        }
        var nonce = login.nonce
        if nonce == nil {
            nonce = URLComponents(url: base, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "nonce" }?.value
        }
        var attempts: [(String, URL)] = []
        if let nonce, !login.location.contains("clientSign=") {
            let enc = clientSign(nonce: nonce, ssecurity: login.ssecurity)
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            let sep = login.location.contains("?") ? "&" : "?"
            if let u = URL(string: login.location + sep + "clientSign=" + enc + "&_userIdNeedEncrypt=true") {
                attempts.append(("签名", u))
            }
        }
        attempts.append(("直接", base))
        var last = ""
        for (label, start) in attempts {
            var url = start
            for hop in 0..<8 {
                let (data, r) = try await http.send(http.request(url))
                let token = tokenIn(r, http: http)
                let setNames = setCookieNames(r)
                log.add("[第3步] \(label) #\(hop) \(short(url)) HTTP \(r.statusCode) Set-Cookie[\(setNames)] 令牌 \(token == nil ? "无" : "有")")
                last = "HTTP \(r.statusCode) \(brief(data))"
                if let token { return token }
                guard (300..<400).contains(r.statusCode),
                      let loc = r.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: loc, relativeTo: url)?.absoluteURL else { break }
                url = next
            }
        }
        // Maybe the jar caught it on a host we did not read.
        if let t = http.jar.cookies?.first(where: { ($0.name == "serviceToken" || $0.name == "\(sid)_serviceToken") && !$0.value.isEmpty })?.value {
            log.add("[第3步] 从 Cookie 存储拿到令牌")
            return t
        }
        throw StageError(step: 3, title: "获取服务令牌（serviceToken）失败", detail: last)
    }

    static func setCookieNames(_ r: HTTPURLResponse) -> String {
        guard let url = r.url, let fields = r.allHeaderFields as? [String: String] else { return "" }
        return HTTPCookie.cookies(withResponseHeaderFields: fields, for: url).map(\.name).joined(separator: ",")
    }

    static func tokenIn(_ r: HTTPURLResponse, http: HTTP) -> String? {
        for (k, v) in r.allHeaderFields {
            guard let key = (k as? String)?.lowercased(), let value = v as? String, !value.isEmpty else { continue }
            if key == "\(sid)_servicetoken" || key == "servicetoken" { return value }
        }
        if let url = r.url, let fields = r.allHeaderFields as? [String: String] {
            for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            where (c.name == "serviceToken" || c.name == "\(sid)_serviceToken") && !c.value.isEmpty {
                return c.value
            }
        }
        return nil
    }

    // MARK: step 4 — device list

    /// China host first, then the regional shards. Two request styles each.
    static let hosts = ["hlth.io.mi.com", "sg.hlth.io.mi.com", "de.hlth.io.mi.com", "us.hlth.io.mi.com",
                        "ru.hlth.io.mi.com", "i2.hlth.io.mi.com", "in.hlth.io.mi.com"]

    enum Variant: String, CaseIterable { case form = "表单", query = "查询串" }

    static func devices(_ login: Login, token: String, http: HTTP) async throws -> [Device] {
        let log = http.log
        var answered = false
        var last = ""
        var noKeyDevices: [Device] = []
        for host in hosts {
            for variant in Variant.allCases {
                do {
                    let res = try await callHealth(host: host, variant: variant, login: login, token: token, http: http)
                    let code = str(res["code"])
                    let list = ((res["result"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
                    log.add("[第4步] \(host) \(variant.rawValue) code \(code) 设备 \(list.count) 个")
                    last = "\(host) code \(code) \(str(res["message"]).prefix(40))"
                    guard code == "0" else { continue }
                    answered = true
                    let found = parse(res, host: host)
                    if found.contains(where: { $0.key != nil }) { return found }
                    noKeyDevices += found
                    break  // this host answered; the other style gives the same list
                } catch {
                    let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    log.add("[第4步] \(host) \(variant.rawValue) 失败：\(msg)")
                    last = "\(host) \(msg)"
                    if (error as? URLError)?.code == .cannotFindHost { break }
                }
            }
        }
        if !noKeyDevices.isEmpty {
            throw StageError(step: 4, title: "找到手环但没有密钥",
                             detail: "设备 \(noKeyDevices.map { $0.model }.joined(separator: ","))，记录里没有 encrypt_key")
        }
        if answered {
            throw StageError(step: 4, title: "这个账号下没有手环",
                             detail: "请确认和小米运动健康里登录的是同一个账号，且手环已在小米运动健康里绑定。")
        }
        throw StageError(step: 4, title: "读取手环列表失败", detail: last)
    }

    static func callHealth(host: String, variant: Variant, login: Login, token: String, http: HTTP) async throws -> [String: Any] {
        let path = "/app/v1/source/get_source_list"
        let nonce = makeNonce()
        let signed = signedNonce(ssecurity: login.ssecurity, nonce: nonce)
        let data = #"{"page_size":50,"status":1}"#
        let params = encryptedParams(path: path, data: data, signed: signed, ssecurity: login.ssecurity, nonce: nonce)
        var r: URLRequest
        switch variant {
        case .form:
            let body = [("_nonce", nonce)] + params.filter { ["data", "rc4_hash__", "signature"].contains($0.0) }
            r = http.request(URL(string: "https://\(host)\(path)")!, method: "POST", agent: fitnessAgent, form: body)
            let id = login.cUserID.isEmpty ? "userId=\(login.userID)" : "cUserId=\(login.cUserID)"
            r.setValue(["serviceToken=\(token)", id, "PassportDeviceId=\(http.deviceID)", "locale=zh_CN"].joined(separator: "; "),
                       forHTTPHeaderField: "Cookie")
        case .query:
            var c = URLComponents(string: "https://\(host)\(path)")!
            c.percentEncodedQuery = formEncode(params)
            r = http.request(c.url!, method: "POST")
            r.setValue("ENCRYPT-RC4", forHTTPHeaderField: "MIOT-ENCRYPT-ALGORITHM")
            r.setValue(["userId=\(login.userID)", "cUserId=\(login.cUserID)", "yetAnotherServiceToken=\(token)",
                        "serviceToken=\(token)", "locale=zh_CN", "channel=MI_APP_STORE"].joined(separator: "; "),
                       forHTTPHeaderField: "Cookie")
        }
        r.httpShouldHandleCookies = false
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (body, response) = try await http.send(r)
        guard response.statusCode == 200 else {
            throw StageError(step: 4, title: "HTTP \(response.statusCode)", detail: brief(body))
        }
        var text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{"), let obj = try? json(body) { return obj }  // plain JSON (usually an error)
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 { text = String(text.dropFirst().dropLast()) }
        guard let raw = Data(base64Encoded: text), let key = Data(base64Encoded: signed) else {
            throw StageError(step: 4, title: "响应无法解密", detail: brief(body))
        }
        let plain = rc4(key: [UInt8](key), data: [UInt8](raw))
        guard let obj = try? JSONSerialization.jsonObject(with: Data(plain)) as? [String: Any] else {
            throw StageError(step: 4, title: "响应无法解密", detail: "签名或令牌可能不匹配")
        }
        return obj
    }

    static func parse(_ res: [String: Any], host: String) -> [Device] {
        let list = ((res["result"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        var out: [Device] = []
        for src in list {
            var detail = src["detail"] as? [String: Any] ?? [:]
            if let s = src["detail"] as? String, let d = s.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { detail = obj }
            let mac = (detail["mac"] as? String) ?? (src["mac"] as? String)
            var keys: [String] = []
            for field in ["encrypt_key", "encryptKey", "auth_key", "authKey", "token", "app_token"] {
                guard var k = (detail[field] as? String) ?? (src[field] as? String) else { continue }
                k = k.trimmingCharacters(in: .whitespaces).lowercased()
                if k.hasPrefix("0x") { k.removeFirst(2) }
                if k.count == 32, k.allSatisfy(\.isHexDigit), !keys.contains(k) { keys.append(k) }
            }
            let base = (name: str(src["name"]).trimmingCharacters(in: .whitespaces), model: str(src["model"]),
                        did: str(src["identifier"] ?? src["did"]))
            if keys.isEmpty {
                out.append(Device(host: host, name: base.name, model: base.model, did: base.did, mac: mac, key: nil))
            }
            for k in keys {
                out.append(Device(host: host, name: base.name, model: base.model, did: base.did, mac: mac, key: k))
            }
        }
        return out
    }

    // MARK: crypto (Xiaomi "ENCRYPT-RC4")

    static func makeNonce(now: Date = Date()) -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { bytes[i] = UInt8.random(in: 0...255) }
        let minutes = UInt32(now.timeIntervalSince1970 / 60)
        bytes[8] = UInt8(minutes >> 24 & 0xff)
        bytes[9] = UInt8(minutes >> 16 & 0xff)
        bytes[10] = UInt8(minutes >> 8 & 0xff)
        bytes[11] = UInt8(minutes & 0xff)
        return Data(bytes).base64EncodedString()
    }

    static func signedNonce(ssecurity: String, nonce: String) -> String {
        let a = Data(base64Encoded: ssecurity) ?? Data()
        let b = Data(base64Encoded: nonce) ?? Data()
        return Data(SHA256.hash(data: a + b)).base64EncodedString()
    }

    static func signature(path: String, signed: String, params: [(String, String)]) -> String {
        let parts = ["POST", path] + params.map { "\($0.0)=\($0.1)" } + [signed]
        return Data(Insecure.SHA1.hash(data: Data(parts.joined(separator: "&").utf8))).base64EncodedString()
    }

    static func encryptedParams(path: String, data: String, signed: String, ssecurity: String, nonce: String) -> [(String, String)] {
        let key = [UInt8](Data(base64Encoded: signed) ?? Data())
        var params: [(String, String)] = [("data", data)]
        params.append(("rc4_hash__", signature(path: path, signed: signed, params: params)))
        var encrypted = params.map { ($0.0, Data(rc4(key: key, data: [UInt8]($0.1.utf8))).base64EncodedString()) }
        encrypted.append(("signature", signature(path: path, signed: signed, params: encrypted)))
        encrypted.append(("ssecurity", ssecurity))
        encrypted.append(("_nonce", nonce))
        return encrypted
    }

    /// RC4 with the first 1024 keystream bytes dropped.
    static func rc4(key: [UInt8], data: [UInt8]) -> [UInt8] {
        guard !key.isEmpty else { return data }
        var s = [UInt8](0...255)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(s[i]) + Int(key[i % key.count])) & 0xff
            s.swapAt(i, j)
        }
        var i = 0
        j = 0
        var out = [UInt8](repeating: 0, count: data.count)
        for n in -1024..<data.count {
            i = (i + 1) & 0xff
            j = (j + Int(s[i])) & 0xff
            s.swapAt(i, j)
            if n >= 0 { out[n] = data[n] ^ s[(Int(s[i]) + Int(s[j])) & 0xff] }
        }
        return out
    }

    // MARK: helpers

    static func json(_ data: Data) throws -> [String: Any] {
        var text = String(decoding: data, as: UTF8.self)
        if let r = text.range(of: "&&&START&&&") { text.removeSubrange(text.startIndex..<r.upperBound) }
        guard let d = text.data(using: .utf8), let obj = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw StageError(step: 0, title: "无法解析小米服务器的响应", detail: "")
        }
        return obj
    }

    static func str(_ v: Any?) -> String {
        switch v {
        case let s as String: s
        case let n as NSNumber: n.stringValue
        default: ""
        }
    }

    static func nonEmpty(_ v: Any?) -> String? {
        let s = str(v)
        return s.isEmpty || s == "null" ? nil : s
    }

    static func absURL(_ s: String) -> String {
        s.hasPrefix("http") ? s : "https://account.xiaomi.com" + (s.hasPrefix("/") ? s : "/" + s)
    }

    static func formEncode(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&")
    }
}
