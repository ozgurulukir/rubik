# Reducing Friction When Working with the Rubik Agent Harness

## 1. Context and Purpose

A recent cycle of review, correction, and integration — spanning several open change proposals and five independent review axes — has now been completed. This report analyzes, at a conceptual and functional level, the friction that arose from the working harness itself, and translates it into concrete habits for comparable work. The focus is not the quality of the delivered product, but the efficiency and reliability of working with the agent: how much effort was incidental rather than substantive, where it came from, and which practices would prevent it.

A process can produce a correct result and still be wasteful or fragile. Such friction is invisible in the final outcome because it is absorbed by the work itself; it appears as repeated decisions, redundant verification, rework after interruptions, and declining confidence in the state of the work. Naming these sources explicitly makes them easier to recognize and cheaper to manage.

## 2. Key Frictions

### 2.1 Restricted file writing in isolated workspaces

**Constraint.** In isolated workspaces, file-writing operations are accepted only inside the project root. Direct writes outside that boundary are rejected, and shell-based in-place editing does not reliably work. **Why it matters.** Many review tasks point at material outside the active boundary, so each item requires a staging-copy pattern: create a temporary copy, edit there, validate, and carry the result back. **Effects and consequences.** Because this pattern was never standardized, the staging decision was re-made each time and items were handled with slightly different sequences, making results harder to compare. Ad hoc staging risks editing the wrong copy or validating a version that is not ultimately carried back. Unmanaged, a small per-item overhead becomes a source of inconsistency and rework.

### 2.2 Subagent architecture and the concurrency ceiling

**Constraint.** Code changes require writing-capable agents; read-only analytical agents can inspect but cannot modify files. At most two agents can run simultaneously. **Why it matters.** The role boundary prevents analysis and implementation from merging into one flow, forcing handoffs; the concurrency ceiling splits work into sequential waves, each restating the same background and decisions. **Effects and consequences.** Long work added pauses from budget limits, errors, and restart management. Each restart risks losing nuance or reopening settled decisions, while repeated summaries consume capacity better spent on reasoning. Unmanaged, later waves operate with a degraded picture of earlier choices, causing duplicated analysis, inconsistent implementation, and growing effort to regain understanding.

### 2.3 Rigid state and storage mechanics

**Constraint.** Updates to the shared task record depend on a specific versioning and patch format; stale reads or malformed updates are rejected. Memory retrieval applies strict conjunctive logic, returning results only when all keywords match. **Why it matters.** These mechanics work once used correctly but are unforgiving on the first attempt, returning a rejection or empty result rather than a helpful approximation. **Effects and consequences.** Each failure triggers a verification loop — inspect, correct, retry, confirm — while over-constrained queries need several reformulations. The loops are small but frequent, interrupting analytical flow. Unmanaged, failed updates leave the record out of sync with what agents believe, so it stops being a trustworthy source of truth.

### 2.4 Misleading diagnostic noise

**Constraint.** Files in temporary staging copies produce diagnostics as if they were real source code, yielding errors that do not correspond to the actual codebase. **Why it matters.** Diagnostics are normally trusted, so plausible-looking errors from transient copies draw attention from genuine issues and must be inspected and discarded individually. **Effects and consequences.** The noise devalues a signal that should be cheap to use: effort is spent chasing problems that would vanish, or reviewers grow desensitized and miss legitimate findings. The key lesson is that no single diagnostic source should be authoritative alone. Without filtering, decisions rest on artifacts rather than the real state of the code.

### 2.5 Context management

**Constraint.** Numerous transcripts and intermediate reports accumulate over a long engagement. When summaries are written to a central store and older material is not cleared, active context grows heavier. **Why it matters.** The accumulated material is not uniformly useful: some is essential background, much is obsolete detail, and without pruning the two become hard to distinguish. **Effects and consequences.** Heavy context slows reasoning, risks overlooking important details, and makes handoffs larger and less focused; in long sessions pruning becomes unavoidable. Unmanaged, context reflects the history of the task rather than its current state, undermining clarity and decision quality.

### 2.6 Platform-induced merge drift

**Constraint.** After earlier proposals were merged, the remote interface reported mergeability as conflicted even though a clean merge remained possible locally. **Why it matters.** A gap between local verification and platform status weakens trust in both: validated work cannot be confidently called ready when the authoritative interface disagrees, forcing extra synchronization. **Effects and consequences.** The drift adds checking at the most sensitive workflow point; merges may be delayed or reordered while views are reconciled. Unmanaged, confidence in local validation erodes and integration becomes surrounded by caution.

## 3. Functional Recommendations

1. **Standardized safe staging workflow.** Use one pattern in isolated workspaces: create a temporary copy without touching the original, edit only there, validate at one point, then carry the result back in the same order every time. This removes a recurring decision and keeps draft and final distinct.

2. **Task-splitting strategy.** Divide work by dependency chains, run independent pieces in one wave, prepare short handoff summaries, reuse agent identity, and allocate sufficient budget upfront. This reduces restarts and retransmitted context, keeping each wave focused.

3. **Habits simplifying state and storage interaction.** Read the record once before updating, construct the update correctly, choose balanced keywords, and relax a query that returns nothing. This turns common failure modes into predictable routines and keeps the record trustworthy.

4. **Verification discipline.** Separate staging-copy noise from real findings and rely on genuine gates — type checking, linting, testing, and build checks — rather than any single diagnostic source. Rehearse the full sequence before integration so ordering problems surface early.

5. **Integration protocol.** Bring the base state into the working copy, synchronize with the remote side, wait briefly, re-check status, and integrate sequentially. This narrows the window for platform drift and isolates remaining discrepancies.

6. **Context hygiene.** Write summaries to the central store regularly, clear outdated outputs, and make pruning routine in long sessions. This keeps active context aligned with the current task rather than its history.

## 4. Closing

These measures should yield fewer artificial steps, less rework, and more reliable integration. Most friction described here did not stem from defects in the tools, but from habits formed around them — how work was staged, divided, recorded, verified, and handed off. Standardized workflows and disciplined verification make that interaction more predictable, returning attention to the substance of the work rather than its mechanics.
