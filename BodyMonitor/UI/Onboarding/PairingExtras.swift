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

// QR scanner: see QRScanner.swift.

// Xiaomi account sign-in: see XiaomiLoginSheet.swift.
