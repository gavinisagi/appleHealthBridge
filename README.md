# HealthRelay

独立的本地 iPhone 工程，读取已授权的 HealthKit 样本。产品以 Asia/Shanghai 每日 09:00 划分结算窗口。样本按开始时间归属，包含窗口起点，排除终点。首版目标是一次提交一个完整窗口。

## 构建

使用 Xcode 和 iOS SDK。工程没有第三方依赖。真机安装时请选择自己的开发团队和唯一 Bundle ID，并配置 HealthKit 签名能力。无需签名的 Debug 构建命令如下。

    xcodebuild -project HealthRelay.xcodeproj -scheme HealthRelay -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath /tmp/HealthRelayDerivedData CODE_SIGNING_ALLOWED=NO build

## 两条读取路径

| | 手动复制 | 同步上传 |
|---|---|---|
| 窗口 | 最近已结束的上海 09:00 窗口，按样本开始时间显式过滤。09:00 前取昨天结束的窗口 | 每个接收 URL、每类数据保存独立锚点，无日期谓词。以设备当前日历的自然日限制成功同步次数 |
| 格式 | 本地剪贴板，含 windowStart、windowEndExclusive、batches；跳过空类型，deleted 为空。无需 URL | 每次 HTTPS POST 一类的一页，最多 500 项，正文仅含 type、records、deleted，无窗口标识 |
| 失败与重试 | 再点按钮重新查询，全部为空时只提示，无网络请求 | 最终响应 URL 匹配且返回 2xx 后保存该页锚点。失败时保留此前成功页，下次触发可重读未确认页。没有持久化整窗请求或定时退避重试 |

同步由按钮、启动或回到活跃状态触发。界面每分钟刷新窗口标签。真机准点后台执行尚待验证。接收、消费、故障恢复、日报和推送仍待端到端验收。

## 遛娃候选

设备观测保留步行区间、各来源步数及同期心率。重叠来源分别展示，避免重复计步。系统可给出候选时段、依据和“是否在遛娃？”的确认入口。只有本人确认才记作遛娃；否认或未回答均保留其状态。真实样本、导出和验证日志留在本机仓库之外。

首个规格见 docs/spec/001-daily-batch-idempotency.md。当前处于草案确认阶段。
