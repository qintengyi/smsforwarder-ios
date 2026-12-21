import SwiftUI
import Observation

// MARK: - 登录 ViewModel

@Observable
final class LoginViewModel {
    var serverURL: String
    var username: String
    var password: String = ""
    var isLoggingIn: Bool = false
    var errorMessage: String?
    var showError: Bool = false

    // Turnstile 状态
    var turnstileEnabled: Bool = false
    var turnstileSiteKey: String = ""
    var turnstileToken: String? = nil
    var isCheckingTurnstile: Bool = false
    var turnstileError: String? = nil

    // 登录方式
    var loginMode: LoginMode = .oidc

    /// 登录失效自动重登：每次进入登录页只尝试一次
    private var didAutoRelogin = false

    private let store = SettingsStore.shared
    private let api = SmsForwarderAPI.shared
    var appState: AppStateManager?

    init() {
        let settings = store.settings
        self.serverURL = settings.serverURL
        self.username = settings.username ?? ""
    }

    var canLogin: Bool {
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !isLoggingIn else { return false }

        switch loginMode {
        case .oidc:
            // OIDC 登录只需面板地址
            return true
        case .password:
            return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                   !password.isEmpty &&
                   (!turnstileEnabled || (turnstileToken != nil && !(turnstileToken?.isEmpty ?? true)))
        }
    }

    /// 检查 Turnstile 配置
    func checkTurnstile() async {
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }

        isCheckingTurnstile = true
        turnstileError = nil
        turnstileEnabled = false
        turnstileToken = nil

        do {
            let config = try await api.fetchTurnstileConfig(serverURL: trimmedURL)
            turnstileEnabled = config.enabled
            turnstileSiteKey = config.siteKey
        } catch {
            // 如果无法获取 Turnstile 配置，不阻止登录（可能面板未启用）
            turnstileEnabled = false
        }
        isCheckingTurnstile = false
    }

    func onTurnstileToken(_ token: String?) {
        turnstileToken = token
    }

    func login() async {
        switch loginMode {
        case .oidc:
            await oidcLogin()
        case .password:
            await passwordLogin()
        }
    }

    // MARK: - OIDC 登录

    /// 登录态失效被踢回登录页时，自动用上次账号拉起 OIDC 验证（用户只需在 QQ 点一下）
    func autoReloginIfNeeded() async {
        guard !didAutoRelogin else { return }
        didAutoRelogin = true
        guard AuthSession.shared.consumeReauthFlag() else { return }
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !isLoggingIn else { return }
        loginMode = .oidc
        await oidcLogin()
    }

    private func oidcLogin() async {
        isLoggingIn = true
        defer { isLoggingIn = false }

        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)

        // 保存面板地址
        var settings = store.settings
        settings.serverURL = trimmedURL
        store.save(settings)

        do {
            let result = try await OIDCManager.shared.startOIDCLogin(panelURL: trimmedURL)
            store.saveLogin(token: result.jwt, username: result.username, refreshToken: result.refreshToken)
            _ = AuthSession.shared.consumeReauthFlag()
            await appState?.onLoginSuccess()
        } catch let err as OIDCError {
            if case .userCancelled = err { return } // 用户取消不显示错误
            errorMessage = err.errorDescription ?? "OIDC 登录失败"
            showError = true
        } catch let err as APIError {
            errorMessage = err.errorDescription ?? "登录失败"
            showError = true
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    // MARK: - 密码登录

    private func passwordLogin() async {
        isLoggingIn = true
        defer { isLoggingIn = false }

        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        // 先保存面板地址
        var settings = store.settings
        settings.serverURL = trimmedURL
        store.save(settings)

        // 如果 Turnstile 启用但未完成验证
        if turnstileEnabled && (turnstileToken == nil || turnstileToken?.isEmpty ?? true) {
            errorMessage = "请先完成人机验证"
            showError = true
            return
        }

        do {
            let token = try await api.login(
                username: trimmedUser,
                password: password,
                turnstileToken: turnstileToken ?? "",
                serverURL: trimmedURL
            )
            store.saveLogin(token: token, username: trimmedUser)
            // 账号密码登录没有 OIDC 续期能力，清掉可能残留的 refresh_token
            var s = store.settings
            s.refreshToken = nil
            store.save(s)
            password = ""
            turnstileToken = nil
            await appState?.onLoginSuccess()
        } catch let err as APIError {
            errorMessage = err.errorDescription ?? "登录失败"
            showError = true
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }
}

// MARK: - 登录方式

enum LoginMode: String, CaseIterable {
    case oidc = "QQ验证登录"
    case password = "账号密码"

    var icon: String {
        switch self {
        case .oidc: return "person.badge.shield.checkmark.fill"
        case .password: return "person.badge.key"
        }
    }
}

// MARK: - 登录视图



struct LoginView: View {
    @Environment(AppStateManager.self) private var appState
    @State private var vm = LoginViewModel()

    var body: some View {
        NavigationStack {
            ZStack {
                AuroraBackground()

                ScrollView {
                    VStack(spacing: 20) {
                        brandBlock
                        modePicker
                        serverField
                        switch vm.loginMode {
                        case .oidc:
                            oidcForm
                        case .password:
                            passwordForm
                        }
                        loginButton
                        Spacer(minLength: 16)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("登录")
            .navigationBarTitleDisplayMode(.inline)
            .alert("登录失败", isPresented: $vm.showError, actions: {
                Button("好") {}
            }, message: {
                Text(vm.errorMessage ?? "")
            })
            .onAppear {
                vm.appState = appState
                Task { await vm.checkTurnstile() }
                // 登录过期被送回来时，自动用上次账号重新走一遍 OIDC
                Task { await vm.autoReloginIfNeeded() }
            }
            .onChange(of: vm.serverURL) { _, _ in
                // 服务器地址变化时重新检查 Turnstile
                vm.turnstileEnabled = false
                vm.turnstileToken = nil
            }
        }
    }

    // MARK: - 品牌区

    private var brandBlock: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Theme.accentGradient)
                    .frame(width: 68, height: 68)
                    .shadow(color: Theme.indigo.opacity(0.42), radius: 18, x: 0, y: 10)
                Image(systemName: "envelope.badge.shield.half.filled.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(spacing: 4) {
                Text("SmsForwarder")
                    .font(.title2.weight(.bold))
                    .tracking(-0.4)
                Text("短信转发控制面板")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    // MARK: - 登录方式

    private var modePicker: some View {
        Picker("登录方式", selection: $vm.loginMode) {
            ForEach(LoginMode.allCases, id: \.self) { mode in
                Label(mode.rawValue, systemImage: mode.icon)
                    .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .tint(Theme.accent)
    }

    // MARK: - 服务器地址

    private var serverField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("服务器地址")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.6)
            TextField("https://smsf.xiaoyyua.top", text: $vm.serverURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.callout)
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: Theme.radiusCard, padding: 14)
    }

    // MARK: - OIDC 说明

    private var oidcForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "shield.checkered")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 26, height: 26)
                    .background(Theme.indigo.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("QQ 验证登录")
                    .font(.subheadline.weight(.bold))
                Spacer()
                AuroraPill(text: "免密码", tint: Theme.aqua)
            }
            VStack(alignment: .leading, spacing: 7) {
                stepRow(1, "点击下方「登录」后自动打开验证页面")
                stepRow(2, "在页面中输入你的 QQ 号")
                stepRow(3, "QQ 机器人会发一条验证链接给你")
                stepRow(4, "在 QQ 里点开该链接完成验证")
                stepRow(5, "App 自动完成登录，无需密码")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: Theme.radiusCard, padding: 14)
    }

    private func stepRow(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .frame(width: 16, height: 16)
                .background(Theme.indigo.opacity(0.14), in: Circle())
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 账号密码

    private var passwordForm: some View {
        VStack(spacing: 14) {
            labeledField(title: "用户名") {
                TextField("用户名", text: $vm.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            labeledField(title: "密码") {
                SecureField("密码", text: $vm.password)
                    .submitLabel(.go)
                    .onSubmit {
                        if vm.canLogin {
                            Task { await vm.login() }
                        }
                    }
            }

            if vm.isCheckingTurnstile {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.7)
                    Text("正在检查人机验证配置…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else if vm.turnstileEnabled && !vm.turnstileSiteKey.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("人机验证")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TurnstileView(
                        siteKey: vm.turnstileSiteKey,
                        serverURL: vm.serverURL,
                        onTokenChange: { token in
                            vm.onTurnstileToken(token)
                        }
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: Theme.radiusCard, padding: 14)
    }

    private func labeledField<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.6)
            content()
                .font(.callout)
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous))
        }
    }

    // MARK: - 登录按钮

    private var loginButton: some View {
        Button {
            Task { await vm.login() }
        } label: {
            HStack(spacing: 8) {
                if vm.isLoggingIn {
                    ProgressView().tint(.white).scaleEffect(0.9)
                }
                Text(vm.isLoggingIn ? "登录中…" : "登录")
                    .font(.headline)
            }
        }
        .buttonStyle(AuroraButtonStyle())
        .disabled(!vm.canLogin)
        .opacity(vm.canLogin ? 1 : 0.45)
    }
}

#Preview {
    LoginView()
        .environment(AppStateManager())
}
