import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// First run, three steps: what Freeband is (with the one warning that matters), the band's key,
/// connect. Progress is three hairline segments, read as "Step 1 of 3".
struct OnboardingView: View {
    @AppStorage("onboarded") private var onboarded = false
    @EnvironmentObject private var session: AppSession
    @State private var step = 1
    @State private var added: [Band] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ProgressSegments(step: step, total: 3)
                .padding(.horizontal, FBSpace.gutter)
                .padding(.top, FBSpace.s)
            Group {
                switch step {
                case 1: WelcomeStep(next: { step = 2 }, demo: { session.setDemo(true) })
                case 2: KeyImportStep { bands in added = bands; step = 3 }
                default: ConnectStep(bands: added) { onboarded = true }
                }
            }
            .transition(.fbFade)
        }
        .animation(FBMotion.standard, value: step)
        // A manifest.sqlite shared or opened into the app jumps straight to the key step.
        .onReceive(PendingKeyImport.shared.$keys) { keys in
            if !keys.isEmpty, step == 1 { step = 2 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { FBAmbientBackground() }
    }
}

struct ProgressSegments: View {
    let step: Int
    let total: Int

    var body: some View {
        HStack(spacing: FBSpace.xs) {
            ForEach(1...total, id: \.self) { i in
                Rectangle()
                    .fill(i <= step ? Color.textPrimary : Color.hairlineStrong)
                    .frame(height: 2)
            }
        }
        .frame(height: FBSpace.m)
        .fbStateAnimation(step)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Step \(step) of \(total)"))
    }
}

private struct StepTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .textStyle(.title)
            .foregroundStyle(.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct WelcomeStep: View {
    let next: () -> Void
    let demo: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FBSpace.m) {
                BandRender(model: .band10Pro, state: .init(time: Date(), battery: nil),
                           height: dynamicTypeSize.isAccessibilitySize ? 120 : 200)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FBSpace.m)
                    .accessibilityHidden(true)
                StepTitle(text: String(localized: "Your band, only yours."))
                Text("Freeband talks to your Xiaomi band or watch directly. No account: your data stays on this phone and only leaves it if you turn that on.")
                    .textStyle(.body)
                    .foregroundStyle(.textBody)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Keep Mi Fitness. Freeband reads the band's key from it, and the band still needs it for updates now and then.")
                    .textStyle(.body)
                    .foregroundStyle(.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Card {
                    HStack(alignment: .firstTextBaseline, spacing: FBSpace.s) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.low)
                            .accessibilityHidden(true)
                        Text("Don't reset the band or remove it from Mi Fitness. Its key would change and Freeband couldn't connect.")
                            .textStyle(.body)
                            .foregroundStyle(.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                VStack(alignment: .leading, spacing: FBSpace.xxs) {
                    Button(String(localized: "Try with demo data"), action: demo)
                        .buttonStyle(.fbTertiary)
                    Text("No band at hand? See every screen with 30 days of made-up data. Your real data isn't touched.")
                        .textStyle(.subhead)
                        .foregroundStyle(.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, FBSpace.gutter)
            .padding(.bottom, FBSpace.m)
        }
        .fbPinnedPrimary(String(localized: "Get started"), background: .canvas, action: next)
    }
}

/// Onboarding step 2: pick the Mi Fitness folder, read the keys on the phone, choose bands.
struct KeyImportStep: View {
    var title = String(localized: "Get your band's key")
    let done: ([Band]) -> Void

    @EnvironmentObject private var model: AppModel
    @State private var picking = false
    @State private var found: [BandKey] = []
    @State private var chosen: Set<String> = []
    @State private var error: String?
    @State private var scanning = false
    @State private var signingIn = false
    @State private var scanned: BandQR?
    @State private var pickingFile = false
    @State private var typingKey = false
    @ObservedObject private var pending = PendingKeyImport.shared

    /// File mode: anything that holds data, never folders, so manifest.sqlite can be tapped directly.
    private static let fileTypes: [UTType] = {
        var types: [UTType] = [.data, .database]
        if let sqlite = UTType(filenameExtension: "sqlite") { types.append(sqlite) }
        types.append(.item)
        return types
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FBSpace.m) {
                StepTitle(text: title)
                    .padding(.top, FBSpace.m)
                Text("The band only talks to an app that knows its key. Mi Fitness keeps it in its folder on this phone; Freeband reads it from there and stores it only in this phone's keychain.")
                    .textStyle(.body)
                    .foregroundStyle(.textBody)
                    .fixedSize(horizontal: false, vertical: true)

                if found.isEmpty {
                    SectionHeader(title: "方式一：选择文件夹（推荐）")
                    VStack(alignment: .leading, spacing: FBSpace.s) {
                        instruction(1, "点下方「选择文件夹」。")
                        instruction(2, "浏览 › 我的 iPhone › 小米运动健康。")
                        instruction(3, "点一下「小米运动健康」进入这个文件夹，然后点右上角的「打开」。")
                    }
                    Footnote("选文件夹时，里面的文件显示成灰色、点不了，这是正常的：只要进到文件夹里点「打开」就行。")
                    SectionHeader(title: "方式二：直接选文件")
                    Text("点「选择文件」，进入 小米运动健康 › …› VirtualDevice_registerList，直接点 manifest.sqlite。")
                        .textStyle(.body)
                        .foregroundStyle(.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("选择文件（manifest.sqlite）") { pickingFile = true }
                        .buttonStyle(.fbSecondary(fullWidth: true))
                    Footnote("也可以在「文件」App 里长按 manifest.sqlite › 共享 › 身体检测。")
                } else {
                    Text(BandKey.groupedByBand(found).count == 1 ? String(localized: "Found this band:")
                                                                 : String(localized: "Found these bands. Choose the ones to add:"))
                        .textStyle(.body)
                        .foregroundStyle(.textSecondary)
                    ListCard {
                        let groups = BandKey.groupedByBand(found)
                        ForEach(Array(groups.enumerated()), id: \.offset) { i, group in
                            bandRow(group, last: i == groups.count - 1)
                        }
                    }
                }

                if let error {
                    Card {
                        VStack(alignment: .leading, spacing: FBSpace.xs) {
                            Label {
                                Text(error).fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.low)
                            }
                            .textStyle(.body)
                            .foregroundStyle(.textPrimary)
                            Text("If the Mi Fitness folder isn't there, open Mi Fitness once and let the band sync.")
                                .textStyle(.subhead)
                                .foregroundStyle(.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if !found.isEmpty {
                    HStack(spacing: FBSpace.s) {
                        Button("再选一个文件夹") { picking = true }
                            .buttonStyle(.fbTertiary)
                        Button("再选一个文件") { pickingFile = true }
                            .buttonStyle(.fbTertiary)
                    }
                }

                // 身体检测: QR scan and Xiaomi account sign-in.
                SectionHeader(title: "其他方式")
                ListCard {
                    Button { scanning = true } label: {
                        ListRow(title: "扫描手环二维码",
                                subtitle: scanned.map(scanSummary) ?? "识别手环（MAC/型号），自动选中对应的密钥",
                                systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.fbRow)
                    Button { typingKey = true } label: {
                        ListRow(title: "手动输入密钥",
                                subtitle: "粘贴 32 位十六进制的 auth key（可附 MAC）",
                                systemImage: "key")
                    }
                    .buttonStyle(.fbRow)
                    Button { signingIn = true } label: {
                        ListRow(title: "小米账号登录（非官方）",
                                subtitle: "从小米运动健康云端读取手环密钥",
                                systemImage: "person.badge.key", showsDivider: false)
                    }
                    .buttonStyle(.fbRow)
                }
            }
            .padding(.horizontal, FBSpace.gutter)
            .padding(.bottom, FBSpace.m)
        }
        .fbPinnedPrimary(found.isEmpty ? "选择文件夹" : String(localized: "Continue"),
                         isEnabled: found.isEmpty || !chosen.isEmpty, background: .canvas) {
            if found.isEmpty {
                picking = true
            } else {
                done(model.add(keys: found.filter { chosen.contains($0.hex) }))
            }
        }
        .sheet(isPresented: $scanning) {
            QRScanSheet { qr in
                scanned = qr
                applyScan()
            }
        }
        .sheet(isPresented: $signingIn) {
            XiaomiLoginSheet { keys in
                merge(keys)
            }
        }
        .sheet(isPresented: $typingKey) {
            ManualKeySheet(prefillMAC: scanned?.mac) { key in
                done(model.add(keys: [key]))
            }
        }
        // Folder mode only: in this mode iOS greys out files, the user opens the folder and taps 打开.
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            importPicked(result)
        }
        // A second importer on another view: SwiftUI keeps only one importer per view.
        .background {
            Color.clear
                .fileImporter(isPresented: $pickingFile, allowedContentTypes: Self.fileTypes) { result in
                    importPicked(result)
                }
        }
        .onReceive(pending.$keys) { keys in
            guard !keys.isEmpty else { return }
            merge(keys)
            error = nil
            pending.keys = []
        }
        .onReceive(pending.$error) { message in
            guard let message else { return }
            error = message
            pending.error = nil
        }
    }

    private func importPicked(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                merge(try KeyLoader.load(from: url))
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        case .failure(let failure):
            error = failure.localizedDescription
        }
    }

    private func merge(_ keys: [BandKey]) {
        withAnimation(FBMotion.standard) {
            for k in keys where !found.contains(where: { $0.hex == k.hex }) { found.append(k) }
            chosen = Set(found.map(\.hex))
            applyScan()
        }
    }

    /// A scanned band narrows the choice to the keys with its MAC; its MAC fills keys without one.
    private func applyScan() {
        guard let qr = scanned, let suffix = qr.macSuffix else { return }
        let matching = found.filter { $0.macSuffix == suffix }
        if !matching.isEmpty {
            chosen = Set(matching.map(\.hex))
        } else if found.count == 1 || found.allSatisfy({ $0.mac == nil }) {
            found = found.map { $0.mac == nil ? BandKey(name: $0.name, mac: qr.mac, hex: $0.hex) : $0 }
        }
    }

    private func scanSummary(_ qr: BandQR) -> String {
        if let mac = qr.mac { return "已识别手环 ··\(qr.macSuffix ?? mac)" + (qr.model.map { " · \($0)" } ?? "") }
        return "二维码里没有找到 MAC：\(qr.raw.prefix(40))"
    }

    private func bandRow(_ group: [BandKey], last: Bool) -> some View {
        let lead = group[0]
        let picked = group.allSatisfy { chosen.contains($0.hex) }
        return Button {
            for key in group { if picked { chosen.remove(key.hex) } else { chosen.insert(key.hex) } }
        } label: {
            HStack(spacing: FBSpace.s) {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(picked ? Color.action : Color.textSecondary)
                    .accessibilityHidden(true)
                ListRow(title: Band.displayName(name: BandKey.bestName(group), mac: lead.mac),
                        subtitle: group.count == 1 ? String(localized: "Key \(lead.masked)")
                                                   : String(localized: "\(group.count) keys found; Freeband picks the one that works"),
                        accessory: .none, showsDivider: false)
            }
            .padding(.leading, FBSpace.s)
            .overlay(alignment: .bottom) {
                if !last { Rectangle().fill(.hairline).frame(height: FBStroke.hairline).padding(.leading, FBSpace.s) }
            }
        }
        .buttonStyle(.fbRow)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private func instruction(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FBSpace.s) {
            Text(verbatim: "\(number)")
                .textStyle(.figureS)
                .foregroundStyle(.textSecondary)
                .frame(minWidth: 16, alignment: .leading)
            Text(text)
                .textStyle(.body)
                .foregroundStyle(.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Adding a band or reading a key again, from Settings: the key step in a form sheet.
struct KeyImportSheet: View {
    var title = String(localized: "Add band")
    let done: ([Band]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: title)
            KeyImportStep(title: String(localized: "Get your band's key"), done: done)
        }
        .fbSheet(.form)
    }
}

private struct ConnectStep: View {
    let bands: [Band]
    let finish: () -> Void

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var link: BandLink
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var tried = false

    private var band: Band? { bands.first }
    private var succeeded: Bool { tried && link.phase == .done && link.bandID == band?.id }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FBSpace.m) {
                BandRender(model: band.map(BandPresentation.model) ?? .band10Pro,
                           state: .init(time: Date(), battery: succeeded ? link.battery : nil),
                           height: dynamicTypeSize.isAccessibilitySize ? 120 : 200)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FBSpace.m)
                    .accessibilityHidden(true)
                StepTitle(text: succeeded ? String(localized: "Connected") : String(localized: "Connect"))
                if succeeded {
                    Text(summary)
                        .textStyle(.headline)
                        .foregroundStyle(.textPrimary)
                    if bands.count > 1 {
                        Text("The other bands connect on their first sync.")
                            .textStyle(.body)
                            .foregroundStyle(.textSecondary)
                    }
                } else {
                    Text("Close Mi Fitness from the app switcher and keep \(band?.shortName ?? String(localized: "the band")) on your wrist, close to the phone.")
                        .textStyle(.body)
                        .foregroundStyle(.textBody)
                        .fixedSize(horizontal: false, vertical: true)
                    if let band, tried || link.phase.isBusy {
                        StatusLine(name: band.shortName, battery: nil, state: BandPresentation.statusState(link, band), lastSync: nil)
                    }
                }
            }
            .padding(.horizontal, FBSpace.gutter)
            .padding(.bottom, FBSpace.m)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: FBSpace.xs) {
                if succeeded {
                    Button(String(localized: "Start"), action: finish).buttonStyle(.fbPrimary)
                } else {
                    Button(tried ? String(localized: "Try again") : String(localized: "Connect")) {
                        guard let band else { return }
                        tried = true
                        model.start(band, .check)
                    }
                    .buttonStyle(.fbPrimary)
                    .disabled(link.phase.isBusy || band == nil)
                    Button(String(localized: "Skip for now"), action: finish)
                        .buttonStyle(.fbTertiary(fullWidth: true))
                }
            }
            .padding(.horizontal, FBSpace.gutter)
            .padding(.vertical, FBSpace.xs)
            .background(.canvas)
        }
    }

    private var summary: String {
        var parts: [String] = []
        if let battery = link.battery { parts.append(String(localized: "Battery \(FBFormat.percent(Double(battery) / 100))")) }
        if let stats = link.stats { parts.append(String(localized: "\(FBFormat.number(Int(stats.steps))) steps today")) }
        return parts.isEmpty ? String(localized: "The band answered.") : parts.joined(separator: " · ")
    }
}
