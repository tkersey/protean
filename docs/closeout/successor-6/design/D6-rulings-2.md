# Coordinator rulings on D6-recheck.md (2026-12-08 05:5x)

Accepted: N-1, N-2 and N-3 (material); the B-3, B-6 and B-9 partials; minors m-1..m-7.

## N-1 + N-2 → delete the capsule arm (construction, not patch)
Both breaks come from the capsule arm. That arm runs a park that makes Kosmos calls while the attempt is open, and it hands custody to a row' that has not committed yet. Decision (c) existed only to patch that arm's refusals.
- **Ruling:** every transient plan, for every subject (root, residual, work, boot), takes the committed-state arm. Delete the capsule arm and decision (c), and with them L15's degrade clause. A park makes no Kosmos call, and custody never moves to an uncommitted row.
- **Ending the key:**
  - If the committed slot names the turn's key K (a resumed turn), `end` tears down without surrendering; custody stays with the committed slot.
  - If K is fresh, `end` surrenders K. This is not a fence (B-4).
- **Cost:** a transient refusal re-executes from the last committed state, at most one slice, because roots and residuals commit at every suspend. This happens only on the refusal path and is bounded by the pacing and the block at the 3rd attempt. State this in §4 and show it costs nothing on the success path.
- **Drop report under this arm.** The owner's rule presupposes that the turn continues after the drop; under this arm it restarts. Owner text, verbatim: "OutOfMemory is transient, takes no ordinal, and its omission rides to the next publication or refusal." Derive each case from the evidence semantics, i.e. what consumes an omission row:
  - (a) The slot names K. The retry re-adopts the committed record copy, so the capture is restored and no omission is owed. Prove it, then discard the report.
  - (b) K is fresh and surrendered. No publication under K will ever exist. State whether an omission row is still owed, and from what consumer.
  - L3 becomes "every drop report is consumed exactly once: by the next publication, by a refusal, or by the restore or surrender that makes it moot".
  - The rewritten fe351b94 test must assert whichever case applies.
  - Report this to me as a consequence. I will tell the owner; it does not deviate from the rule's purpose ("the caller never sees that drop", no ordinal, no evidence lost).
- **The owner's Capacity rule** ("Capacity is a deterministic refusal that takes an ordinal and blocks") now applies only at real call sites, because a park makes no calls. The tension the breaker found disappears. State this.
- **Custody law:** custody passes to a row slot only in the transaction that commits that slot, on every path. That includes the ordinary suspend commit: check it, and fence on failure as L9 says.
- **New matrix cell:** {fresh adaptive K, transient refusal, the commit of step b fails} → no fence, K surrendered, and the L1 count is clean.

## N-3 → validators admit exactly the abandons the verdict produces
- An abandon bumps execution_revision. Its archive shape: control_revision+1, cancellation set, outer operation/pending cleared, cut cleared, blocker cleared, and the runnable `until` dropped.
- Extend `changeControl(.cancel)` and `cutTransition` to admit "outer and cut cleared" iff `Verdict.validate(before, cancel) == abandons`.
- Retire `abandonedTurn`, the publication-time abandon, or redirect it to the same predicate.
- m-7: give the residual validator the same cut checks, so L7's validator half covers residuals.
- Tests: an archive export plus validation for a work abandon, a root abandon and a residual abandon, and for WORK-C07.

## B-3 / m-1 (boot)
- Name the boot's arm: committed-state, which restarts the boot from scratch.
- Give the blocked boot the same way out as every other subject ("One rule for all subjects"): gateResume, reopenRoot and task.status get succession variants; a reopen counts toward the N=8 backstop; at count ≥ 8 a resume fails with -32012.
- `premises()` gets a succession variant. State its inputs.
- The deadline lives in memory and is lost at restart, like every other subject's. State it.

## B-6 / B-19 / A9
- L14's validator recomputes the premise digest from archive rows; it never trusts the stored digest.
- For the fence-by-revision lookup, either add the fence revision to PairState (a data change) or derive it from the archive's certification rows in order. Choose with evidence, and state the archive format consequence.

## m-2 Kosmos contract (send to step 0 NOW)
- `drop` returns a tagged result: dropped{bytes: ?u64} / unstarted / key_mismatch (attempt left armed) / settled (evidence already settled).
- If the measure pass fails: destroy anyway, bytes = null.
- Busy from the registry lease is a TRANSIENT refusal, not a host fault (A10 is false). Add Busy to KT-3.
- `copyRecord` returns `?[]u8` with all four of takeRecord's arms (started, unstarted, settled .attempt, settled .sealed). `move` gets an `arm(next, key)` fallback, as handOn has today.

## m-4, m-5, m-6
- **m-6:** every refusal plan uses a `.discard` teardown, so the teardown_faults seam is exact. Retire is never used on a refusal path; state this.
- **m-5:** state the lift-only transition's command shape and add its validator acceptance. Under the N-1/N-2 ruling, B-6's normalizing commit is the only lift-only transition.
- **m-4:** state whether the blocked event changes any client-visible revision. If it does, bump that revision and document it.

## Decision (a) (m-3)
Superseded by the N-1/N-2 ruling above.
