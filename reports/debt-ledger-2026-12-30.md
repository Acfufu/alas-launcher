# 技术债台账 · 2026-12-30

记录于补丁队列术语调研与 Applied-Upstream 探针落地（`scripts/check_patch_adoption.sh` + `.github/workflows/upstream-canary.yml`）收尾时；均为「有意不做、值得以后做」的项。

2027-01-01 更新：D-1 已清，D-3 改记为刻意限制（与 D-2 同类），本台账已无未清债务。

## D-2 摘补丁无自动闭环

- **现状**：`scripts/check_patch_adoption.sh` 为 advisory 探针（探测成功时恒 exit 0）；命中会写入 step summary、canary 失败 issue，绿色 run 时自动开启/刷新一条 `patch-adoption` 标签维护 Issue（2026-12-31 落地）；不会自动改 `patches/manifest.json` 或删除补丁文件。
- **影响**：退役补丁仍需人工确认 + 手工移除 + 重跑 `scripts/verify_patches.sh`。
- **建议**：刻意为之——自动改清单的风险大于收益（误判会静默丢热修）。维持「Issue 提醒 + 人工摘除」闭环即可。

## D-3 反向试应用为精确匹配，存在假阴性

- **现状**：`git apply --reverse --check` 是精确匹配；若上游以周边代码变动的方式合并了同一修复（上下文漂移），探针会漏报（false negative），但保证无假阳性。
- **影响**：已被上游采纳的补丁可能长期滞留 `patches/`，只能靠 canary 失败或人工发现。
- **建议**：可改为 hunk 级覆盖率启发式（按补丁块内容匹配比例），复杂度更高；等真实漏报出现后再投入。
- **裁定（2027-01-01）**：改记为刻意限制——保留精确匹配（零假阳性优先）；真实漏报出现后再评估 hunk 级弱匹配，不再计为未清债务。

## 已清事项（2026-12-31）

- **D-1 补丁机制命名漂移**：拍板选①全统一并落地 `43cf61d`——`UpdatesView` 3 键 UI 改「Patch Series / 补丁序列 / 補丁序列 / パッチシリーズ」，`Localizable.xcstrings` 同步改名（zh-Hans / zh-Hant / ja）；`patch_bundle` 代码快照语义不动；`Queued / Queue is empty` 属调度队列无关。
