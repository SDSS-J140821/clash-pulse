<p align="center">
  <img src="Assets/AppIcon.svg" alt="ClashPulse" width="120">
</p>
<h1 align="center">ClashPulse</h1>
<p align="center"><strong>找到真正稳定的代理节点，而不只是测速最快的节点。</strong><br>Service-aware proxy stability monitor for macOS.</p>
<p align="center">
  <a href="https://github.com/SDSS-J140821/clash-pulse/releases"><strong>下载 macOS 应用</strong></a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#工作原理">工作原理</a> ·
  <a href="https://github.com/SDSS-J140821/clash-pulse/issues">反馈问题</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-147EFB" alt="Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white" alt="SwiftUI">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT">
</p>

## 为什么做 ClashPulse？

在使用 Skydive 时，我经常遇到 `Slow Connect`：代理软件里明明有不少延迟很低的节点，实际连接服务时却时快时慢。

一次测速只能说明那个时刻的网络状况。一个延迟 80 ms 的节点，如果偶尔突然飙升或超时，未必比一个始终保持 150 ms 的节点更好用。不同服务走同一条线路时，体验也可能截然不同。

因此，我希望有一个小工具，持续测量代理节点到指定服务的连接表现，让我直观地了解一段时间内的延迟、抖动、成功率与稳定性，从而选出更适合日常使用的线路。

**ClashPulse** 就是为这个问题而做的。它是基于 SwiftUI 的原生 macOS 菜单栏应用，作为 [Clash Party](https://github.com/mihomo-party-org/clash-party) / [Mihomo](https://github.com/MetaCubeX/mihomo) 的伴生工具运行，不需要替换现有代理客户端。

## 界面预览

| 单服务视图 | 综合视图 |
|:---:|:---:|
| <img src="Assets/README-dashboard.png" alt="单服务视图：当前节点的延迟样本、P50/P95、成功率和节点排名"> | <img src="Assets/README-overview.png" alt="综合视图：多服务评分、短板服务和节点排名"> |
| 针对一个目标服务判断节点质量。 | 综合比较多个目标服务的表现。 |

> 使用真实 SwiftUI 界面离线渲染，展示的是合成的演示节点和采样数据，不代表实际测速结果。

## 核心功能

- **按服务探测**：内置 OpenAI、Antigravity、Claude、GitHub、Gstatic 204 等探针；支持添加自定义 HTTP(S) 目标、调整慢速阈值并绑定策略组。
- **持续采样和健康评分**：记录采样走势、P50/P95 延迟、成功率和抖动，以综合评分识别稳定节点、长尾延迟和连续失败；同时标记过期样本。
- **独立与综合视图**：既能按一个服务查看节点排行，也能结合多服务平均表现及最弱服务，避免只为一个场景选择线路。
- **主力池与全量摸底**：星标常用节点，重点监控主力池；需要扩展候选时手动扫描全部节点。探测节奏根据活跃场景调整。
- **原生菜单栏与切线**：从菜单栏查看当前节点状态、手动切换 Selector 组节点；支持通知和按策略组独立启用的防抖自动切线，默认不启用自动切换。
- **本地控制器自动发现**：优先通过本机 Unix Socket 等方式发现 Mihomo 控制器，也可手动配置本地 HTTP/Unix Socket。

## 快速开始

### 下载使用

**系统要求：** macOS 14 或更高版本、Apple Silicon（arm64）。Intel Mac 暂未提供预编译版本。需要本机已有正在运行的 Clash Party 或可访问的 Mihomo External Controller。

1. 打开 [GitHub Releases](https://github.com/SDSS-J140821/clash-pulse/releases)，下载适用于 Apple Silicon 的 ZIP 压缩包。
2. 解压后将 `ClashPulse.app` 拖入「应用程序」，然后打开。
3. 确保 Clash Party 正在运行；ClashPulse 会尝试自动连接其本地控制器。如连接失败，可在设置中手动配置。
4. 从菜单栏点击 ClashPulse 图标，选择目标服务和策略组，使用「全量摸底」建立初始排行，并星标常用节点。等待积累足够的新样本后，再判断稳定性。

目前预编译应用使用临时（ad-hoc）签名，未经过 Apple 公证，首次打开时 macOS 可能发出安全提示。如果系统拒绝运行，请先确认下载自本项目官方 Release；也可以从源码自行构建。

### 从源码构建

需要 Swift 5.9+ 工具链（Xcode / Command Line Tools）。

```bash
git clone https://github.com/SDSS-J140821/clash-pulse.git
cd clash-pulse
bash scripts/build-app.sh
open dist/ClashPulse.app
```

## 工作原理

```mermaid
flowchart LR
    A["ClashPulse"] --> B["Mihomo 本地控制器"]
    B --> C["代理节点 A / B / C"]
    C --> D["目标服务"]
    D --> E["延迟样本聚合"]
    E --> A
```

ClashPulse 调用 Mihomo 的节点延迟探测接口，针对配置的目标 URL 周期性采样，再在本地聚合结果。不是传统的单次通用测速，也不需要提供 OpenAI 等服务的业务 API Key。

| 指标 | 含义 |
| --- | --- |
| P50 | 典型延迟：约一半成功采样的延迟低于该值。 |
| P95 | 长尾延迟：反映偶发慢连接的情况。 |
| 抖动（Jitter） | 相邻成功样本的延迟差异均值，越低通常越平稳。 |
| 成功率 | 滚动窗口内成功采样的比例。 |
| 健康分 | 结合成功率、P95 和抖动，并对连续失败额外扣分。 |

默认评分使用最近最多 20 个样本；内存中的采样历史最多保留 60 个样本且不超过 30 分钟，并非永久历史数据库。综合评分偏重表现最弱的服务。

**边界与隐私：** 探测结果用于评估代理到目标 URL 的连接质量，不能保证真实业务请求的性能，也不能替代对 API 响应速度、模型排队或业务错误的诊断。配置和采样处理在本地完成；探测本身会经由代理访问目标服务。只有主动手动切换节点或启用自动切线时，ClashPulse 才会向控制器发出切换请求。请勿将控制器接口或密钥暴露给不可信网络。

## 开发与测试

```bash
swift test

# 可选：本机 Clash Party 的只读连通性冒烟测试
CLASHPULSE_LIVE_SMOKE=1 swift test --filter LiveSmokeTests
```

项目采用 Swift Package，分别维护核心逻辑 `ClashPulseCore` 和界面 `ClashPulseApp`。

如果你也遇到过 Slow Connect 或对节点探测指标有建议，欢迎提交 [Issue](https://github.com/SDSS-J140821/clash-pulse/issues) 或 Pull Request。

## License

[MIT License](https://github.com/SDSS-J140821/clash-pulse/blob/main/LICENSE)
