# 技术债台账 · 2026-12-30

记录于补丁队列术语调研与 Applied-Upstream 探针落地（`scripts/check_patch_adoption.sh` + `.github/workflows/upstream-canary.yml`）收尾时；均为「有意不做、值得以后做」的项。

## D-1 补丁机制命名漂移（series / queue / bundle）

- **现状**：三套词并存——主词「补丁序列 / patch series」（双语 README 术语对照已声明），UI 与旧文案用「补丁队列 / patch queue」，代码快照语义用 `patch_bundle`。
- **影响**：新贡献者需要术语表才能对齐；无功能性错误。
- **建议**：若要统一，涉及 `Sources/AlasApp`（UpdatesView 文案）与 `Sources/AlasApp/Localizable.xcstrings`（zh-Hans / zh-Hant / ja 三语门禁），需单独一轮拍板；短期以 README「术语对照」为准即可。

## D-2 摘补丁无自动闭环

- **现状**：`scripts/check_patch_adoption.sh` 为 advisory 探针（探测成功时恒 exit 0）；命中会写入 step summary、canary 失败 issue，绿色 run 时自动开启/刷新一条 `patch-adoption` 标签维护 Issue（2026-12-31 落地）；不会自动改 `patches/manifest.json` 或删除补丁文件。
- **影响**：退役补丁仍需人工确认 + 手工移除 + 重跑 `scripts/verify_patches.sh`。
- **建议**：刻意为之——自动改清单的风险大于收益（误判会静默丢热修）。维持「Issue 提醒 + 人工摘除」闭环即可。

## D-3 反向试应用为精确匹配，存在假阴性

- **现状**：`git apply --reverse --check` 是精确匹配；若上游以周边代码变动的方式合并了同一修复（上下文漂移），探针会漏报（false negative），但保证无假阳性。
- **影响**：已被上游采纳的补丁可能长期滞留 `patches/`，只能靠 canary 失败或人工发现。
- **建议**：可改为 hunk 级覆盖率启发式（按补丁块内容匹配比例），复杂度更高；等真实漏报出现后再投入。
