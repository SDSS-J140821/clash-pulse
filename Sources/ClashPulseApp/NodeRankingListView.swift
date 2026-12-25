import ClashPulseCore
import SwiftUI

struct NodeRankingListView: View {
    @Bindable var viewModel: ClashPulseViewModel

    var body: some View {
        VStack(spacing: 6) {
            searchBar

            if !viewModel.isEffectiveGroupSwitchable, let group = viewModel.effectiveGroup {
                HStack(spacing: 5) {
                    Image(systemName: "eye")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("\(group.type) 自动测速组 · 仅监控（手动切线请前往 Selector 组）")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            }

            if viewModel.poolFilter == .starred && !viewModel.hasStarredInEffectiveGroup {
                HStack(spacing: 6) {
                    Image(systemName: "star.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text("尚未星标主力节点，当前展示首批探测节点 · 点 ☆ 收藏或「全量摸底」发现最优线路")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            }

            ScrollView {
                LazyVStack(spacing: 4) {
                    switch viewModel.viewMode {
                    case .profile:
                        profileRowsContent
                    case .overall:
                        overallRowsContent
                    }
                }
                .padding(.vertical, 1)
            }
            .frame(height: 242)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            TextField("搜索节点…", text: $viewModel.searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))

            if !viewModel.searchText.isEmpty {
                Button {
                    viewModel.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder
    private var profileRowsContent: some View {
        let rows = viewModel.filteredProfileRows
        let threshold = viewModel.activeProfile?.slowThresholdMs ?? 800
        let activeSwitchingNode = viewModel.switchingNodeName(forGroup: viewModel.effectiveGroupName)
        let staleThresholdSeconds = viewModel.sampleStaleThresholdSeconds
        let referenceDate = viewModel.popoverReferenceDate

        if rows.isEmpty {
            emptyStateView
        } else {
            ForEach(rows, id: \.nodeName) { row in
                ProfileNodeRowView(
                    row: row,
                    slowThresholdMs: threshold,
                    staleThresholdSeconds: staleThresholdSeconds,
                    referenceDate: referenceDate,
                    isCurrent: row.nodeName == viewModel.currentNodeName,
                    isStarred: viewModel.starredNodes.contains(row.nodeName),
                    isGroupSwitchable: viewModel.isEffectiveGroupSwitchable,
                    activeSwitchingNode: activeSwitchingNode,
                    onToggleStar: { viewModel.toggleStar(row.nodeName) },
                    onSelect: { Task { await viewModel.selectNode(row.nodeName) } }
                )
            }
        }
    }

    @ViewBuilder
    private var overallRowsContent: some View {
        let rows = viewModel.filteredOverallRows
        let activeSwitchingNode = viewModel.switchingNodeName(forGroup: viewModel.effectiveGroupName)
        let staleThresholdSeconds = viewModel.sampleStaleThresholdSeconds
        let referenceDate = viewModel.popoverReferenceDate

        if rows.isEmpty {
            emptyStateView
        } else {
            ForEach(rows) { row in
                OverallNodeRowView(
                    row: row,
                    enabledProfiles: viewModel.enabledProfiles,
                    staleThresholdSeconds: staleThresholdSeconds,
                    referenceDate: referenceDate,
                    isCurrent: row.nodeName == viewModel.currentNodeName,
                    isStarred: viewModel.starredNodes.contains(row.nodeName),
                    isGroupSwitchable: viewModel.isEffectiveGroupSwitchable,
                    activeSwitchingNode: activeSwitchingNode,
                    onToggleStar: { viewModel.toggleStar(row.nodeName) },
                    onSelect: { Task { await viewModel.selectNode(row.nodeName) } }
                )
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray")
                .font(.system(size: 18))
                .foregroundStyle(.tertiary)
            Text(viewModel.searchText.isEmpty ? "当前筛选下暂无节点" : "未找到匹配「\(viewModel.searchText)」的节点")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }
}

private struct ProfileNodeRowView: View {
    let row: NodeProfileMetrics
    let slowThresholdMs: Int
    let staleThresholdSeconds: TimeInterval
    let referenceDate: Date
    let isCurrent: Bool
    let isStarred: Bool
    let isGroupSwitchable: Bool
    let activeSwitchingNode: String?
    let onToggleStar: () -> Void
    let onSelect: () -> Void

    @State private var isHovered = false

    private var isGroupSwitching: Bool {
        activeSwitchingNode != nil
    }

    private var isSwitchingThisRow: Bool {
        activeSwitchingNode == row.nodeName
    }

    private var canSwitch: Bool {
        isGroupSwitchable && !isCurrent && !isGroupSwitching
    }

    private var freshness: ProfileSampleFreshness {
        SampleFreshnessEvaluator.evaluateProfile(
            row,
            thresholdSeconds: staleThresholdSeconds,
            at: referenceDate
        )
    }

    private var rowHelpText: String {
        let base: String
        if isSwitchingThisRow {
            base = "正在切换至 \(row.nodeName)…"
        } else if isCurrent {
            base = "当前正在使用此节点"
        } else if !isGroupSwitchable {
            base = "自动测速组仅监控，不可手动切线"
        } else {
            base = "点击一键切换至 \(row.nodeName)"
        }
        guard let sampleDate = freshness.latestSampleAt else {
            return base
        }
        let timeText = SampleFreshnessEvaluator.detailedTimeString(sampleDate)
        if freshness.isStale {
            let thresholdDesc = SampleFreshnessEvaluator.thresholdDescription(seconds: staleThresholdSeconds)
            return "\(base)（缓存于 \(timeText)，已超 \(thresholdDesc)）"
        }
        return "\(base)（采样于 \(timeText)）"
    }

    var body: some View {
        let rowFreshness = freshness

        HStack(spacing: 6) {
            Circle()
                .fill(row.healthLevel.color)
                .frame(width: 7, height: 7)

            nodeRowStarButton(nodeName: row.nodeName, isStarred: isStarred, action: onToggleStar)

            if isGroupSwitchable && !isCurrent {
                Button(action: onSelect) {
                    rowContent(isStale: rowFreshness.isStale)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isGroupSwitching)
                .onHover { isHovered = $0 }
                .help(rowHelpText)
            } else {
                rowContent(isStale: rowFreshness.isStale)
                    .help(rowHelpText)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(nodeRowBackground(isCurrent: isCurrent, isHighlighted: isSwitchingThisRow || (canSwitch && isHovered)))
    }

    private func rowContent(isStale: Bool) -> some View {
        HStack(spacing: 6) {
            nodeRowTitle(row.nodeName, isCurrent: isCurrent)

            Spacer(minLength: 4)

            miniSampleBar(samples: row.recentSamples, slowThresholdMs: slowThresholdMs)
                .opacity(isStale ? 0.55 : 1.0)

            if isSwitchingThisRow {
                VStack(alignment: .trailing, spacing: 1) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("切换中")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: 50, alignment: .trailing)
            } else {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(row.healthLevel == .unknown ? "—" : "\(row.healthScore)")
                        .font(.system(size: 11.5, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(row.healthLevel == .unknown ? Color.secondary : row.healthLevel.color)
                    Text(row.p50Ms.map { "\($0)ms" } ?? (row.healthLevel == .unknown ? "待测" : "超时"))
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 50, alignment: .trailing)
                .opacity(isStale ? 0.55 : 1.0)
            }
        }
    }

    private func miniSampleBar(samples: [ProbeSample], slowThresholdMs: Int) -> some View {
        let recent = Array(samples.suffix(12))
        let missing = max(0, 12 - recent.count)

        return HStack(spacing: 1.5) {
            ForEach(0..<missing, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.secondary.opacity(0.14))
                    .frame(width: 3, height: 10)
            }
            ForEach(Array(recent.enumerated()), id: \.offset) { _, sample in
                RoundedRectangle(cornerRadius: 1)
                    .fill(UIFormatters.sampleBarColor(for: sample, slowThresholdMs: slowThresholdMs))
                    .frame(width: 3, height: sample.isSuccess ? 10 : 7)
            }
        }
        .frame(width: 53, alignment: .trailing)
    }
}

private struct OverallNodeRowView: View {
    let row: NodeOverallSummary
    let enabledProfiles: [ProbeProfile]
    let staleThresholdSeconds: TimeInterval
    let referenceDate: Date
    let isCurrent: Bool
    let isStarred: Bool
    let isGroupSwitchable: Bool
    let activeSwitchingNode: String?
    let onToggleStar: () -> Void
    let onSelect: () -> Void

    @State private var isHovered = false

    private var isGroupSwitching: Bool {
        activeSwitchingNode != nil
    }

    private var isSwitchingThisRow: Bool {
        activeSwitchingNode == row.nodeName
    }

    private var canSwitch: Bool {
        isGroupSwitchable && !isCurrent && !isGroupSwitching
    }

    private var freshness: OverallSampleFreshness {
        SampleFreshnessEvaluator.evaluateOverall(
            row,
            enabledProfileIds: enabledProfiles.map(\.id),
            thresholdSeconds: staleThresholdSeconds,
            at: referenceDate
        )
    }

    private func rowHelpText(for rowFreshness: OverallSampleFreshness) -> String {
        let base: String
        if isSwitchingThisRow {
            base = "正在切换至 \(row.nodeName)…"
        } else if isCurrent {
            base = "当前正在使用此节点"
        } else if !isGroupSwitchable {
            base = "自动测速组仅监控，不可手动切线"
        } else {
            base = "点击一键切换至 \(row.nodeName)"
        }
        switch rowFreshness.state {
        case .noData:
            return base
        case .fresh:
            if let latest = rowFreshness.latestSampleAt {
                return "\(base)（最新采样于 \(SampleFreshnessEvaluator.detailedTimeString(latest))）"
            }
            return base
        case .partiallyStale(let staleCount, let totalCount):
            let oldest = rowFreshness.oldestScoredSampleAt.map { SampleFreshnessEvaluator.detailedTimeString($0) } ?? "—"
            let latest = rowFreshness.latestSampleAt.map { SampleFreshnessEvaluator.detailedTimeString($0) } ?? "—"
            return "\(base)（部分陈旧 \(staleCount)/\(totalCount)，最旧 \(oldest)，最新 \(latest)）"
        case .allStale:
            let oldest = rowFreshness.oldestScoredSampleAt.map { SampleFreshnessEvaluator.detailedTimeString($0) } ?? "—"
            let latest = rowFreshness.latestSampleAt.map { SampleFreshnessEvaluator.detailedTimeString($0) } ?? "—"
            return "\(base)（全部场景陈旧，最旧 \(oldest)，最新 \(latest)）"
        }
    }

    private func chipHelpText(profile: ProbeProfile, freshness: OverallSampleFreshness) -> String {
        guard let sampleAt = freshness.perProfileLatestAt[profile.id] else {
            return "「\(profile.name)」待测"
        }
        let timeText = SampleFreshnessEvaluator.detailedTimeString(sampleAt)
        return freshness.staleProfileIds.contains(profile.id)
            ? "「\(profile.name)」采样于 \(timeText)（已过期）"
            : "「\(profile.name)」采样于 \(timeText)"
    }

    var body: some View {
        let rowFreshness = freshness

        HStack(spacing: 6) {
            Circle()
                .fill(row.overallLevel.color)
                .frame(width: 7, height: 7)

            nodeRowStarButton(nodeName: row.nodeName, isStarred: isStarred, action: onToggleStar)

            if isGroupSwitchable && !isCurrent {
                Button(action: onSelect) {
                    rowContent(freshness: rowFreshness)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isGroupSwitching)
                .onHover { isHovered = $0 }
                .help(rowHelpText(for: rowFreshness))
            } else {
                rowContent(freshness: rowFreshness)
                    .help(rowHelpText(for: rowFreshness))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(nodeRowBackground(isCurrent: isCurrent, isHighlighted: isSwitchingThisRow || (canSwitch && isHovered)))
    }

    private func rowContent(freshness rowFreshness: OverallSampleFreshness) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                nodeRowTitle(row.nodeName, isCurrent: isCurrent)
                Spacer(minLength: 4)
                if isSwitchingThisRow {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 28, alignment: .trailing)
                } else {
                    Text(row.overallLevel == .unknown ? "—" : "\(row.overallScore)")
                        .font(.system(size: 12, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(row.overallLevel == .unknown ? Color.secondary : row.overallLevel.color)
                        .frame(width: 28, alignment: .trailing)
                        .opacity(rowFreshness.state == .allStale ? 0.55 : 1.0)
                }
            }

            if !enabledProfiles.isEmpty {
                HStack(spacing: 4) {
                    ForEach(enabledProfiles.prefix(4)) { profile in
                        let metric = row.perProfileMetrics[profile.id]
                        let level = metric?.healthLevel ?? .unknown
                        let value = level == .unknown ? "—" : "\(metric?.healthScore ?? 0)"
                        let isChipStale = rowFreshness.staleProfileIds.contains(profile.id)
                        HStack(spacing: 2) {
                            Text(UIFormatters.shortProfileTag(for: profile))
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(value)
                                .font(.system(size: 8.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(level == .unknown ? Color.secondary : level.color)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            (level == .unknown ? Color.secondary : level.color).opacity(0.11),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .opacity(isChipStale ? 0.50 : 1.0)
                        .help(chipHelpText(profile: profile, freshness: rowFreshness))
                    }
                    if enabledProfiles.count > 4 {
                        Text("+\(enabledProfiles.count - 4)")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
            }
        }
    }
}

private func nodeRowStarButton(nodeName: String, isStarred: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: isStarred ? "star.fill" : "star")
            .font(.system(size: 11))
            .foregroundStyle(isStarred ? Color.yellow : Color.secondary.opacity(0.65))
            .frame(width: 18, height: 18)
    }
    .buttonStyle(.plain)
    .help(isStarred ? "取消主力池星标" : "加入主力池")
}

private func nodeRowTitle(_ name: String, isCurrent: Bool) -> some View {
    HStack(spacing: 4) {
        Text(name)
            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(Color.primary)

        if isCurrent {
            Text("当前")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.15), in: Capsule())
                .fixedSize()
        }
    }
}

private func nodeRowBackground(isCurrent: Bool, isHighlighted: Bool) -> some View {
    let fillColor: Color
    let strokeColor: Color
    if isCurrent {
        fillColor = Color.accentColor.opacity(0.10)
        strokeColor = Color.accentColor.opacity(0.32)
    } else if isHighlighted {
        fillColor = Color.accentColor.opacity(0.08)
        strokeColor = Color.accentColor.opacity(0.28)
    } else {
        fillColor = Color.secondary.opacity(0.06)
        strokeColor = Color.clear
    }
    return RoundedRectangle(cornerRadius: 7)
        .fill(fillColor)
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(strokeColor, lineWidth: 0.75)
        )
}
