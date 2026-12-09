# D6 rulings 3: the v3 re-check (2026-12-08 07:15 PST, coordinator)

Source: D6-recheck-v3.md. Verdict: unsound-with-repairs; 2 material breaks, 8 minor; Q6 and Q7 found no break. Breaks per version: v1 9 material, v2 3, v3 2, and the v3 breaks are local. So the design gate ends here: these repairs are folded into D6 in place as v4 and implementation starts. There is no further design re-check. The implementation's failing-first tests for M-1 and M-2 are the falsifiers.

## Material
- **M-1, accepted, with the breaker's repair.** Whenever a driver stops holding K's capture without surrendering it (`end` or `drop` while `armed.slot` is true), it calls the `release` half of `relinquish`: `certifier.release(K)`, which is infallible and appends no arrival. `live()` still reports the selection busy through `parked()` while the slot names K, and the later abandon's or hold's `decide` takes the selection.
  - L16 holds in the in-memory map as well as in the abstract holder: the L1 count also checks that `namespace.custody` ⊆ {keys held in a live driver's `armed`/`handed`, `Ending.key`, Pending}.
  - Test: M-1's one-process cell replaces T-N1's slot cell (m-8). It runs suspend, end with `slot`, block and cancel, then asserts `ledger.outstanding` is cleared and the cancellation turn's `arm` selects.
  - Cover the other paths the breaker named: the work hold, (a′) in-process, and a continuing turn that publishes the omission.
- **M-2, accepted, with the breaker's repair.** The abandon is its own validated transition. Work, residual and root each get an early validator branch, modelled on the observer-succession branch. The branch applies iff `Verdict.validate(before, input) == abandons`. It checks the exact shape:
  - execution + 1;
  - checkpoint, outcome and guest_work unchanged;
  - outer, cut and blocker cleared;
  - cancellation set and not applied.

  It returns before runtimeProgress, outerProgress and guest replay. The residual's version runs before `progress()`. For the root, `task.cancel` bumps both task.revision and the root operation's execution_revision, and its validator checks both. Delete the `abandonedTurn` redirect (or point it at the branch). T-N3's cells assert the exact shape, so they fail on succ6/v (m-4).

## Minor (all accepted with the breaker's statements)
- m-1: `armed.slot` resets on leaving `armed` (hand, settle, drop, move), and `move` copies it to `next`. `arm` on `armed` is unchanged.
- m-2: on cancel, a blocked boot's verdict is "runs", and it aborts through Canceled. `pumpSuccession` checks Canceled before the cut gate. The succession's end (aborted or done) clears the boot's held `publication_refused` blocker. L7 lists the succession abort.
- m-3: for a subject that restarts from scratch (the boot), "its guest has run since" means "committed progress since". Each boot reopen therefore counts toward N=8, and T-m1's 8th reopen fails with -32012 independently of its fixture.
- m-4: covered under M-2.
- m-5: fix T-B7. A sliced work keeps K0 across slices, so the drop is case (a): nothing is surrendered and K0 is re-adopted. Add a separate cell for the fresh-K case (b).
- m-6: extend L14 and the `lift` arm to the succession: `validateControllerSuccession` gets the lift and the L14 recompute. The `lift` tag is a new arm of a serialized union. Follow the repository's existing archive-format version rule; this format change gets no compatibility shim (owner: "PAREDROS ships without legacy compat"/"no prototype-data compatibility").
- m-7: `drop` → `.settled` is a host fault, like `.key_mismatch`. It is unreachable from `call`.
- m-8: covered under M-1.

## Q6 and Q7 (decided within owner decisions)
- **Q6, accepted.** A drop report whose pair changed is recorded on the next outcome's row. This is the carrier the owner's own text names ("its omission rides to the next publication or refusal"), and the breaker found no break.
- **Q7, left as is, and recorded as a residual.** L14 checks only that the fence exists, not when it happened. Fences never clear and are re-committed at startup, so the only forgery this admits is a lift dated earlier than a real fence, and the breaker found no break. Closing it would need a durable commit sequence on two row types, which is not proportionate to the risk. Reopen it if a review shows a lift that is admitted earlier than its fence and changes behaviour.

## Pre-existing failures to fix in successor 6 (no epoch opens with a red test)
- adaptive_recovery "adaptive cancellation retries the same capture after output allocation fails": an OutOfMemory from Protean's Adapter.normalization_allocator escapes `pump` (responses.zig:565).
- test/protean/native_archive.mjs:22 expects 3 archive certification fields; da258f33 added `stages`, so there are 4.
- Both were already red on 89fc090e, which was green in CI, so it looks like neither test runs in any CI lane. Fix both, and report which lane runs each test, if any. Do not add CI lanes: whether hosted Linux runs the owner-tasks suites is still an open owner decision.
