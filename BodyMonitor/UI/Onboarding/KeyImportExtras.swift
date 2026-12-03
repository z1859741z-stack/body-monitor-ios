import Combine
import SwiftUI

/// 身体检测: a manifest.sqlite that arrives from outside (Files › 共享 › 身体检测, or 打开方式).
/// The keys wait here until the key step is on screen and merges them.
final class PendingKeyImport: ObservableObject {
    static let shared = PendingKeyImport()

    @Published var keys: [BandKey] = []
    @Published var error: String?

    /// Returns true when the URL looked like a file for us (so the caller can show the key step).
    @discardableResult
    func open(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        do {
            let found = try KeyLoader.load(from: url)
            keys = found
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        // Copies iOS made in Documents/Inbox are not needed once read.
        if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
        return true
    }
}

/// Paste the band's auth key by hand (32 hex characters), with an optional MAC.
struct ManualKeySheet: View {
    var prefillMAC: String?
    let onSave: (BandKey) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keyText = ""
    @State private var macText = ""
    @State private var nameText = "Xiaomi Smart Band 10"
    @State private var problem: String?

    private var hex: String? { BandKey.normaliseHex(keyText) }
    private var mac: String? {
        let t = macText.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : BandQR.normaliseMAC(t)
    }
    private var macInvalid: Bool { !macText.trimmingCharacters(in: .whitespaces).isEmpty && mac == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "手动输入密钥")
            ScrollView {
                VStack(alignment: .leading, spacing: FBSpace.m) {
                    Text("如果你已经有手环的 auth key（例如从其他工具或电脑上导出的 32 位十六进制字符串），粘贴到这里。密钥只存进本机钥匙串。")
                        .textStyle(.body)
                        .foregroundStyle(.textBody)
                        .fixedSize(horizontal: false, vertical: true)

                    SectionHeader(title: "密钥（必填）")
                    HStack(spacing: FBSpace.xs) {
                        TextField("32 位十六进制，例如 0a1b2c…", text: $keyText, axis: .vertical)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(1...3)
                        Button {
                            if let s = UIPasteboard.general.string { keyText = s }
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                        }
                        .accessibilityLabel("粘贴")
                    }
                    .padding(12)
                    .modifier(FBGlassCard(radius: 14))
                    Footnote(keyText.isEmpty ? "可以带空格、冒号或 0x 前缀，会自动去掉。"
                             : (hex == nil ? "还不对：去掉分隔符后需要正好 32 位 0-9 / a-f（现在 \(BandKey.normaliseHexCount(keyText)) 位）。" : "格式正确 ✓"))

                    SectionHeader(title: "MAC 地址（可选）")
                    TextField("AA:BB:CC:DD:EE:FF", text: $macText)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .padding(12)
                        .modifier(FBGlassCard(radius: 14))
                    Footnote(macInvalid ? "MAC 需要 12 位十六进制。" : "填上后能更快认出你的手环；不填也能连接。")

                    SectionHeader(title: "名称")
                    TextField("Xiaomi Smart Band 10", text: $nameText)
                        .padding(12)
                        .modifier(FBGlassCard(radius: 14))

                    if let problem {
                        Text(problem).textStyle(.body).foregroundStyle(.low)
                    }
                }
                .padding(.horizontal, FBSpace.gutter)
                .padding(.bottom, FBSpace.l)
            }
        }
        .fbPinnedPrimary("保存到钥匙串", isEnabled: hex != nil && !macInvalid) {
            guard let hex else { problem = "密钥格式不对。"; return }
            let name = nameText.trimmingCharacters(in: .whitespaces)
            onSave(BandKey(name: name.isEmpty ? "Xiaomi Smart Band 10" : name, mac: mac, hex: hex))
            dismiss()
        }
        .fbSheet(.form)
        .onAppear { if macText.isEmpty, let prefillMAC { macText = prefillMAC } }
    }
}

extension BandKey {
    /// How many hex digits are left after dropping separators (for the hint while typing).
    static func normaliseHexCount(_ text: String) -> Int {
        var t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("0x") { t.removeFirst(2) }
        return t.filter(\.isHexDigit).count
    }
}
