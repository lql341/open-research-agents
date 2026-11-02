[English](living-todo.md) | **中文**

# Living TODO

更新：2026-11-06

本页是平台仓库的短期交接。长期计划见
[`IMPLEMENTATION_PLAN.zh-CN.md`](../IMPLEMENTATION_PLAN.zh-CN.md)。本页记录当前在做什么、
接下来做什么，以及哪些决定尚未确定。

## 基线

```text
平台        main，192 项 smoke / 27 项 harness
目标        OneFLOW（本地 dev），已安装 .agentlab
Source 身份 lql341-agent，通过 gh-agent
真人身份    lql341（请求者与审批者）
```

## 现在 — v0.4.1 Source 与收件箱硬化（已完成）

目标：在增加对外通信之前，让注意力闭环达到可日常使用的可靠度。六项全部完成并有 smoke 覆盖；
下一阶段是 v0.5。

- [x] Source 分页与限流：超过 100 条通知、HTTP 403/429、部分失败。保留上一次成功轮询状态。
- [x] 候选详情：尽可能解析 actor，保留 thread/subject 标识，避免轻微更新产生新候选。
- [x] Source 健康：在 `sources/github.json` 记录最近错误、连续失败次数和上次成功轮询；
      在 `source status` 中显示。
- [x] 收件箱过滤：`--category`、`--since`，`--json` 输出包含 decision 和 ticket id。
      `fyi` 仍默认隐藏。
- [x] 决策审计：只读的 `agentlab decisions` 视图，读取 `.agentlab/decisions/`；不新增状态。
- [x] 测试：分页、429、候选更新、decision 列表。

实现说明：

- 候选 id 改为 `gh-<thread id>`（原为 `gh-<thread>-<timestamp>`），旧候选文件不再复用；
  删除旧文件或重新轮询。
- `--limit` 现在是「处理 N 条后停止」，默认不限制。
- actor 解析对每个变化的 issue/PR 调用一次 `gh api`；`--input` fixture 跳过，保持离线可复现。
- 没有时间戳的条目在 `inbox --since` 下保留，而不是被丢弃。

验收：smoke 覆盖——重复轮询不产生重复候选；限流轮询以非零码退出，同时保留上次
计数与 `last_ok`；inbox 过滤结果与 `--json` 一致。

## 下一步 — v0.5 Outbox 与 Channel（已完成）

- [x] 持久化 outbox，位于 `.agentlab/outbox/`（JSON 记录；量级还不需要 SQLite）。
- [x] 第一个 Channel：通过 `GITHUB_CLI` 发送 GitHub issue/PR 评论。
- [x] Receipt：sent、failed、retrying、withdrawn；退避重试。
- [x] 每个 ticket/thread 默认只回复一次，除非新 decision 明确要求（新决定后加 `--force`）。
- [x] 不自动合并、不主动评论、不以真人身份发言。

实现说明：

- `.agentlab/outbox/<id>.json` 含 `status`、`attempts`、`next_attempt_at`、
  `receipt`、`last_error`；id 为 `ob-<ticket>-<正文哈希>`，重复添加相同正文是幂等的。
- 先写后发：`queued -> sending -> sent`，因此发送中崩溃可见且可恢复。
- 重试会先读取线程评论；「已发出但未记下 receipt」会被沿用而不是重复发送。
- 批准候选时把线程（`repo`、`number`、`url`）写入 ticket；没有线程的 ticket 拒绝
  `outbox add`。
- 发送失败会成为收件箱条目 `outbox:<id>`（`ATTENTION_OUTBOX_FAILED`），并在
  `agentlab status` 中显示（`outbox=` 计数与每条错误）。

验收：smoke 覆盖——回复只发送一次；重试不产生重复评论；发送失败在 `inbox`/`status`
可见；已撤回的记录不会被发送。

## 然后 — v0.6 Ticket 执行（已完成）

- [x] `agentlab run <ws> --ticket <id>` 校验 ticket，置为 `running`，并把 ticket id 传给 worker。
- [x] worker 退出后，成功置 `review`，失败置 `blocked`；记录 commit、report 和 session。
- [x] 每 ticket 一个 session（替代每 workstream），支持 follow-up 恢复。
- [x] 恢复前做 policy revalidation；stale ticket 不能启动。
- [x] 测试：未授权拒绝、stale 拒绝、成功/失败状态转换。

实现说明：

- `run --ticket` 校验两次：`check` 在 preflight 之前（拒绝时不创建工作树），`start`
  在启动 worker 之前（任何可能中止的步骤都不会留下 `running`）。两者都在
  `scripts/ticket_run.py`。
- `finish` 记录 `runs[]`（`commit`、`report`、`session`、`log`、`rc`）并置
  `review`/`blocked`；中断记为 `blocked`、`rc=130`。
- session 为 `agentlab-<ws>-<ticket>`；工作树与分支仍为 `agentlab/<ws>`，因为 gate、
  scope 与 integration 都以 workstream 为键。这是对「每 ticket 工作区」唯一的有意偏离：
  真正的 per-ticket 工作区会改动 gate/integrate 契约，本阶段不允许。
- stale ticket 被拒绝时不写状态；`ticket revalidate` 记录 stale，`ticket authorize` 解除。
- 目标可用 `TICKET_REQUIRED=1` 选择启用；默认 `0` 保持手动流程。

验收：smoke 覆盖——未授权 ticket 不能运行；stale ticket 拒绝启动；失败的运行让 ticket
变 `blocked`；follow-up 恢复同一个 ticket 与 session。

## 后续

- v0.7（已完成）：多 target/workspace 注册表与跨 target 的统一收件箱。
  `agentlab targets add|list|remove`、`agentlab inbox --workspace`、按 target 隔离的决定、
  只读聚合、`AGENTLAB_TARGETS` 覆盖。注册表是仓库之外的一份纯路径列表，因此不属于任何
  target，一个 target 的 worker 也触及不到另一个。
- v0.8（未开始）：Campaign、预算，以及只对 observe 模式精确度经人测量并接受的规则开放
  auto-accept。这项仍以证据为前置条件：注意力与授权层需要先被日常使用。

## 待决问题

1. **Outbox 范围**：只发结果和问题，还是也发确认？当前默认应是结果和问题。
2. **run 是否强制 ticket**：v0.6 已解决——默认 `TICKET_REQUIRED=0`，目标设为 `1` 时启用；
   手动 workstream 流程不受影响。
3. **候选 actor**：GitHub notifications 不提供 actor。仅在 issue/comment API 可用时解析；否则保持 `unknown`。
4. **Source 准入**：保持 `observe` 到 v0.6；不自动创建 ticket。
5. **多 target 状态**：v0.7 已解决——仓库之外的一份显式注册表；不做全局扫描，
   也不在每个 target 里复制状态。

## 如何接手

```bash
cd ~/open-research-agents
git pull --ff-only
agentlab doctor
bash tests/platform_smoke.sh
bash scripts/validate-harness.sh
```

按顺序阅读：

1. `docs/workflow.zh-CN.md` — 当前流程。
2. `IMPLEMENTATION_PLAN.zh-CN.md` 第 8 节 — 路线图。
3. `platform/docs/target-pack-spec.zh-CN.md` — target 配置。
4. `targets/oneflow/README.zh-CN.md` — 当前 target。

然后选择 **现在** 下第一个未勾选项，先写测试，再实现，并更新本页。
v0.4.1 验收前不要开始 v0.5。

## 最近完成

- v0.1 手动 worker、gate、report、repro。
- v0.2 Attention Inbox。
- v0.3 Ticket 账本。
- v0.4 GitHub Source observe 模式；agent 账号通过 `gh-agent`。
- v0.4.1 Source/收件箱硬化：分页、限流、轮询健康度、每线程一个候选、inbox 过滤、
  `agentlab decisions`。
- v0.5 持久化 outbox：先写后发、GitHub 评论 Channel、receipt、退避重试不重复评论、
  撤回、失败可见。
- v0.6 ticket 执行：`run --ticket`、授权与 stale 拒绝、review/blocked 状态转换、
  每 ticket session、运行记录、`TICKET_REQUIRED`。
- v0.7 workspace：`agentlab targets`、`agentlab inbox --workspace`、按 target 隔离的
  决定、严格只读聚合。
- 安装器创建 `tickets/candidates/sources/decisions`；`update` 补充缺失 env key，不覆盖已有值。
- 一条命令的注意力演示（`scripts/demo-attention.sh`）。
