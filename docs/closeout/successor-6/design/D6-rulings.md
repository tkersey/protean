# Coordinator rulings on D6-refute.md (2026-12-08 05:2x)

All 9 material and 16 minor breaks are ACCEPTED. The evidence is read code at the cited lines; B-1's first half was also tested in a scratch worktree (refute-logs/b1-result.log).
Where the breaker offered options, the choice is below. Every choice sits within existing owner decisions.

## Material
- **B-1 (a settlement commits while a committed slot names K).**
  - Law, replacing L12: "a settlement for K commits only in a transaction after which no committed slot names K".
  - Preferred construction: a settlement arrival rides only with the row' that clears K's last slot. The fence barrier never flushes settlements; it may flush surrender arrivals (B-4). If row' fails, the settlement is dropped from memory, and the restarted turn re-runs and re-refuses deterministically (E5-R1-4).
  - Fallback, only if the preferred form needs more than about +150 lines: keep the parked skip, narrowed to "a committed slot names K".
  - Either way: add B-1's discriminator as a permanent test. The fence after a failed step b must commit no refusal row and no ordinal while the row parks K.
- **B-2 (park calls beginAdvance with the attempt open).** Park a `.requested` turn as checkpoint plus control, without `hand`, the way restartRetained does. No nested verdict.
- **B-3 (the boot has no backoff carrier).** Give ControllerSuccession a durable cut record and count that `current()` scopes into the same `Scoped` type, so one rule holds for all subjects. A transient boot refusal never reaches controllerPreparationFailure's host-error arm.
- **B-4 (L9 counts surrender arrivals).** Fence iff (the resident is not torn down) OR (a SETTLEMENT appended by this apply is uncommitted). Surrender arrivals survive a rollback, re-flushed by epoch as today. Add the dimensions {default, adaptive} × {cancelling, not} to the L9 test matrix.
- **B-5 (two fe351b94 tests contradict the merged transaction).**
  - Rewrite both "fails to retire fences storage" tests to inject a teardown failure through a new seam at `end` effect 4.
  - Keep the "record fails → open" control on the merged transaction.
  - If no teardown seam can be built, report the obligation as UNWITNESSED. Do not keep a storage-fault proxy.
- **B-6 (the validator cannot see a "runs" decision).** Use a normalizing commit, written before the effect, that writes the lifted record. Validators admit a bare lift only when the after row's premise digest differs or the pair is fenced in the archive's certification rows at that revision. This one rule also closes B-19.
- **B-7 (the work's transient plan is undefined).**
  - A work's transient plan retries from its last parked state, under that state's key when it holds one, as docs:406 says. With no parked key, `end` surrenders K, which is not a fence under B-4.
  - When the parked state holds K0 ≠ K and a drop report exists for K, the park transaction records the drop report as an omission on its own pair (the Q5 rule). Restore then never sees both, and L3 consumes the report exactly once.
  - Prove capsule/record consistency for what is parked.
- **B-8 (a blocked automatic cancel spins the scheduler).**
  - A blocked cleanup step returns no progress. It is not re-issued until a premise or the row changes: record the block once, keyed by the refused turn, and have residualCancellationPending stop on it.
  - Test: a refused cancel-turn residual, the parent cancelled, pump → .idle, and other runnable tasks still progress.
- **B-9 (retainCapsule and the pump → suspend span).** Route retainCapsule, and openAttempt's take/adopt, through `call`. Give the suspend commit an explicit fence rule ("the resident ran and is not torn down ⇒ fence") owned by the same decision.

## Minor
- **B-10:** make the op table total, or make illegal ops unrepresentable.
- **B-11:** relinquish custody at the drop, as today. The owner text keeps only {key, bytes} for the report, not custody.
- **B-12:** move undecodable and oversize into decide's closed set. Owner: "After Kosmos publishes, one decision with a closed set of causes is the only source of cut refusals."
- **B-13:** give `finish` a fallible release; bring the realization job driver under `end`. This matches the coordinator's lead 3.
- **B-14:** extend L5 to the reference and realization drivers, through the Reaper.
- **B-15:** consume the drop report at the pair change itself (restore/certified), not only at a lift.
- **B-16:** make park's re-adopt infallible after a reserve; add "row slot (stored object)" to L2.
- **B-17:** "handed" ends when the job row is staged.
- **B-18:** restate A1 as the breaker writes it.
- **B-19:** closed by B-6's validator rule.
- **B-20:** make the Reaper intrusive (a list through the drivers), so it needs no capacity.
- **B-21:** list native_certification.zig:1290-1315 among the moved tests. Keep one product-path variant of the R15-1 witness (restartResidual or workspaceRestoreCapsule).
- **B-22:** keep today's pacing exactly: k = ((count-1) mod 3)+1. Owner: "Backoff 100 ms·2^k, capped at 5 s, blocking at the 3rd attempt", "Reopen backstop N=8".
- **B-23 (the first OutOfMemory reaches the verdict when the take fails).**
  - Owner: "On the first OutOfMemory or Capacity with an armed attempt, the driver drops the capture and retries the call once without it; the caller never sees that drop." Owner: "fix in Horos/Kosmos rather than Protean whenever a lower layer can solve it."
  - Step 1: check whether pinned Kosmos already has a call that disarms a capture without materializing it. If it does, use it.
  - If it does not: pull Q3 (the Kosmos drop API) forward onto #92 in this successor, and re-pin. Do not record a deviation.
- **B-24:** publications take a fast path that skips `current()` when `cut == null`. State it in §4.
- **B-25:** route the first-turn refusal in admission through the same fence decision.

## Assumptions
- A3 is unproven, with no concrete path: no action.
- A5: check it during implementation.
