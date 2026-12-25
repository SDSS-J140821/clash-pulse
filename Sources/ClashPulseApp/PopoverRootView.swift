import AppKit
import ClashPulseCore
import SwiftUI

struct PopoverRootView: View {
    @Bindable var viewModel: ClashPulseViewModel

    var body: some View {
        ZStack(alignment: .bottom) {
            if viewModel.showingSettings {
                SettingsView(viewModel: viewModel)
            } else {
                dashboardView
            }

            if let toast = viewModel.toast {
                toastBanner(toast)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 44)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 396)
        .background(.background)
        .animation(.easeInOut(duration: 0.18), value: viewModel.toast)
        .animation(.easeInOut(duration: 0.18), value: viewModel.showingSettings)
        .animation(.easeInOut(duration: 0.18), value: viewModel.showingQuickAddProfile)
        .onAppear { viewModel.onPopoverAppear() }
        .onDisappear { viewModel.onPopoverDisappear() }
    }

    private var dashboardView: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

            Divider()

            Group {
                switch viewModel.connectionState {
                case .connecting:
                    connectingView
                case .disconnected(let diagnosis):
                    disconnectedView(diagnosis: diagnosis)
                case .connected:
                    connectedBodyView
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            if case .connected = viewModel.connectionState,
               viewModel.isCurrentGroupStarredPoolInsufficient,
               let groupName = viewModel.effectiveGroupName {
                starredPoolWarningBanner(
                    groupName: groupName,
                    starredCount: viewModel.starredNodeCount(inGroup: groupName)
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            Divider()

            footerSection
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
    }

    private var headerSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    if let appIcon = AppIconCache.headerIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tint)
                    }
                    Text("ClashPulse")
                        .font(.system(size: 13, weight: .semibold))
                }

                Spacer(minLength: 4)

                if case .connected = viewModel.connectionState, !viewModel.monitorableGroups.isEmpty {
                    if viewModel.isUsingBoundGroupOverride {
                        let profileLabel = UIFormatters.compactNodeName(
                            viewModel.activeProfile?.name ?? "当前场景",
                            maxLength: 10
                        )
                        let mainGroupLabel = UIFormatters.compactNodeName(
                            viewModel.selectedGroupName ?? "默认",
                            maxLength: 12
                        )
                        Menu {
                            Section("「\(profileLabel)」场景绑定") {
                                Menu("更改场景绑定组") {
                                    ForEach(viewModel.selectorGroups) { group in
                                        groupMenuItem(group, isSelected: group.name == viewModel.effectiveGroupName) {
                                            viewModel.setActiveProfileBoundGroup(group.name)
                                        }
                                    }
                                }
                                Button("解除绑定（跟随主组：\(mainGroupLabel)）") {
                                    viewModel.setActiveProfileBoundGroup(nil)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "link")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(viewModel.effectiveGroupName ?? "策略组")
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("绑定")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: 180)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize(horizontal: true, vertical: false)
                        .help("当前场景「\(viewModel.activeProfile?.name ?? "")」已绑定策略组「\(viewModel.effectiveGroupName ?? "")」；修改将持久更新此场景绑定")
                    } else {
                        let staleBound = viewModel.activeProfileSavedBoundGroupName
                        Menu {
                            Section("切换主策略组") {
                                ForEach(viewModel.selectorGroups) { group in
                                    groupMenuItem(group, isSelected: group.name == viewModel.selectedGroupName) {
                                        viewModel.selectGroup(group.name)
                                    }
                                }
                            }
                            if !viewModel.readOnlyGroups.isEmpty {
                                Section("切换主策略组 · 自动测速（仅监控）") {
                                    ForEach(viewModel.readOnlyGroups) { group in
                                        groupMenuItem(group, isSelected: group.name == viewModel.selectedGroupName) {
                                            viewModel.selectGroup(group.name)
                                        }
                                    }
                                }
                            }
                            if let activeProfile = viewModel.activeProfile {
                                let profileLabel = UIFormatters.compactNodeName(activeProfile.name, maxLength: 10)
                                if let staleBound {
                                    let compactStale = UIFormatters.compactNodeName(staleBound, maxLength: 10)
                                    Divider()
                                    Section("「\(profileLabel)」场景绑定（原「\(compactStale)」不可用）") {
                                        if !viewModel.selectorGroups.isEmpty {
                                            Menu("更改场景绑定组") {
                                                ForEach(viewModel.selectorGroups) { group in
                                                    groupMenuItem(group, isSelected: false) {
                                                        viewModel.setActiveProfileBoundGroup(group.name)
                                                    }
                                                }
                                            }
                                        }
                                        Button("解除原绑定「\(compactStale)」（跟随主组）") {
                                            viewModel.setActiveProfileBoundGroup(nil)
                                        }
                                    }
                                } else if !viewModel.selectorGroups.isEmpty {
                                    Divider()
                                    Section("「\(profileLabel)」场景绑定") {
                                        Menu("更改场景绑定组（当前跟随主组）") {
                                            ForEach(viewModel.selectorGroups) { group in
                                                groupMenuItem(group, isSelected: false) {
                                                    viewModel.setActiveProfileBoundGroup(group.name)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(viewModel.effectiveGroupName ?? "策略组")
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: 170)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(
                            staleBound.map {
                                "原绑定组「\($0)」当前不可用，已临时跟随主策略组；点开可更改或解除绑定"
                            } ?? (
                                viewModel.isEffectiveGroupSwitchable
                                    ? "切换全局主策略组"
                                    : "当前主策略组为自动测速组（仅监控），点击可切换主策略组"
                            )
                        )
                    }
                }

                Button {
                    Task { await viewModel.refreshNow() }
                } label: {
                    Group {
                        if viewModel.isRefreshing || viewModel.isReconnecting {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.68)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12))
                        }
                    }
                    .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(viewModel.isRefreshing || viewModel.isFullScanning || viewModel.isReconnecting)
                .help("立即刷新探测")

                Button {
                    viewModel.showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help("设置")
            }

            if case .connected = viewModel.connectionState {
                HStack(spacing: 8) {
                    Picker("", selection: $viewModel.poolFilter) {
                        ForEach(ClashPulseViewModel.NodePoolFilter.allCases) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 126)

                    if viewModel.isProbingPaused {
                        Button {
                            viewModel.toggleProbingPaused()
                        } label: {
                            Label("已暂停 · 恢复", systemImage: "pause.circle.fill")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("后台探测已暂停，点击一键恢复")
                    }

                    Spacer()

                    Button {
                        Task { await viewModel.runFullScan() }
                    } label: {
                        HStack(spacing: 4) {
                            if viewModel.isFullScanning {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.62)
                                Text(viewModel.fullScanProgressText ?? "扫描中…")
                            } else {
                                Image(systemName: "magnifyingglass.circle")
                                    .font(.system(size: 11))
                                Text("全量摸底")
                            }
                        }
                        .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.isFullScanning)
                }
            }
        }
    }

    private var connectedBodyView: some View {
        VStack(spacing: 10) {
            ProfileBarView(viewModel: viewModel)
            DiagnosisCardView(viewModel: viewModel)
            NodeRankingListView(viewModel: viewModel)
        }
    }

    private var connectingView: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("正在连接 Clash Party…")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private func disconnectedView(diagnosis: DisconnectDiagnosis) -> some View {
        let iconName: String
        let iconColor: Color
        switch diagnosis.category {
        case .authFailed:
            iconName = "lock.slash.fill"
            iconColor = .red
        case .invalidConfig:
            iconName = "exclamationmark.triangle.fill"
            iconColor = .orange
        case .timeout:
            iconName = "clock.badge.exclamationmark"
            iconColor = .orange
        case .notDiscovered, .connectionError:
            iconName = "bolt.slash.circle.fill"
            iconColor = .orange
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 20))
                    .foregroundStyle(iconColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(diagnosis.title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(diagnosis.guidance)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(diagnosis.detail)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(3)
                .textSelection(.enabled)

            Group {
                if viewModel.isReconnecting {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在静默重连…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                } else if diagnosis.allowsAutoRetry {
                    Text("后台每 15 秒静默重试，也可立即手动重连")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else {
                    Text("配置或凭据异常，已停止自动重试；修正后可立即重连")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Button {
                    Task { await viewModel.retryConnectManually() }
                } label: {
                    if viewModel.isReconnecting {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("重试中…")
                        }
                        .font(.system(size: 11, weight: .medium))
                    } else {
                        Label("重试连接", systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(viewModel.isReconnecting)

                Button("前往连接设置") {
                    viewModel.openSettings(focus: .connection)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        .padding(.vertical, 8)
    }

    private func starredPoolWarningBanner(groupName: String, starredCount: Int) -> some View {
        let shortGroup = UIFormatters.compactNodeName(groupName, maxLength: 14)

        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
            Text("需至少星标 2 个「\(shortGroup)」内节点，自动切线才会生效（当前 \(starredCount)/2）")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.orange)
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if viewModel.poolFilter != .all {
                Button("去全部补星") {
                    viewModel.poolFilter = .all
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(.orange)
                .fixedSize()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
        )
        .help("需至少星标 2 个「\(groupName)」内节点，自动切线才会生效（当前 \(starredCount)/2）")
    }

    private var footerSection: some View {
        let guardSummary = viewModel.guardSummary

        return HStack(spacing: 6) {
            if case .connected = viewModel.connectionState {
                if viewModel.isEffectiveGroupSwitchable,
                   let groupName = viewModel.effectiveGroupName {
                    Toggle(
                        isOn: Binding(
                            get: { viewModel.policy(forGroup: groupName).autoSwitchEnabled },
                            set: { viewModel.setGroupAutoSwitch($0, forGroup: groupName) }
                        )
                    ) {
                        HStack(spacing: 3) {
                            Text(UIFormatters.compactNodeName(groupName, maxLength: 8))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 68, alignment: .leading)
                            Text("自动切线")
                                .lineLimit(1)
                                .fixedSize()
                                .layoutPriority(1)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 10.5))
                    .help("\(groupName) 自动切线")

                    Text(viewModel.probeScopeTagText(forGroup: groupName))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(viewModel.scopeFallback(forGroup: groupName) != nil ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 64)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            viewModel.scopeFallback(forGroup: groupName) != nil
                                ? Color.orange.opacity(0.14)
                                : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .help(scopeTagTooltip(forGroup: groupName))
                } else {
                    Text("自动测速组 · 由 Clash 自动选线")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if guardSummary.hasGuardedGroups {
                    guardStatusPill(summary: guardSummary)
                }

                Spacer(minLength: 2)
            } else {
                Text(viewModel.controllerStatusSummary)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(viewModel.controllerStatusSummary)

                Spacer(minLength: 4)
            }

            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize()
            .layoutPriority(1)
            .keyboardShortcut("q")
        }
    }

    private func guardStatusPill(summary: GuardSummary) -> some View {
        let label: String
        let tint: Color
        if summary.isProbingPaused {
            label = "守护已暂停"
            tint = .orange
        } else if !summary.hasEnabledProfiles {
            label = "无探针 0/\(summary.totalEnabledCount)"
            tint = .orange
        } else if summary.effectiveCount < summary.totalEnabledCount {
            label = "守护 \(summary.effectiveCount)/\(summary.totalEnabledCount)"
            tint = .orange
        } else {
            label = "守护 \(summary.effectiveCount)/\(summary.totalEnabledCount)"
            tint = HealthLevel.good.color
        }

        return Button {
            viewModel.openSettings(focus: summary.hasEnabledProfiles ? .groupFailover : .profiles)
        } label: {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(tint.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .layoutPriority(1)
        .help(viewModel.guardTooltipText)
    }

    private func scopeTagTooltip(forGroup groupName: String) -> String {
        switch viewModel.scopeFallback(forGroup: groupName) {
        case .disabledProfile(_, let name):
            return "原指定探针「\(name)」已禁用，当前临时回退按「综合」判定"
        case .missingProfile:
            return "原指定探针已移除，当前按「综合」判定"
        case nil:
            return "当前策略组的自动切线判定探针"
        }
    }

    @ViewBuilder
    private func groupMenuItem(
        _ group: ProxyGroup,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(group.name)
            if let now = group.now, !now.isEmpty {
                Text(UIFormatters.compactNodeName(now, maxLength: 24))
            }
            if isSelected {
                Image(systemName: "checkmark")
            }
        }
    }

    private func toastBanner(_ toast: ClashPulseViewModel.ToastMessage) -> some View {
        let iconName: String
        let backgroundColor: Color
        switch toast.style {
        case .success:
            iconName = "checkmark.circle.fill"
            backgroundColor = Color.accentColor.opacity(0.94)
        case .info:
            iconName = "info.circle.fill"
            backgroundColor = Color.accentColor.opacity(0.94)
        case .warning:
            iconName = "exclamationmark.triangle.fill"
            backgroundColor = Color.orange.opacity(0.94)
        case .error:
            iconName = "exclamationmark.triangle.fill"
            backgroundColor = Color.red.opacity(0.92)
        }

        return HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 11))
            Text(toast.text)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(3)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(backgroundColor, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .onTapGesture {
            viewModel.dismissToast()
        }
    }
}
