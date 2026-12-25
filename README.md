# ClashPulse

> 面向 macOS 的 **SwiftUI 原生** Clash Party 伴生小工具：按目标服务（OpenAI、Antigravity、Skydive 等）持续监控代理节点延迟、抖动与稳定性，告别 `Slow Connect` 与盲选节点。

## 为什么做这个工具？

- **零侵入对接 Clash Party**：[Clash Party (mihomo-party)](https://github.com/mihomo-party-org/clash-party) 基于 Mihomo 内核开源，原生暴露本地 External Controller API（HTTP / Unix Socket）。使用 SwiftUI 原生菜单栏伴生工具即可无缝监控与切线，不影响 Clash Party 官方更新。
- **专治“204 测速快，实际服务 Slow Connect”**：通过 Mihomo 代理直测任意目标服务的轻量 HTTPS 握手/首包耗时（无需服务端配合、不消耗 API 额度），结合滑动窗口计算 **成功率 + P95 长尾延迟 + 抖动**，精准识别针对每个目标服务最稳的线路。

## 核心能力（MVP V1.0）

1. **多场景探针（Probe Profiles）**：内置常用服务预设（OpenAI、Antigravity、GitHub、Gstatic 204），支持自由添加自定义目标（如 Skydive 或任意 API 域名），并可绑定对应策略组。
2. **单场景 + 综合双视角**：可单独查看某个服务的最优节点，也可切到「综合」视图按木桶短板评分找出“全都不卡”的全能主力节点。
3. **分级探测防风控**：支持星标主力节点池高频监控 + 非活跃场景自动降频，兼顾实时性与安全性。
4. **原生菜单栏体验**：SwiftUI `MenuBarExtra` 常驻，一眼看状态、单击即切线，支持劣化系统通知与可选防抖自动切线。

## 快速使用（macOS 14+）

确保本机 **Clash Party** 正在运行（ClashPulse 会自动发现其本地 Mihomo Unix Socket，无需手动开启外部控制端口）：

```bash
# 打包并生成可双击运行的 macOS 菜单栏应用
bash scripts/build-app.sh

# 启动应用（或直接在 Finder 中双击 dist/ClashPulse.app）
open dist/ClashPulse.app
```

### 运行测试
```bash
swift test
# 可选：针对本机正在运行的 Clash Party 做只读连通冒烟测试（不会切换当前节点）
CLASHPULSE_LIVE_SMOKE=1 swift test --filter LiveSmokeTests
```

## 文档导航

- [产品需求文档 (PRD v0.2)](./docs/PRD.md)

## 当前状态

- `V1.0 MVP`：已完成核心引擎、SwiftUI 原生 `MenuBarExtra` 界面、多场景探针、劣化预警与防抖自动切线，全部 42 项单测与独立盲审修复均已通过。
