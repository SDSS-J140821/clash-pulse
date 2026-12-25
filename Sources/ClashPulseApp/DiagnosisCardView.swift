import ClashPulseCore
import SwiftUI

struct DiagnosisCardView: View {
    let viewModel: ClashPulseViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow

            switch viewModel.viewMode {
            case .profile:
                singleProfileContent
            case .overall:
                overallContent
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    private var headerRow: some View {
        let level: HealthLevel
        let score: Int?
        switch viewModel.viewMode {
        case .profile:
            let m = viewModel.currentProfileMetrics
            level = m?.healthLevel ?? .unknown
            score = (m != nil && m?.healthLevel != .unknown) ? m?.healthScore : nil
        case .overall:
            let s = viewModel.currentOverallSummary
            level = s?.overallLevel ?? .unknown
            score = (s != nil && s?.overallLevel != .unknown) ? s?.overallScore : nil
        }

        return HStack(spacing: 6) {
            Circle()
                .fill(level.color)
                .frame(width: 8, height: 8)

            Text(viewModel.currentNodeName ?? "无当前节点")
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(viewModel.currentNodeName ?? "")

            if viewModel.isUsingBoundGroupOverride, let group = viewModel.effectiveGroupName {
                Text(UIFormatters.compactNodeName(group, maxLength: 12))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 92)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary.opacity(0.8), in: Capsule())
                    .help("绑定策略组：\(group)")
            }

            if !viewModel.isEffectiveGroupSwitchable, viewModel.effectiveGroup != nil {
                Text("仅监控")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary.opacity(0.8), in: Capsule())
                    .fixedSize()
                    .help("自动测速组由 Mihomo 自动选线，仅支持监控与星标，不可手动切线")
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                if let score {
                    Text("\(score)")
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                    Text("·")
                        .font(.system(size: 10))
                        .opacity(0.65)
                }
                Text(level.shortLabel)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(level == .unknown ? Color.secondary : level.color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                (level == .unknown ? Color.secondary : level.color).opacity(0.14),
                in: Capsule()
            )
            .fixedSize()
            .layoutPriority(1)
        }
    }

    @ViewBuilder
    private var singleProfileContent: some View {
        let metrics = viewModel.currentProfileMetrics
        let threshold = viewModel.activeProfile?.slowThresholdMs ?? 800
        let samples = metrics?.recentSamples ?? []
        let freshness = viewModel.profileFreshness(for: metrics)

        if samples.isEmpty {
            Text("尚无采样数据，正在探测当前节点…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 14)
        } else {
            if let sampleDate = freshness.latestSampleAt {
                let thresholdDesc = SampleFreshnessEvaluator.thresholdDescription(
                    seconds: viewModel.sampleStaleThresholdSeconds
                )
                HStack(spacing: 4) {
                    Image(systemName: freshness.isStale ? "clock.badge.exclamationmark" : "clock")
                        .font(.system(size: 9.5))
                        .foregroundStyle(freshness.isStale ? Color.orange : Color.secondary)
                    Text(
                        freshness.isStale
                            ? "陈旧 · 采样于 \(SampleFreshnessEvaluator.shortTimeString(sampleDate))"
                            : "采样于 \(SampleFreshnessEvaluator.shortTimeString(sampleDate))"
                    )
                    .font(.system(size: 9.5, weight: freshness.isStale ? .medium : .regular))
                    .foregroundStyle(freshness.isStale ? Color.orange : Color.secondary)
                    Spacer()
                }
                .help(
                    freshness.isStale
                        ? "最新样本于 \(SampleFreshnessEvaluator.detailedTimeString(sampleDate))，已超过阈值 \(thresholdDesc)"
                        : "最新样本于 \(SampleFreshnessEvaluator.detailedTimeString(sampleDate))（陈旧阈值 \(thresholdDesc)）"
                )
            }

            sparklineChart(samples: samples, slowThresholdMs: threshold)
                .frame(height: 36)
                .opacity(freshness.isStale ? 0.65 : 1.0)

            HStack(spacing: 6) {
                metricTile(
                    title: "P50",
                    value: metrics?.p50Ms.map { "\($0) ms" } ?? "—"
                )
                metricTile(
                    title: "P95",
                    value: metrics?.p95Ms.map { "\($0) ms" } ?? "—",
                    highlightWarning: (metrics?.p95Ms ?? 0) > threshold
                )
                metricTile(
                    title: "成功率",
                    value: "\(Int((metrics?.successRate ?? 0) * 100))%",
                    highlightWarning: (metrics?.successRate ?? 1.0) < 0.8
                )
            }
            .opacity(freshness.isStale ? 0.65 : 1.0)
        }
    }

    private func sparklineChart(samples: [ProbeSample], slowThresholdMs: Int) -> some View {
        let maxLatency = samples.compactMap(\.latencyMs).max() ?? slowThresholdMs
        let scaleTop = Double(max(slowThresholdMs, maxLatency, 100))

        return HStack(alignment: .bottom, spacing: 2.5) {
            ForEach(Array(samples.suffix(20).enumerated()), id: \.offset) { _, sample in
                let barColor = UIFormatters.sampleBarColor(for: sample, slowThresholdMs: slowThresholdMs)
                if sample.isSuccess, let ms = sample.latencyMs {
                    let ratio = max(0.14, min(1.0, Double(ms) / scaleTop))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(barColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: CGFloat(ratio) * 34)
                        .help("\(ms) ms")
                } else {
                    VStack(spacing: 1) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(HealthLevel.bad.color.opacity(0.35))
                            .overlay(
                                RoundedRectangle(cornerRadius: 2)
                                    .strokeBorder(HealthLevel.bad.color, lineWidth: 0.75)
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                        Circle()
                            .fill(HealthLevel.bad.color)
                            .frame(width: 3, height: 3)
                    }
                    .help(sample.error ?? "探测失败")
                }
            }
        }
    }

    private func metricTile(title: String, value: String, highlightWarning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(highlightWarning ? HealthLevel.bad.color : Color.primary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var overallContent: some View {
        let enabled = viewModel.enabledProfiles
        let summary = viewModel.currentOverallSummary
        let freshness = viewModel.overallFreshness(for: summary)
        let thresholdDesc = SampleFreshnessEvaluator.thresholdDescription(
            seconds: viewModel.sampleStaleThresholdSeconds
        )

        if enabled.isEmpty {
            Text("当前未启用任何探针场景，请在设置中开启。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
        } else {
            let bottleneckName: String? = {
                guard let bottleneckId = summary?.bottleneckProfileId,
                      summary?.overallLevel != .unknown else {
                    return nil
                }
                return enabled.first(where: { $0.id == bottleneckId })?.name
            }()

            VStack(spacing: 5) {
                if bottleneckName != nil || freshness.state != .noData {
                    HStack(spacing: 6) {
                        if let bottleneckName {
                            HStack(spacing: 4) {
                                Image(systemName: "gauge.with.dots.needle.33percent")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                Text("木桶短板：\(bottleneckName)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .help("木桶短板：\(bottleneckName)")
                        }
                        Spacer(minLength: 4)
                        overallFreshnessLabel(freshness: freshness, thresholdDesc: thresholdDesc)
                            .layoutPriority(1)
                    }
                }

                if enabled.count > 4 {
                    ScrollView {
                        VStack(spacing: 5) {
                            ForEach(enabled) { profile in
                                let metric = summary?.perProfileMetrics[profile.id]
                                overallProfileBar(
                                    profile: profile,
                                    metric: metric,
                                    isStale: freshness.staleProfileIds.contains(profile.id),
                                    sampleAt: freshness.perProfileLatestAt[profile.id]
                                )
                            }
                        }
                    }
                    .frame(height: min(140, CGFloat(enabled.count) * 21))
                } else {
                    ForEach(enabled) { profile in
                        let metric = summary?.perProfileMetrics[profile.id]
                        overallProfileBar(
                            profile: profile,
                            metric: metric,
                            isStale: freshness.staleProfileIds.contains(profile.id),
                            sampleAt: freshness.perProfileLatestAt[profile.id]
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func overallFreshnessLabel(
        freshness: OverallSampleFreshness,
        thresholdDesc: String
    ) -> some View {
        switch freshness.state {
        case .noData:
            EmptyView()
        case .fresh:
            if let latest = freshness.latestSampleAt {
                Text("采样于 \(SampleFreshnessEvaluator.shortTimeString(latest))")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(
                        "参与评分场景均在阈值 \(thresholdDesc) 内（最新 \(SampleFreshnessEvaluator.detailedTimeString(latest))）"
                    )
            }
        case .partiallyStale(let staleCount, let totalCount):
            if let oldest = freshness.oldestScoredSampleAt {
                let latestText = freshness.latestSampleAt.map { SampleFreshnessEvaluator.detailedTimeString($0) } ?? "—"
                Text("部分陈旧 \(staleCount)/\(totalCount) · 最旧 \(SampleFreshnessEvaluator.shortTimeString(oldest))")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize()
                    .help(
                        "参与评分的 \(totalCount) 个场景中有 \(staleCount) 个超过阈值 \(thresholdDesc)（最旧 \(SampleFreshnessEvaluator.detailedTimeString(oldest))，最新 \(latestText)）"
                    )
            }
        case .allStale:
            if let latest = freshness.latestSampleAt {
                let oldestText = freshness.oldestScoredSampleAt.map { SampleFreshnessEvaluator.detailedTimeString($0) } ?? "—"
                Text("陈旧 · \(SampleFreshnessEvaluator.shortTimeString(latest))")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize()
                    .help(
                        "全部参与评分的场景已超过阈值 \(thresholdDesc)（最旧 \(oldestText)，最新 \(SampleFreshnessEvaluator.detailedTimeString(latest))）"
                    )
            }
        }
    }

    private func overallProfileBar(
        profile: ProbeProfile,
        metric: NodeProfileMetrics?,
        isStale: Bool,
        sampleAt: Date?
    ) -> some View {
        let level = metric?.healthLevel ?? .unknown
        let score = level == .unknown ? 0 : (metric?.healthScore ?? 0)
        let latencyText: String = {
            guard let metric, metric.healthLevel != .unknown else { return "待测" }
            if let p50 = metric.p50Ms {
                return "\(p50)ms"
            }
            return "超时"
        }()
        let barHelp: String = {
            guard let sampleAt else {
                return "「\(profile.name)」暂无采样"
            }
            let timeText = SampleFreshnessEvaluator.detailedTimeString(sampleAt)
            return isStale
                ? "「\(profile.name)」采样于 \(timeText)（已过期）"
                : "「\(profile.name)」采样于 \(timeText)"
        }()

        return HStack(spacing: 8) {
            Text(profile.name)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.16))
                    if level != .unknown {
                        Capsule()
                            .fill(level.color)
                            .frame(width: max(4, geo.size.width * CGFloat(score) / 100.0))
                    }
                }
            }
            .frame(height: 6)
            .opacity(isStale ? 0.50 : 1.0)

            Text(latencyText)
                .font(.system(size: 10))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .trailing)
                .opacity(isStale ? 0.50 : 1.0)

            Text(level == .unknown ? "—" : "\(score)")
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(level == .unknown ? Color.secondary : level.color)
                .frame(width: 24, alignment: .trailing)
                .opacity(isStale ? 0.50 : 1.0)
        }
        .help(barHelp)
    }
}
