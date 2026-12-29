# LESSONS.md — Active Engineering Mistakes & Anti-Patterns

> **Read before modifying code.** Hard line cap: **<= 150 lines** (non-blocking `HINT` at **>= 135 lines**).
> - **Scope boundaries**: Objective environment/API quirks belong in `docs/FACTS.md`; deliberate human architecture/UX choices belong in `docs/DECISIONS.md`; this file records **recurring failure patterns + `Done right` examples**.
> - **3-Tier Promotion Funnel**:
>   - **L1**: Add/update entries here using `Seen N× / Dd (YYYY-MM-DD, ...)` (`N` = cumulative hits, `D` = distinct dates, `D <= N`).
>   - **L2**: **Chronic (`D >= 3`)** must be promoted into `AGENTS.md` and removed; **Acute (`N >= 3 && D < 3`)** surfaces a review hint.
>   - **L3**: Whenever a rule can be expressed as a regex, AST check, or unit test, promote it into `tools/gov/` and remove it from this file.

## Active Lessons

<!-- Entry format:
1. **Short imperative lesson title**
   - Failure context + **Rule**: concrete guardrail; Done right: commit/PR/test reference.
   - Seen 1× / 1d (YYYY-MM-DD).
-->
