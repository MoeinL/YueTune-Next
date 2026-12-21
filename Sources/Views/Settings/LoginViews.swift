import SwiftUI

/// 登录账号: choose a platform whose plugin implements `auth@1`.
@MainActor
struct LoginPlatformPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var plugins = PluginManager.shared

    private var platforms: [PlatformSource] { plugins.platformSources.filter { $0.canLogin && $0.mode != .disabled } }

    var body: some View {
        NavigationStack {
            List {
                if platforms.isEmpty {
                    ContentUnavailableView {
                        Label("没有可登录的平台", systemImage: "person.crop.circle.badge.questionmark")
                    } description: {
                        Text("先在 设置 → 插件 安装并启用支持登录的平台插件。")
                    }
                    .listRowBackground(Color.clear)
                }
                ForEach(platforms) { source in
                    NavigationLink {
                        LoginView(sourceID: source.id, onFinished: { dismiss() })
                    } label: {
                        HStack(spacing: 12) {
                            SourceMarkView(source: source, size: 24, color: PlatformStyle.colors(for: source)[0])
                            Text(source.name)
                            Spacer()
                            if let active = AccountStore.shared.activeAccount(for: source.id) {
                                Text(active.nickname).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("登录账号")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .pluginUIPresenter(level: 2)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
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
        Form {
            if methods.count > 1 {
                Picker("登录方式", selection: $method) {
                    ForEach(methods) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }
            switch method {
            case .qr: qrSection
            case .sms: smsSection
            case .web: webSection
            }
            if let errorText {
                Section { Text(errorText).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle(source?.name ?? "登录")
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

    // MARK: QR

    @ViewBuilder
    private var qrSection: some View {
        let channels = client?.qrChannels ?? []
        if channels.count > 1 {
            Section {
                Picker("扫码渠道", selection: Binding(get: { qrChannel ?? channels.first?["id"]?.stringValue ?? "" },
                                                 set: { qrChannel = $0; startQR() })) {
                    ForEach(channels.indices, id: \.self) { i in
                        Text(channels[i]["name"]?.stringValue ?? "").tag(channels[i]["id"]?.stringValue ?? "")
                    }
                }
            }
        }
        Section {
            VStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16).fill(.white)
                    if let qrImage {
                        qrImage.resizable().scaledToFit().padding(14)
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: 230, height: 230)
                if !qrPrompt.isEmpty { Text(qrPrompt).font(.subheadline).multilineTextAlignment(.center) }
                if !qrStatus.isEmpty { Text(qrStatus).font(.footnote).foregroundStyle(.secondary) }
                Button("刷新二维码") { startQR() }.font(.footnote)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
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
                qrPrompt = qr["prompt"]?.stringValue ?? channelPrompt ?? "请使用 \(source?.name ?? "") App 扫码登录"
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
        Section {
            HStack {
                Text("+\(countryCode)").foregroundStyle(.secondary)
                TextField("手机号", text: $phone)
                    #if os(iOS)
                    .keyboardType(.phonePad)
                    #endif
            }
            HStack {
                TextField("验证码", text: $code)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Button(resendRemaining > 0 ? "\(resendRemaining) 秒" : "获取验证码") { sendCode() }
                    .disabled(resendRemaining > 0 || working || phone.filter(\.isNumber).count < 5)
            }
        }
        Section {
            Button {
                smsLogin()
            } label: {
                HStack { Spacer(); if working { ProgressView() } else { Text("登录") }; Spacer() }
            }
            .disabled(working || code.isEmpty || phone.isEmpty)
        }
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
        Section {
            Button {
                webLogin()
            } label: {
                HStack { Spacer(); if working { ProgressView() } else { Text("打开 \(source?.name ?? "") 登录页") }; Spacer() }
            }
            .disabled(working)
        } footer: {
            Text("在平台自己的网页上登录。登录完成后会自动返回。")
        }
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
