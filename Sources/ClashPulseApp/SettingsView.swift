import ClashPulseCore
import SwiftUI

struct SettingsView: View {
    @Bindable var viewModel: ClashPulseViewModel

    @State private var newProfileName: String = ""
    @State private var newProfileURL: String = ""
    @State private var newProfileThresholdMs: Int = 800
    @State private var newProfileBoundGroup: String = ""

    @State private var overrideMode: ControllerOverride.Mode = .auto
    @State private var overrideHTTPURL: String = ""
    @State private var overrideSocketPath: String = ""
    @State private var overrideSecret: String = ""
    @State private var overrideValidationError: String?

    private let thresholdOptions = [300, 500, 800, 1200, 2000]
    private let intervalOptions = [15, 30, 60]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    viewModel.showingSettings = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .buttonStyle(.borderless)

                Spacer()

                Text("设置")
                    .font(.system(size: 13, weight: .semibold))

                Spacer()

                // Balance spacing against back button
                Text("返回")
                    .font(.system(size: 12))
                    .opacity(0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        profilesSection
                            .id(ClashPulseViewModel.SettingsSectionAnchor.profiles)
                        groupFailoverSection
                            .id(ClashPulseViewModel.SettingsSectionAnchor.groupFailover)
                        probingPolicySection
                            .id(ClashPulseViewModel.SettingsSectionAnchor.probingPolicy)
                        connectionSection
                            .id(ClashPulseViewModel.SettingsSectionAnchor.connection)
                    }
                    .padding(12)
                }
                .frame(height: 468)
                .onAppear {
                    scrollToPendingSection(using: proxy)
                }
                .onChange(of: viewModel.settingsFocusSection) { _, _ in
                    scrollToPendingSection(using: proxy)
                }
            }
        }
        .onAppear {
            loadOverrideDraft()
        }
    }

    // MARK: - Section 1: Probe Profiles

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("多场景探针", icon: "dot.radiowaves.left.and.right")

            VStack(spacing: 6) {
                ForEach(viewModel.profiles) { profile in
                    profileEditorRow(profile)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("添加自定义探针")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                TextField("名称，如 Skydive", text: $newProfileName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                TextField("探测 URL，如 https://skydive.example.com", text: $newProfileURL)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                HStack(spacing: 8) {
                    Picker("慢阈值", selection: $newProfileThresholdMs) {
                        ForEach(thresholdOptions, id: \.self) { ms in
                            Text("\(ms)ms").tag(ms)
                        }
                    }
                    .controlSize(.small)

                    Picker("策略组", selection: $newProfileBoundGroup) {
                        Text("跟随主组").tag("")
                        ForEach(viewModel.selectorGroups) { group in
                            Text(group.name).tag(group.name)
                        }
                    }
                    .controlSize(.small)
                }

                HStack {
                    Spacer()
                    Button("新增探针") {
                        let added = viewModel.addCustomProfile(
                            name: newProfileName,
                            url: newProfileURL,
                            slowThresholdMs: newProfileThresholdMs,
                            boundGroupName: newProfileBoundGroup.isEmpty ? nil : newProfileBoundGroup
                        )
                        if added {
                            newProfileName = ""
                            newProfileURL = ""
                            newProfileThresholdMs = 800
                            newProfileBoundGroup = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(
                        newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || newProfileURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func profileEditorRow(_ profile: ProbeProfile) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { profile.isEnabled },
                        set: { _ in viewModel.toggleProfileEnabled(id: profile.id) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(profile.name)
                            .font(.system(size: 11.5, weight: .medium))
                        if profile.isPreset {
                            Text("预设")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(.quaternary.opacity(0.8), in: Capsule())
                        }
                    }
                    Text(profile.url)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                if !profile.isPreset {
                    Button {
                        viewModel.deleteProfile(id: profile.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.borderless)
                    .help("删除自定义探针")
                }
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(thresholdOptions, id: \.self) { ms in
                        Button("\(ms)ms") {
                            var updated = profile
                            updated.slowThresholdMs = ms
                            viewModel.updateProfile(updated)
                        }
                    }
                } label: {
                    Text("阈值 \(profile.slowThresholdMs)ms")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Menu {
                    Button("跟随主策略组") {
                        var updated = profile
                        updated.boundGroupName = nil
                        viewModel.updateProfile(updated)
                    }
                    ForEach(viewModel.selectorGroups) { group in
                        Button(group.name) {
                            var updated = profile
                            updated.boundGroupName = group.name
                            viewModel.updateProfile(updated)
                        }
                    }
                } label: {
                    Text("绑定组：\(profile.boundGroupName?.isEmpty == false ? profile.boundGroupName! : "跟随主组")")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
            }
            .padding(.leading, 34)
        }
        .padding(7)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Section 2: Per-Group Auto-Failover Policies

    private var groupFailoverSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("策略组自动守护", icon: "shield.checkered")

            VStack(alignment: .leading, spacing: 6) {
                if viewModel.selectorGroups.isEmpty {
                    Text("连接 Clash Party 后可为各策略组独立配置自动切线。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    ForEach(viewModel.selectorGroups) { group in
                        groupFailoverRow(group)
                    }
                }
            }
            .padding(9)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func groupFailoverRow(_ group: ProxyGroup) -> some View {
        let policy = viewModel.policy(forGroup: group.name)
        let starredCount = viewModel.starredNodeCount(inGroup: group.name)
        let insufficient = policy.autoSwitchEnabled && starredCount < 2
        let inCooldown = policy.autoSwitchEnabled && viewModel.isGroupInCooldown(group.name)
        let scopeFallback = viewModel.scopeFallback(forGroup: group.name)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(group.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text("★\(starredCount)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(starredCount >= 2 ? Color.orange : Color.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        (starredCount >= 2 ? Color.orange.opacity(0.14) : Color.secondary.opacity(0.12)),
                        in: Capsule()
                    )
                    .fixedSize()
                    .layoutPriority(1)

                if inCooldown {
                    Text("冷却中")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(.quaternary.opacity(0.7), in: Capsule())
                        .fixedSize()
                        .layoutPriority(1)
                        .help("刚完成自动切线，防震荡冷却保护中（守护仍正常运行）")
                }

                Spacer(minLength: 4)

                Menu {
                    Button {
                        viewModel.setGroupProbeScope(nil, forGroup: group.name)
                    } label: {
                        if policy.probeScopeId == nil {
                            Label("综合", systemImage: "checkmark")
                        } else {
                            Text("综合")
                        }
                    }
                    if !viewModel.enabledProfiles.isEmpty {
                        Divider()
                        ForEach(viewModel.enabledProfiles) { profile in
                            Button {
                                viewModel.setGroupProbeScope(profile.id, forGroup: group.name)
                            } label: {
                                if policy.probeScopeId == profile.id {
                                    Label(profile.name, systemImage: "checkmark")
                                } else {
                                    Text(profile.name)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(viewModel.probeScopeShortName(for: policy))
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 96)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .layoutPriority(0.5)
                .help("选择「\(group.name)」的判定探针")

                Toggle(
                    "自动切线",
                    isOn: Binding(
                        get: { policy.autoSwitchEnabled },
                        set: { viewModel.setGroupAutoSwitch($0, forGroup: group.name) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .layoutPriority(1)
                .help("为「\(group.name)」启用防抖自动切线")
            }

            if policy.autoSwitchEnabled && !viewModel.hasEnabledProfiles {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text("无启用探针，自动切线暂不生效")
                        .font(.system(size: 9.5, weight: .medium))
                }
                .foregroundStyle(.orange)
            }

            if let scopeFallback {
                let fallbackText: String = {
                    switch scopeFallback {
                    case .disabledProfile(_, let name):
                        return "原探针「\(name)」已禁用，当前临时回退按「综合」判定"
                    case .missingProfile:
                        return "原指定探针已移除，当前按「综合」判定"
                    }
                }()
                Text(fallbackText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }

            if insufficient {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                        Text("需 ≥2 个星标节点（当前 \(starredCount)/2）")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    Button("去全部补星") {
                        viewModel.jumpToStarNodes(forGroup: group.name)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Section 3: Probing & Failover Policy

    private var probingPolicySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("探测与预警策略", icon: "bell.badge")

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("活跃探测间隔")
                        .font(.system(size: 11.5))
                    Spacer()
                    Picker(
                        "",
                        selection: Binding(
                            get: { viewModel.probeIntervalSeconds },
                            set: { viewModel.setProbeInterval($0) }
                        )
                    ) {
                        ForEach(intervalOptions, id: \.self) { seconds in
                            Text("\(seconds)s").tag(seconds)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 150)
                }

                Toggle(
                    "暂停后台探测",
                    isOn: Binding(
                        get: { viewModel.isProbingPaused },
                        set: { newValue in
                            if newValue != viewModel.isProbingPaused {
                                viewModel.toggleProbingPaused()
                            }
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 11.5))

                Toggle(
                    "劣化提醒通知",
                    isOn: Binding(
                        get: { viewModel.failoverSettings.alertsEnabled },
                        set: { viewModel.setAlertsEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 11.5))

                if !viewModel.notificationsSupportedInCurrentBundle {
                    Text("提示：当前以非 .app 模式运行（swift run），系统通知仅在 ClashPulse.app 中生效。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                }

                Divider()

                Text(sharedFailoverSummaryText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            .padding(9)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var sharedFailoverSummaryText: String {
        let s = viewModel.failoverSettings
        let cooldownMinutes = max(0, s.cooldownSeconds / 60)
        let cooldownText = s.cooldownSeconds % 60 == 0
            ? "\(cooldownMinutes) 分钟"
            : "\(s.cooldownSeconds) 秒"
        return "共享阈值：连续 \(s.consecutiveFailuresForAlert) 次劣化提醒 · 连续 \(s.consecutiveFailuresForSwitch) 次自动切线 · 目标 ≥85 分且高出 ≥\(s.minScoreAdvantageToSwitch) 分 · \(cooldownText)冷却（仅组内星标节点）"
    }

    // MARK: - Section 4: Controller Connection

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Clash Party 连接方式", icon: "cable.connector")

            VStack(alignment: .leading, spacing: 8) {
                Picker("", selection: $overrideMode) {
                    Text("自动发现").tag(ControllerOverride.Mode.auto)
                    Text("手动 HTTP").tag(ControllerOverride.Mode.http)
                    Text("Unix Socket").tag(ControllerOverride.Mode.unixSocket)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)

                if overrideMode == .http {
                    TextField("http://127.0.0.1:9090 或 :9090", text: $overrideHTTPURL)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    SecureField("Bearer Secret（可选）", text: $overrideSecret)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                } else if overrideMode == .unixSocket {
                    TextField("/tmp/mihomo-party-xxx.sock", text: $overrideSocketPath)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    SecureField("Bearer Secret（可选）", text: $overrideSecret)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                } else {
                    Text("自动查找本机 Clash Party 的 Mihomo Unix Socket 及默认配置文件。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                if let validationError = overrideValidationError {
                    Text(validationError)
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                }

                HStack {
                    Text(viewModel.controllerStatusSummary)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)

                    Spacer(minLength: 6)

                    Button("应用并重新连接") {
                        let override = ControllerOverride(
                            mode: overrideMode,
                            unixSocketPath: overrideMode == .unixSocket ? overrideSocketPath : nil,
                            httpURL: overrideMode == .http ? overrideHTTPURL : nil,
                            secret: overrideMode == .auto ? nil : overrideSecret
                        )
                        if override.mode != .auto && override.resolvedEndpoint() == nil {
                            overrideValidationError = override.mode == .http
                                ? "请输入合法的 HTTP 地址（如 http://127.0.0.1:9090 或 :9090）"
                                : "请填写有效的 Unix Socket 路径"
                        } else {
                            overrideValidationError = nil
                        }
                        Task {
                            let ok = await viewModel.applyControllerOverride(override)
                            if ok {
                                overrideValidationError = nil
                            } else if overrideValidationError == nil {
                                overrideValidationError = "控制器覆盖配置无效，请检查后重试"
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(9)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            .onChange(of: overrideMode) { _, _ in overrideValidationError = nil }
            .onChange(of: overrideHTTPURL) { _, _ in overrideValidationError = nil }
            .onChange(of: overrideSocketPath) { _, _ in overrideValidationError = nil }
        }
    }

    private func sectionTitle(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: 12, weight: .semibold))
    }

    private func loadOverrideDraft() {
        let current = viewModel.controllerOverride
        overrideMode = current.mode
        overrideHTTPURL = current.httpURL ?? ""
        overrideSocketPath = current.unixSocketPath ?? ""
        overrideSecret = current.secret ?? ""
    }

    private func scrollToPendingSection(using proxy: ScrollViewProxy) {
        guard let target = viewModel.consumeSettingsFocusSection() else { return }
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.18)) {
                proxy.scrollTo(target, anchor: .top)
            }
        }
    }
}
