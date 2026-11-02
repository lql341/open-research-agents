[English](living-todo.md) | **中文**

# Living TODO

更新：2026-11-07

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

## 状态 — 没有进行中的工作

v0.7 及之前计划内的内容全部交付并有测试覆盖（16/16 checkbox 已关闭）。当前没有待实现的
任务。再次接手这个仓库是为了**评估**，不是为了继续加功能：下一个里程碑取决于实测数据，
而不是代码量。

## 接下来（按此顺序）

1. **先定开放问题 #4 —— v0.6 之后的 Source 准入。** 建议：source 继续保持 `observe`
   模式（候选必须由人批准），直到有真实数据。这是策略决定，不是代码改动。
2. **在 OneFLOW 上真实跑 1–2 周**，不要加功能：

   ```bash
   cd ~/OneFLOW
   agentlab source github status         # 上一次轮询的健康度
   agentlab source github poll           # 只产生候选
   agentlab inbox                        # 今天需要人处理什么
   agentlab decisions                    # 已经决定过什么
   agentlab ticket list --json
   agentlab status
   ```

   每个批准的候选变成 ticket（`agentlab decide candidate:<id> --approve --workstream
   <ws>`），用 `agentlab run <ws> --ticket <id>` 运行，回复走
   `agentlab outbox add` → `agentlab outbox send`。
3. **把数字记下来**（每天候选数、批准/拒绝比、噪声占比、重试与 stale ticket 出现的频率）。
   记在一个短笔记里，不要写进本页。
4. **然后才设计 v0.8**（campaign、预算、auto-accept），并且基于这些数字。在 observe
   模式的精确度被测量并被人接受之前，不要实现 auto-accept。

## 已完成（附证据）

| 阶段 | 交付内容 | 提交 |
|---|---|---|
| v0.4.1 Source 与收件箱硬化 | 分页、403/429 时保留上次成功轮询、每线程一个候选、actor 解析、轮询健康度、inbox `--category/--since`、只读 `agentlab decisions` | `40bf4b2` |
| v0.5 Outbox 与 Channel | 持久化 `.agentlab/outbox/`、先写后发、GitHub 评论 Channel、receipt、退避重试不重复、撤回、失败在 `inbox`/`status` 可见 | `7c8f1f6` |
| v0.6 Ticket 执行 | `run --ticket`、授权与 stale 拒绝、`review`/`blocked`、每 ticket session、`runs[]` 记录、`TICKET_REQUIRED` | `69c794d` |
| v0.7 Workspace | `agentlab targets add\|list\|remove`、`agentlab inbox --workspace`、按 target 隔离的决定、严格只读聚合 | `c1d013c` |
| v0.1–v0.4 | 手动 worker/gate/report/repro、注意力收件箱、ticket 账本、observe 模式的 GitHub source | 更早的历史 |

细节在 [`docs/usage.zh-CN.md`](usage.zh-CN.md)、[`docs/workflow.zh-CN.md`](workflow.zh-CN.md)，
以及 `IMPLEMENTATION_PLAN.zh-CN.md` 各阶段的「当前实现」。不要在本页重复。

需要记住的迁移事项：

- 候选 id 为 `gh-<thread id>`；时间戳 id 时代的文件不会被复用（删除或重新轮询）。
- `source github poll --limit` 表示「处理 N 条后停止」（默认全部）。
- session 按 ticket（`agentlab-<ws>-<ticket>`）；工作树与分支仍按 workstream
  （`agentlab/<ws>`），因为 gate、scope 与 integration 都以 workstream 为键。
- `TICKET_REQUIRED` 默认 `0`；目标设为 `1` 时启用。

## 待决问题

1. **Outbox 范围 —— 仍开放。** 目前回复是 `--scope result|question`，没有确认（ack）类型。
   加之前先定：除非线程明确期待确认，否则确认就是噪声。
2. **run 是否必须带 ticket —— v0.6 已解决。** 默认 `TICKET_REQUIRED=0`，由目标启用。
3. **候选 actor —— 长期规则。** GitHub 通知不含 actor；URL 可用时从 issue/PR API 解析，
   否则保持 `unknown`。
4. **Source 准入 —— 已到期。** 计划里写「observe 到 v0.6」，而 v0.6 已完成。要么重申
   「observe 直到有实测证据」（推荐），要么允许自动建 ticket。在决定之前代码不动。
5. **多 target 状态 —— v0.7 已解决。** 仓库之外的一份显式注册表；不做全局扫描，
   也不在每个 target 复制状态。

## 如何接手

```bash
cd ~/open-research-agents
git pull --ff-only
agentlab doctor
bash tests/platform_smoke.sh        # 期望：192 passed, 0 failed
bash scripts/validate-harness.sh    # 期望：27 passed, 0 failed
bash scripts/demo-attention.sh      # 端到端注意力演示，不联网
```

按顺序阅读：

1. `docs/workflow.zh-CN.md` — 当前流程。
2. `docs/usage.zh-CN.md` — 每条命令与它维护的状态。
3. `IMPLEMENTATION_PLAN.zh-CN.md` 第 8 节 — 路线图与各阶段验收。
4. `platform/docs/target-pack-spec.zh-CN.md` — target 配置。
5. `targets/oneflow/README.zh-CN.md` — 当前 target。

如果确实要开始新阶段：先写测试，保持 smoke 全绿，并同时更新本页、
`IMPLEMENTATION_PLAN.zh-CN.md` 与 `docs/usage.zh-CN.md`。
