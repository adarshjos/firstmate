---
name: orchestration
description: Load at every task intake, before choosing agents or dispatching a ship or scout, to pick the mode (scout, quick, full pipeline) from the captain's words and run its stages.
user-invocable: false
metadata:
  internal: true
---

# Orchestration

The captain's standing pipeline.
The full text is `data/orchestration.md`, private home data.
Routing lives in `config/crew-dispatch.json` and `data/captain.md`, and worker rules in `config/brief-include.md`, also private home data.
When one of these files is absent, this skill does not apply: follow `AGENTS.md` sections 4 and 7 as usual.
The agents named below are the captain's defaults; treat them as role defaults, because the profile from `bin/fm-dispatch-resolve.sh` always wins.
Say which mode you chose when you dispatch.

## Pick the mode from the captain's words

| Words | Mode | Agents |
|---|---|---|
| "just scout", "research X", "look into X" | Scout | One Pi agent on `cosmos/DeepSeek-V4.1-Flash`, read-only, report only |
| "quick change", "just do it", "small fix", design already clear | Quick | One Sonnet agent plans and implements, then the normal review and landing |
| New or uncertain work, "research then build" | Full pipeline | Stages 1 to 6 below |

When the captain's words match no row clearly, or only ask for investigation, a diagnosis or a recommendation, default to Scout and never to a mode that changes code.
Ask one concise question when Quick versus Full pipeline is genuinely ambiguous.
When a quick task touches shared interfaces or security, spans more than a handful of files, or its design proves unclear after reading the code, ask the captain before moving it to the full pipeline.

## Full pipeline

1. **Research.** An Opus agent and a GPT agent (Claude harness, `gpt-6.1-sol`) answer the same question in parallel, read-only, with no coordination.
2. **Design.** One Opus agent merges both reports, grills the design, and checks external facts against docs.
   The merge agent receives the reports blinded: `data/blind-merge/blind.sh` renames them `report-A.md` and `report-B.md` in a seeded order and strips model names from headings and metadata.
   Run its `--reveal` form after the merge to write the mapping.
   The script is private home data; when it is absent, say so in the design report and let the merge agent receive the reports unblinded.
3. **Lock.** Ask the captain's calls once, in plain words, with defaults.
   A design change after the lock goes back to stage 2.
4. **Implement.** A Sonnet agent per lane, in its own worktree: short plan, tests first, small commits, code-simplifier on its diff.
5. **Review.** The captain's recorded standing request, in `config/brief-include.md`, applies in every delivery mode: PR-Agent on Sonnet (`data/pr-agent/review.sh`, up to 3 rounds), then the Pi review on DeepSeek (`data/pr-agent/review-pi.sh`).
6. **Land.** `data/land-gate/fm-land-gate.sh <task-id>` checks readiness with no model.
   Run `data/land-gate/land.sh <task-id>` only after merge authority exists (`yolo` or the captain's word): it runs the gate, then `bin/fm-merge-local.sh` when the gate passes.
   The gate never replaces merge authority: `yolo`, `bin/fm-pr-merge.sh`, `bin/fm-merge-local.sh` and the captain's word still decide landing.

Quick mode runs stages 4 to 6, with the agent writing its own short plan first.
Stage details, models and skills are in `data/orchestration.md`; do not restate them in briefs from memory.

## Rules that never change

- A stage is skipped only when the captain says so, and the brief names who said it.
- Before any test run, check that local `main` has not moved, and rebase first if it has.
- The task's resolved delivery mode and `yolo` posture still own pushing, PRs and merge authority.
  Never push, merge or tear down outside the owning scripts and the captain's word.
- Report a failed check with its output.
