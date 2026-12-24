import SwiftUI

/// 添加音乐平台账号: the only place to sign in (设置 → 登录账号, the 登录 row of
/// 推荐, 音乐库 …). A pill row picks the platform; below it the platform's
/// sign-in methods (扫码 / 短信验证码 / 网页登录), like the original.
@MainActor
struct AddAccountSheet: View {
    var initialSourceID: String? = nil
    /// Presenter level for plugin web pages (1 from the root, 2 from 设置).
    var level = 2
    @Environment(\.dismiss) private var dismiss
    @State private var plugins = PluginManager.shared
    @State private var selected: String?

    private var platforms: [PlatformSource] { plugins.platformSources.filter { $0.canLogin && $0.mode != .disabled } }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text("添加音乐平台账号")
                    .font(.title3.weight(.semibold))
                    .padding(.top, 56)
                if platforms.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text("没有可登录的平台")
                            .font(.headline)
                        Text("先在 设置 → 插件 安装并启用支持登录的平台插件。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        cancelButton
                    }
                    .padding(.top, 30)
                } else {
                    platformPicker
                    if let id = selected ?? platforms.first?.id {
                        LoginView(sourceID: id, onFinished: { dismiss() }, onCancel: { dismiss() })
                            .id(id)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 30)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(LoginStyle.background)
        .onAppear {
            if selected == nil {
                selected = platforms.first { $0.id == initialSourceID }?.id ?? platforms.first?.id
            }
        }
        .pluginUIPresenter(level: level)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
        #if os(iOS)
        .presentationDragIndicator(.hidden)
        #endif
    }

    private var platformPicker: some View {
        HStack(spacing: 8) {
            ForEach(platforms) { source in
                let isOn = (selected ?? platforms.first?.id) == source.id
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { selected = source.id }
                } label: {
                    VStack(spacing: 6) {
                        SourceMarkView(source: source, size: 24, color: isOn ? Color.accentColor : Color.secondary)
                        Text(AccountCardRules.shortName(source.name))
                            .font(.caption)
                            .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isOn ? Color.accentColor.opacity(0.12) : Color.clear)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }

    private var cancelButton: some View {
        Button("取消") { dismiss() }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
    }
}

/// Sign-in for one platform: QR code, SMS code or the platform's web page,
/// whichever the plugin implements.
@MainActor
struct LoginView: View {
    enum Method: String, CaseIterable, Identifiable {
        case qr, sms, web
        var id: String { rawValue }
        var title: String {
            switch self {
            case .qr: return "扫码"
            case .sms: return "短信验证码"
            case .web: return "网页登录"
            }
        }
    }

    let sourceID: String
    var onFinished: () -> Void = {}
    var onCancel: () -> Void = {}

    @State private var method: Method = .qr
    @State private var qrImage: Image?
    @State private var qrPrompt = ""
    @State private var qrStatus = ""
    @State private var qrKey: String?
    @State private var qrChannel: String?
    @State private var pollTask: Task<Void, Never>?
    @State private var phone = ""
    @State private var code = ""
    @State private var countryCode = "86"
    @State private var resendRemaining = 0
    @State private var working = false
    @State private var errorText: String?
    @State private var plugins = PluginManager.shared

    private var client: PluginSourceClient? { plugins.client(for: sourceID) }
    private var source: PlatformSource? { plugins.platform(sourceID) }

    private var methods: [Method] {
        guard let client else { return [] }
        var list: [Method] = []
        if client.supportsQR { list.append(.qr) }
        if client.supportsSMS { list.append(.sms) }
        if client.supportsWebLogin { list.append(.web) }
        return list
    }

    var body: some View {
        VStack(spacing: 16) {
            if methods.count > 1 {
                Picker("登录方式", selection: $method) {
                    ForEach(methods) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if methods.isEmpty {
                Text(client == nil ? "平台插件没有运行，请稍后再试。" : "这个平台的插件不支持登录。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 20)
                cancelButton
            } else {
                switch method {
                case .qr: qrSection
                case .sms: smsSection
                case .web: webSection
                }
            }
            if let errorText {
                Text(errorText)
                    .foregroundStyle(.red)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            if !methods.contains(method), let first = methods.first { method = first }
            if method == .qr { startQR() }
        }
        .onChange(of: method) { _, newValue in
            errorText = nil
            if newValue == .qr { startQR() } else { stopQR(cancel: true) }
            if newValue != .qr, let client { Task { await client.cancelLogin() } }
        }
        .onDisappear {
            stopQR(cancel: true)
            if let client { Task { await client.cancelLogin() } }
        }
    }

    private var cancelButton: some View {
        Button("取消") { onCancel() }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(.top, 2)
    }

    // MARK: QR

    @ViewBuilder
    private var qrSection: some View {
        let channels = client?.qrChannels ?? []
        if channels.count > 1 {
            Picker("扫码渠道", selection: Binding(get: { qrChannel ?? channels.first?["id"]?.stringValue ?? "" },
                                             set: { qrChannel = $0; startQR() })) {
                ForEach(channels.indices, id: \.self) { i in
                    Text(channels[i]["name"]?.stringValue ?? "").tag(channels[i]["id"]?.stringValue ?? "")
                }
            }
            .pickerStyle(.menu)
        }
        VStack(spacing: 14) {
            if !qrPrompt.isEmpty {
                Text(qrPrompt)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.white)
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
                if let qrImage {
                    qrImage.resizable().scaledToFit().padding(16)
                } else {
                    ProgressView()
                }
            }
            .frame(width: 210, height: 210)
            .padding(.vertical, 4)
            Text(qrStatus.isEmpty ? "正在获取二维码…" : qrStatus)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("刷新二维码") { startQR() }
                .font(.subheadline)
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            cancelButton
        }
        .padding(.top, 4)
    }

    private func startQR() {
        stopQR(cancel: true)
        guard let client, client.supportsQR else { return }
        qrImage = nil
        qrStatus = ""
        errorText = nil
        let channel = qrChannel ?? client.qrChannels.first?["id"]?.stringValue
        pollTask = Task {
            do {
                let qr = try await client.createQr(channel: channel)
                guard !Task.isCancelled else { return }
                let key = qr["key"]?.stringValue ?? ""
                qrKey = key
                if let b64 = qr["imageBase64"]?.nonEmptyString { qrImage = QRCode.image(base64: b64) }
                else if let url = qr["url"]?.nonEmptyString { qrImage = QRCode.image(for: url) }
                let channelPrompt = client.qrChannels.first { $0["id"]?.stringValue == channel }?["prompt"]?.stringValue
                qrPrompt = qr["prompt"]?.stringValue ?? channelPrompt ?? "使用\(source?.name ?? "") App 扫码登录"
                qrStatus = "等待扫码"
                var failures = 0
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    do {
                        let state = try await client.checkLogin(key)
                        failures = 0
                        switch state["status"]?.stringValue ?? "" {
                        case "waiting": qrStatus = "等待扫码"
                        case "scanned": qrStatus = state["message"]?.stringValue ?? "已扫码，请在手机上确认"
                        case "expired":
                            qrStatus = "二维码已过期"
                            qrImage = nil
                            return
                        case "error":
                            errorText = state["message"]?.stringValue ?? "登录失败"
                            return
                        case "confirmed":
                            qrStatus = "正在登录…"
                            let creds = state["credentials"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
                            try await finish(creds, nickname: state["nickname"]?.stringValue)
                            return
                        default: break
                        }
                    } catch {
                        failures += 1
                        if failures >= 15 { errorText = error.localizedDescription; return }
                    }
                }
            } catch {
                if !Task.isCancelled, (error as? PluginError)?.code != "cancelled" { errorText = error.localizedDescription }
            }
        }
    }

    private func stopQR(cancel: Bool) {
        pollTask?.cancel()
        pollTask = nil
        if cancel, let key = qrKey, let client {
            qrKey = nil
            Task { await client.cancelQr(key) }
        }
    }

    // MARK: SMS

    @ViewBuilder
    private var smsSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("+\(countryCode)").foregroundStyle(.secondary)
                TextField("手机号", text: $phone)
                    #if os(iOS)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    #endif
            }
            .loginField()
            HStack(spacing: 10) {
                TextField("验证码", text: $code)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    #endif
                Button(resendRemaining > 0 ? "\(resendRemaining) 秒" : "获取验证码") { sendCode() }
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
                    .disabled(resendRemaining > 0 || working || phone.filter(\.isNumber).count < 5)
                    .opacity(resendRemaining > 0 || phone.filter(\.isNumber).count < 5 ? 0.5 : 1)
            }
            .loginField()
            Button { smsLogin() } label: {
                LoginCapsuleLabel(title: "登录", working: working)
            }
            .buttonStyle(.plain)
            .disabled(working || code.isEmpty || phone.isEmpty)
            .opacity(code.isEmpty || phone.isEmpty ? 0.55 : 1)
            .padding(.top, 4)
            cancelButton
        }
        .padding(.top, 8)
    }

    private func sendCode() {
        guard let client else { return }
        working = true
        errorText = nil
        Task {
            defer { working = false }
            do {
                let result = try await client.sendSmsCode(phone: phone.filter(\.isNumber), countryCode: countryCode)
                resendRemaining = result["resendSeconds"]?.intValue ?? 60
                Task {
                    while resendRemaining > 0 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        resendRemaining -= 1
                    }
                }
            } catch {
                if (error as? PluginError)?.code != "cancelled" { errorText = error.localizedDescription }
            }
        }
    }

    private func smsLogin() {
        guard let client else { return }
        working = true
        errorText = nil
        Task {
            defer { working = false }
            do {
                let result = try await client.smsLogin(phone: phone.filter(\.isNumber), countryCode: countryCode, code: code)
                let creds = result["credentials"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
                try await finish(creds, nickname: result["nickname"]?.stringValue)
            } catch {
                if (error as? PluginError)?.code != "cancelled" { errorText = error.localizedDescription }
            }
        }
    }

    // MARK: Web

    @ViewBuilder
    private var webSection: some View {
        VStack(spacing: 14) {
            Image(systemName: "globe")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text("在平台的官方网页中登录，完成后会自动回到这里。密码只提交给平台，YueTune 只保存登录凭证。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button { webLogin() } label: {
                LoginCapsuleLabel(title: "打开登录网页", working: working)
            }
            .buttonStyle(.plain)
            .disabled(working)
            .padding(.top, 4)
            cancelButton
        }
        .padding(.top, 8)
    }

    private func webLogin() {
        guard let client else { return }
        working = true
        errorText = nil
        Task {
            defer { working = false }
            do {
                let result = try await client.webLogin()
                let creds = result["credentials"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
                try await finish(creds, nickname: result["nickname"]?.stringValue)
            } catch {
                if (error as? PluginError)?.code != "cancelled" { errorText = error.localizedDescription }
            }
        }
    }

    // MARK: Finish

    private func finish(_ credentials: [String: String], nickname: String?) async throws {
        guard !credentials.isEmpty else { throw PluginError("invalid-argument", "插件没有返回登录凭证") }
        try await AccountStore.shared.completeLogin(sourceID: sourceID, credentials: credentials, nickname: nickname)
        onFinished()
    }
}

/// Pink gradient capsule button of 添加音乐平台账号.
struct LoginCapsuleLabel: View {
    let title: String
    var working = false

    var body: some View {
        ZStack {
            if working {
                ProgressView().tint(.white)
            } else {
                Text(title).font(.headline).foregroundStyle(.white)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background {
            Capsule().fill(LinearGradient(colors: [Color.accentColor.opacity(0.85), Color.accentColor],
                                          startPoint: .leading, endPoint: .trailing))
        }
        .contentShape(Capsule())
    }
}

enum LoginStyle {
    static var background: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var field: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}

private extension View {
    func loginField() -> some View {
        self
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LoginStyle.field))
    }
}
