---
name: scout-completion
description: Load when a scout reports completion, presents a visual artifact for iteration, or is being considered for promotion to implementation.
user-invocable: false
metadata:
  internal: true
---

# Scout outcome and promotion

A completed scout must leave a self-contained report before its scratch worktree can be discarded; read and relay its findings, record the report as the Done artifact, and re-evaluate the queue.
A report may recommend implementation but does not authorize it.
Before treating the investigation or any visual review as complete, load `captain-hold-lifecycle`; teardown enforces that shared completion gate.
A scout's `done` line is the completion record that the fleet ledger and the brain read; a scout torn down without one reads as abandoned.
When a scout stops on `needs-decision` so its captain calls can be registered, register them and attest the inventory, then tell the worker through its inbox to append its `done` line, and tear it down only after that line lands.
Do the same after you append a `resolved` line that leaves the scout nothing more to do.
A scout the captain stops or shelves is a discard, not a completion: do not wait for a `done` line, and discard it only on the captain's explicit word through the forced teardown that `bin/fm-teardown.sh` documents.
When a scout's deliverable is a visual artifact the captain will iterate on, keep it alive and follow the crew-hosted Lavish board contract in `docs/configuration.md` rather than arming or polling the board from firstmate.
When implementation is separately authorized, promote the existing scout through `bin/fm-promote.sh` rather than creating a duplicate task.
The promoted worker must inventory scratch state, return to a clean copy of the task's base (its recorded base branch, else the default branch), carry over only intended fix changes, create the ship branch, and follow the project's selected delivery path while leaving scratch commits and debug edits behind and turning a reproduced bug into the regression test.
