# 指标口径说明

> 适用范围：登录、单聊（Direct）、GM 群组消息、频道大群四类场景
> 阅读建议：执行压测前先读本文，明确"看哪些指标、口径是什么、主结论怎么下"。

## 1. 为什么 IM 压测需要专门的指标口径

IM 性能测试与普通 HTTP 接口压测不同。普通接口压测只看请求成功率和响应时间通常已经足够，但 IM 消息场景还必须验证：

- 消息是否成功创建。
- 接收端是否收到 WebSocket 事件。
- 接收延迟是否满足体验要求。
- 是否存在漏接、慢接、WebSocket 连接不足。

因此，本工具的指标口径分为五层：

```text
登录指标 + 发送接口指标 + WebSocket 事件指标 + 接收延迟指标 + 工具错误指标
```

## 2. 指标采集来源（改造与指标的对应关系）

| 改造 | 指标收益 |
| --- | --- |
| Nginx 代理采集（`monitoring/nginx-perf/`） | 获取 HTTP 请求数、状态码、响应时间、TPS |
| `/api/v4/posts` 单独汇总 | 提取消息发送核心接口指标 |
| 接收延迟埋点（`recordReceiverLatency`） | 获取 WebSocket 消息到达延迟 |
| `ltagent-status.csv` | 获取用户数、连接数、错误数、事件数 |
| 错误 Top 统计 | 快速定位常见异常 |

## 3. 各场景主指标

### 3.1 S01 登录

| 指标 | 说明 |
| --- | --- |
| 登录请求数 | `/api/v4/users/login` 请求总数 |
| 登录成功率 | HTTP 200 占比 |
| 登录 P95/P99 | 登录接口响应时间分位值 |
| 401 数量 | 账号密码或用户状态异常 |
| 499 数量 | 客户端提前关闭或超时 |
| `actual_users` | 实际登录用户数 |
| `loadtest_errors` | 登录动作错误 |

> 登录场景**不统计接收延迟**——不发消息，不生成 `receiver-latency.csv` 属正常现象。

### 3.2 S02/S03 消息场景

| 指标 | 说明 |
| --- | --- |
| `/api/v4/posts` 请求数 | 发消息请求数量 |
| `/api/v4/posts` 成功率 | HTTP 201 成功占比 |
| TPS | 发消息吞吐 |
| HTTP P95/P99 | 发消息接口响应时间 |
| 接收延迟 P95/P99 | WebSocket posted 事件到达延迟 |
| `ws_connections` | WebSocket 在线连接数 |
| `ws_posted_events` | 收到的 posted 事件数 |
| `ws_missed_events` | 工具统计的 missed events |
| `loadtest_errors` | 压测动作错误 |
| `http_timeouts` | HTTP 请求超时 |

## 4. 指标口径定义

### 4.1 登录成功率

统计对象：`POST /api/v4/users/login`

```text
登录成功率 = 登录成功数 / 登录请求总数
```

### 4.2 消息接口成功率

统计对象：`POST /api/v4/posts`，成功状态为 `HTTP 201`。

> ⚠️ **HTTP 201 只表示服务端创建消息成功，不表示接收端已经收到。**
> 接收侧证据必须看接收延迟与 posted 事件数。

### 4.3 HTTP P95/P99

- P95：95% 请求响应时间小于等于该值。
- P99：99% 请求响应时间小于等于该值。

登录场景看登录接口 P95/P99；消息场景看 `/api/v4/posts` P95/P99。

### 4.4 WebSocket 到达率与消息丢失率

用于判断消息事件是否按预期到达，需结合以下数据综合判断：

- 成功发送消息数。
- 理论接收人数（单聊每条消息理论 posted 事件数通常为 2）。
- `ws_posted_events`。
- `ws_missed_events`。
- `receiver-latency.csv` 样本数。

口径定义：

```text
在线到达率 = 1 − ws_missed_events / ws_posted_events
消息丢失率 = ws_missed_events / ws_posted_events
```

两者共享 `ltagent-status.csv` 数据源：`ws_posted_events` 为服务端扇出推送的事件总数，`ws_missed_events` 为各连接按序号缺口累计的未收到事件数（含超时、断连），可反映 WebSocket 扇出链路的丢失。到达率仅覆盖在线期间，断连期间的未接收由离线补偿专项场景单独度量（见 4.7）。

产物文件：

```text
arrive-rate-summary.txt
```

汇总命令：

```bash
"$LT_ROOT/scripts/summarize_arrive_rate.sh" "$RUN_DIR/ltagent-status.csv"
```

汇总输出示例（S02 直连 100 用户轮次，missed 为 0；更大规模频道场景下方易暴露非零值）：

![在线到达率汇总输出](assets/fig5-2-arrive-rate-summary.png)

### 4.5 接收延迟 P95/P99

```text
接收延迟 = WebSocket 收到 posted 事件时间 - 消息发送时间
```

产物文件：

```text
receiver-latency.csv
receiver-latency-summary.txt
```

汇总命令：

```bash
"$LT_ROOT/scripts/summarize_receiver_latency.sh" "$RUN_DIR/receiver-latency.csv"
```

> 实战参考（单节点 8C16G 环境，详见 [BENCHMARKS.md](BENCHMARKS.md)）：频道大群 500 在线/40 人发送时，接口 P95 266ms、接收延迟 P95 321ms——接收延迟与接口耗时同量级属正常；若接收延迟显著大于接口耗时（如数倍），应怀疑 WS 推送链路。

S02 直连 100 用户轮次实测输出（样本数 45161，平均 78.7ms，P50/P95/P99 分别为 32.4/243.1/463.0ms）：

![S02 直连场景接收延迟分布汇总输出](assets/fig5-3-receiver-latency-summary-s02.png)

### 4.6 消息乱序检测

`check_message_order.sh` 基于 `receiver-latency.csv` 判定同一接收方的消息顺序，两种口径：

| 模式 | 前提 | 精度 |
| --- | --- | --- |
| 精确判定 | 结果文件含 `send_unix_nano` 埋点列 | 按发送时间戳精确排序 |
| fallback 推算 | 结果文件缺 `send_unix_nano` 列 | `epoch × 1000 − latency_ms` 反推发送时间 |

> 注意：fallback 模式下 `epoch` 为秒级精度，同一秒内多条消息的先后关系由延迟波动决定，**乱序率会虚高，结果仅作粗略参考**；精确判定需结果文件包含 `send_unix_nano` 列（埋点已在源码中实现，重新编译 ltagent 后产出）。

产物文件：

```text
message-order-check.txt
```

检测命令：

```bash
"$LT_ROOT/scripts/check_message_order.sh" "$RUN_DIR/receiver-latency.csv"
```

检测输出示例（fallback 推算模式）：

![消息乱序检测汇总输出](assets/fig5-4-message-order-check.png)

### 4.7 离线消息补偿

以"断连窗口内消息在重连后是否重现"为判据，验证模拟客户端断连重连后的补拉行为。`run_offline_compensation_full.sh` 在压测窗口内对选定比例用户执行 WebSocket 断连（按连接字节特征识别 WS 上游连接，per-port REJECT 与 SYN 阻断叠加周期性补断，确保断连持续整个窗口），窗口结束后恢复连接；`verify_offline_compensation.sh` 产出四项指标：

| 指标 | 口径 |
| --- | --- |
| 补拉完整性 | 重连后重现的断连窗口消息数 / 断连窗口唯一消息数 |
| 补拉延迟 P99 | 断连消息重现时刻与重连时刻之差的分位值（依赖 `send_unix_nano`） |
| 补拉乱序率 | 补拉消息的顺序判定（依赖 `send_unix_nano`） |
| 消息重复率 | 重连后重复接收的消息占比（对照结构基线） |

执行与验证命令：

```bash
"$LT_ROOT/scripts/run_offline_compensation_full.sh"   # 全流程（压测 + 断连控制 + 校验）
"$LT_ROOT/scripts/verify_offline_compensation.sh" "$RUN_DIR"   # 仅校验已有轮次
```

验证输出示例（实测中 ltagent 重连后未发起补拉，补拉完整性为 0——反映的是模拟客户端当前的行为边界；服务端面向真实客户端的离线补拉能力不在本场景覆盖范围内）：

![离线消息补偿场景验证输出](assets/fig5-5-offline-compensation-check.png)

离线补偿指标由 `append_offline_summary.sh` 幂等追加到 `post-summary.txt`（重复执行不累积）。

### 4.8 499 / timeout / loadtest_errors

| 指标 | 含义 |
| --- | --- |
| HTTP 499 | 客户端在服务端响应前关闭连接 |
| timeout | 客户端等待服务端响应超时 |
| `loadtest_errors` | 工具执行 action 时发生错误 |

这些指标不应孤立解释，需要结合 `console.log` 和接口分布分析（见 [TROUBLESHOOTING.md](TROUBLESHOOTING.md)）。

## 5. 口径使用的两个常见误区

### 5.1 整体 HTTP 成功率 ≠ 业务接口成功率

整体 HTTP 汇总包含登录、初始化、WebSocket 101、频道检查等全部请求；业务接口汇总只看 `/api/v4/posts`。两者不一致是预期现象。

```text
消息场景主结论应以 /api/v4/posts 和接收延迟为主。
```

### 5.2 接收延迟文件为空的判断

- 登录场景为空：**正常**。
- 消息场景为空：**异常**，排查：

```bash
echo "$LT_RECEIVER_LATENCY_FILE"
ls -lh "$RUN_DIR/receiver-latency.csv"
strings bin/ltagent | grep 'send_unix_nano'
```

### 5.3 posted events 与理论值不一致

需检查：是否包含发送者回显、是否包含窗口外消息、是否有排空阶段、是否有解析失败、是否有 WebSocket 断连。

## 6. 报告输出模板

复用本口径时，建议报告固定输出以下表格：

| 场景 | 请求数 | 成功率 | TPS | HTTP P95 | HTTP P99 | 接收 P95 | 接收 P99 | 错误 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 登录 |  |  |  |  |  | 不适用 | 不适用 |  |
| 单聊 |  |  |  |  |  |  |  |  |
| GM |  |  |  |  |  |  |  |  |
| 频道大群 |  |  |  |  |  |  |  |  |

报告中应明确：

- 哪些指标是主结论。
- 哪些指标只是辅助排障。
- 哪些场景未执行或证据不足。
- **不将局部专项通过扩大为整体通过。**
