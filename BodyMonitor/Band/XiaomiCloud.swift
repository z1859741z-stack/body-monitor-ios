import CryptoKit
import Foundation

/// 身体检测 — UNOFFICIAL Xiaomi account sign-in that reads the band's auth key from the Mi Fitness
/// cloud. Not an Xiaomi API anyone documents; it can stop working whenever Xiaomi changes it.
///
/// How it works (interoperability facts, as community tools such as Xiaomi-cloud-tokens-extractor
/// (MIT), ha_miband (Apache-2.0) and huami-token (MIT) describe them; written fresh here):
/// 1. Sign in to account.xiaomi.com for the Mi Fitness service (sid `miothealth`): either with
///    the account and password (`serviceLogin` → `serviceLoginAuth2`), or on Xiaomi's own web page
///    (`longPolling/loginUrl`, then a long poll that returns once the user has signed in there).
/// 2. Follow the returned STS `location`; it sets the `serviceToken` cookie.
/// 3. POST `/app/v1/source/get_source_list` on hlth.io.mi.com (or a regional host) with RC4
///    "ENCRYPT-RC4" parameters; the decrypted answer lists the devices, each `detail` carrying
///    `mac` and the 16-byte key as 32 hex in `encrypt_key` (or `auth_key`).
///
/// Nothing is stored: the session lives only for the sign-in; only the keys end up in the keychain.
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

    enum Failure: LocalizedError {
        case http(Int)
        case badAnswer
        case wrongPassword
        case needsVerification(URL?)
        case needsCaptcha
        case noServiceToken
        case noDevices
        case timeout

        var errorDescription: String? {
            switch self {
            case .http(let code): "小米服务器返回 HTTP \(code)。"
            case .badAnswer: "无法理解小米服务器的响应。"
            case .wrongPassword: "账号或密码错误。"
            case .needsVerification: "小米要求二次验证。请改用「在小米网页登录」。"
            case .needsCaptcha: "小米要求输入验证码。请改用「在小米网页登录」。"
            case .noServiceToken: "登录成功，但没有拿到小米运动健康的服务令牌。"
            case .noDevices: "这个小米账号下没有找到手环。请确认它和小米运动健康里登录的是同一个账号（不要用 Google 等第三方登录）。"
            case .timeout: "登录超时。"
            }
        }
    }

    struct Login {
        let userID: String
        let cUserID: String
        let ssecurity: String
        let location: String
        let nonce: String?
    }

    static let sid = "miothealth"
    static let callback = "https://sts-hlth.io.mi.com/healthapp/sts"
    static let regions = ["", "cn", "sg", "de", "us", "i2", "ru", "in", "tw"]

    // MARK: HTTP

    /// One ephemeral session per sign-in: cookies kept in memory only.
    final class HTTP {
        let session: URLSession
        let cookies = HTTPCookieStorage()
        let deviceID = "an_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()

        init() {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = cookies
            config.httpCookieAcceptPolicy = .always
            config.timeoutIntervalForRequest = 30
            session = URLSession(configuration: config)
            for (name, value) in [("sdkVersion", "accountsdk-18.8.15"), ("deviceId", deviceID)] {
                if let c = HTTPCookie(properties: [.domain: ".xiaomi.com", .path: "/", .name: name, .value: value]) {
                    cookies.setCookie(c)
                }
            }
        }

        func get(_ url: URL, agent: String? = nil, timeout: TimeInterval = 30) async throws -> (Data, HTTPURLResponse) {
            var r = URLRequest(url: url)
            r.timeoutInterval = timeout
            r.setValue(agent ?? HTTP.agent, forHTTPHeaderField: "User-Agent")
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.data(for: r)
            guard let http = response as? HTTPURLResponse else { throw Failure.badAnswer }
            return (data, http)
        }

        func post(_ url: URL, form: [(String, String)], headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.setValue(HTTP.agent, forHTTPHeaderField: "User-Agent")
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
            r.httpBody = XiaomiCloud.formEncode(form).data(using: .utf8)
            let (data, response) = try await session.data(for: r)
            guard let http = response as? HTTPURLResponse else { throw Failure.badAnswer }
            return (data, http)
        }

        func cookie(_ name: String) -> String? {
            cookies.cookies?.first { $0.name == name && !$0.value.isEmpty }?.value
        }

        static let agent: String = {
            let lower = String((0..<18).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
            let upper = String((0..<13).map { _ in "ABCDE".randomElement()! })
            return "\(lower)-\(upper) APP/com.xiaomi.mihome APPV/10.5.201"
        }()
    }

    // MARK: sign-in with password

    static func login(user: String, password: String, http: HTTP) async throws -> Login {
        let q = "%3Fsid%3D\(sid)%26_json%3Dtrue"
        let (d1, _) = try await http.get(URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=\(sid)&_json=true")!)
        let first = try json(d1)
        // Already signed in (should not happen with an ephemeral session).
        if let ssecurity = first["ssecurity"] as? String, let location = first["location"] as? String, !location.isEmpty {
            return Login(userID: str(first["userId"]), cUserID: str(first["cUserId"]), ssecurity: ssecurity,
                         location: location, nonce: first["nonce"].map { str($0) })
        }
        let hash = Insecure.MD5.hash(data: Data(password.utf8)).map { String(format: "%02X", $0) }.joined()
        let form: [(String, String)] = [
            ("sid", sid), ("hash", hash), ("callback", callback), ("qs", q),
            ("user", user), ("_sign", str(first["_sign"])), ("_json", "true"),
        ]
        let (d2, r2) = try await http.post(URL(string: "https://account.xiaomi.com/pass/serviceLoginAuth2")!, form: form)
        guard r2.statusCode == 200 else { throw Failure.http(r2.statusCode) }
        let auth = try json(d2)
        if let captcha = auth["captchaUrl"] as? String, !captcha.isEmpty { throw Failure.needsCaptcha }
        if let note = auth["notificationUrl"] as? String, !note.isEmpty {
            throw Failure.needsVerification(URL(string: note.hasPrefix("http") ? note : "https://account.xiaomi.com\(note)"))
        }
        guard let ssecurity = auth["ssecurity"] as? String, !ssecurity.isEmpty,
              let location = auth["location"] as? String, !location.isEmpty else {
            throw Failure.wrongPassword
        }
        return Login(userID: str(auth["userId"]), cUserID: str(auth["cUserId"]), ssecurity: ssecurity,
                     location: location, nonce: auth["nonce"].map { str($0) })
    }

    // MARK: sign-in on Xiaomi's page (QR / web)

    struct WebLogin {
        /// What the QR code encodes; scanned by a phone signed in to Xiaomi, or opened in a browser.
        let qrImageURL: URL?
        let loginURL: URL
        let pollURL: URL
        let timeout: TimeInterval
    }

    static func startWebLogin(http: HTTP) async throws -> WebLogin {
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
        let (data, response) = try await http.get(c.url!)
        guard response.statusCode == 200 else { throw Failure.http(response.statusCode) }
        let d = try json(data)
        guard let lp = (d["lp"] as? String).flatMap(URL.init(string:)),
              let login = (d["loginUrl"] as? String).flatMap(URL.init(string:)) else { throw Failure.badAnswer }
        return WebLogin(qrImageURL: (d["qr"] as? String).flatMap(URL.init(string:)), loginURL: login, pollURL: lp,
                        timeout: (d["timeout"] as? Double) ?? 300)
    }

    /// Long-polls until the user has signed in on Xiaomi's page.
    static func waitForWebLogin(_ web: WebLogin, http: HTTP) async throws -> Login {
        let deadline = Date().addingTimeInterval(web.timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            do {
                let (data, response) = try await http.get(web.pollURL, timeout: 60)
                if response.statusCode == 200, let d = try? json(data),
                   let ssecurity = d["ssecurity"] as? String, let location = d["location"] as? String {
                    return Login(userID: str(d["userId"]), cUserID: str(d["cUserId"]), ssecurity: ssecurity,
                                 location: location, nonce: d["nonce"].map { str($0) })
                }
            } catch let e as URLError where e.code == .timedOut {
                continue
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw Failure.timeout
    }

    // MARK: service token and device list

    static func serviceToken(_ login: Login, http: HTTP) async throws -> String {
        _ = try? await http.get(URL(string: login.location)!)
        if let t = http.cookie("serviceToken") { return t }
        if let nonce = login.nonce {
            let sign = Data(Insecure.SHA1.hash(data: Data("nonce=\(nonce)&\(login.ssecurity)".utf8))).base64EncodedString()
            let sep = login.location.contains("?") ? "&" : "?"
            let enc = sign.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? sign
            if let url = URL(string: login.location + sep + "clientSign=" + enc) {
                _ = try? await http.get(url)
                if let t = http.cookie("serviceToken") { return t }
            }
        }
        throw Failure.noServiceToken
    }

    /// Every Mi Fitness device on the account with its key. Tries the base host, then regions.
    static func devices(_ login: Login, token: String, http: HTTP) async throws -> [Device] {
        var answered = false
        for region in regions {
            let host = region.isEmpty || region == "cn" ? "hlth.io.mi.com" : "\(region).hlth.io.mi.com"
            if region == "cn" { continue }  // same host as ""
            guard let res = try? await callHealth(host: host, login: login, token: token, http: http),
                  (res["code"] as? Int) == 0 else { continue }
            answered = true
            let found = parse(res, host: host)
            if !found.isEmpty { return found }
        }
        if answered { throw Failure.noDevices }
        throw Failure.badAnswer
    }

    static func callHealth(host: String, login: Login, token: String, http: HTTP) async throws -> [String: Any] {
        let path = "/app/v1/source/get_source_list"
        let nonce = makeNonce()
        let signed = signedNonce(ssecurity: login.ssecurity, nonce: nonce)
        let data = #"{"page_size":50,"status":1}"#
        let params = encryptedParams(path: path, data: data, signed: signed, ssecurity: login.ssecurity, nonce: nonce)
        var c = URLComponents(string: "https://\(host)\(path)")!
        c.percentEncodedQuery = formEncode(params)
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue(HTTP.agent, forHTTPHeaderField: "User-Agent")
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        r.setValue("ENCRYPT-RC4", forHTTPHeaderField: "MIOT-ENCRYPT-ALGORITHM")
        r.setValue(["userId=\(login.userID)", "cUserId=\(login.cUserID)", "yetAnotherServiceToken=\(token)",
                    "serviceToken=\(token)", "locale=zh_CN", "channel=MI_APP_STORE"].joined(separator: "; "),
                   forHTTPHeaderField: "Cookie")
        r.httpShouldHandleCookies = false
        let (body, response) = try await http.session.data(for: r)
        guard let code = (response as? HTTPURLResponse)?.statusCode, code == 200 else { throw Failure.badAnswer }
        var text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 { text = String(text.dropFirst().dropLast()) }
        guard let raw = Data(base64Encoded: text), let key = Data(base64Encoded: signed) else { throw Failure.badAnswer }
        let plain = rc4(key: [UInt8](key), data: [UInt8](raw))
        guard let obj = try JSONSerialization.jsonObject(with: Data(plain)) as? [String: Any] else { throw Failure.badAnswer }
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
            for field in ["encrypt_key", "encryptKey", "auth_key", "authKey", "token"] {
                guard var k = detail[field] as? String else { continue }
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
            throw Failure.badAnswer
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

    static func formEncode(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&")
    }
}
