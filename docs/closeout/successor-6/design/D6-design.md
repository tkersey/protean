Actual: v4 finished 07:15 PST, against the 15m estimate (started 07:11, due 07:26). v3 is kept at d6-logs/v3-design.md; the v4 edit scripts are in d6-logs/v4/.
Estimate (v4 revision) 15m, started 07:11 PST, due 07:26 PST. v3: estimate 30m after step 0, started 06:12 PST, due 06:42 PST. v2: estimate 45m, started 05:16, finished 05:34. v1: estimate 3h00, started 04:21, finished 04:36.

# D6 v4: one construction for a turn's attempt, its refusal and its end (Protean #80, successor 6, phase 2b)

Base 89fc090e plus fe351b94 (local test commit). Design only: no product edits.

v2 revises v1 against three inputs:
- D6-refute.md: 9 material and 16 minor breaks, all accepted;
- D6-rulings.md: the coordinator's choice for each break;
- briefs/f6-final-deltas.md: R19-R24 closed with 24/24 reviews, leads 1-4 and the nits.

Every section that v2 changes carries the id of the break that changed it, for example [B-1]. [F-n] marks final-delta lead n. A section with no mark is unchanged from v1. v1 is kept at succ6/d6-logs/v1-design.md.

v3 revises v2 in place against two inputs:
- D6-recheck.md: of the 9 material breaks, 6 closed and 3 partial (B-3, B-6, B-9). It also found 3 new material breaks (N-1, N-2, N-3) and 7 new minor ones (m-1..m-7). All are accepted.
- D6-rulings-2.md: the coordinator's rulings. The central one deletes the capsule arm: every transient plan, for every subject, takes the committed-state arm.

v3 marks its changes [N-1], [N-2], [N-3] and [m-1]..[m-7], and puts [B-3], [B-6] or [B-19] where it completes a partial. v2 is kept at succ6/d6-logs/v2-design.md.

v4 revises v3 in place against D6-recheck-v3.md (2 material, 8 minor; Q6 and Q7 no break) and D6-rulings-3.md. The design gate ends at v4; the failing-first tests for M-1 and M-2 are the falsifiers. v4 marks its changes [r3 M-1], [r3 M-2] and [r3 m-1]..[r3 m-8]. v3 is kept at succ6/d6-logs/v3-design.md.
- [r3 M-1] A driver that stops holding a slot-named K's capture without surrendering it releases K from the in-memory `namespace.custody` map (`certifier.release(K)`, infallible, no arrival), so a later `decide` can take the selection. L1 and L16 now hold in that map too.
- [r3 M-2] The abandon is its own validated transition: an early branch in the work, residual and root validators, before any execution replay. Step 0 (Kosmos #92) is built as local commit 657c1a7d on closeout/k92-s6, and §1.10 records its contract as built.

Evidence tags used throughout:
- **[read file:line]**: read at 89fc090e. "(breaker)" means the line was read in D6-refute.md at the same commit and not re-read here.
- **[tested]**: an F6 or breaker test result, with its log.
- **[derived]**: follows from the construction, with the argument given.
- **[assumed]**: not established; it carries a planned test that decides it.
- **T-x**: a planned test in §6.

Files are under runtime/native/ unless a path says otherwise. "Kosmos" means the pinned package zig-pkg/kosmos-10.0.0-…/src (b292c988), byte-identical to .protean-native/inputs/kosmos/src.

## 0. Fresh framing, and the sketch falsified first (v1, unchanged)

### What actually recurs

Four epochs found defects in the same small relationship. A turn's *attempt* is three things at once:
- a key (namespace custody);
- an evidence record (Kosmos capture);
- an owed observation (an omission or a dropped capture).

The attempt is created by `arm`. It must end exactly once, in exactly one of three ways:
- published;
- refused, either settled or transient;
- surrendered.

Today that one relationship is spread over a lot of independent state:
- six independent driver fields: `armed`, `custody`, `evidence`, `omission`, `advancing`, `lost` [read driver.zig:286-306];
- two row slots;
- the Pending arrivals;
- a stored cut record;
- an in-memory pacing table;
- about twelve caller `errdefer` fence sites [read F6.md inventory (ii)].

Every exit path updates some subset of these pieces by hand. The family is the set of (exit path × piece) cells, and each epoch's review samples new cells:
- epoch 5 found the residual gate input (A);
- the fence under error (B);
- the record producer (C);
- the omission on hand-over (D);
- and, in R13 to R17, the end paths and the call-site errors.

Patching cells cannot close the set, because new exits keep creating new cells.

What makes the family impossible is to change the **unit**: the attempt becomes one value with a closed set of transitions, and a subject's reaction to an outcome becomes one function with one effect executor. Every exit path is then a *use* of those two things, not a re-implementation of them.

### The phase-1 sketch, tested against the inventory before adoption

The sketch was:
1. the attempt is one value, moved whole;
2. the attempt end is one transition, marked first, with one error policy;
3. refusals are values at every call site;
4. the verdict is the only reader of the cut, and fences are subject events;
5. the hint is derived from the verdict.

Each counterexample below changed the construction.

1. **"Move the omission whole on hand-over" is not enough.**
   - E5-R15-3 erases the omission on the *same* driver: `arm` sets `owner.omission = null` whenever the driver is neither advancing nor armed [read driver.zig:1151-1154].
   - Ruling 5 read literally ("only a publication or a settled refusal consumes an omission") would also keep a *selection* omission across a retry. Examples are `.skipped` and `.omitted` [read driver.zig:1167-1174]. That keeps a turn uncertified after a transient retry, which today re-selects.
   - Refinement [derived, §1.1]: split the omission into two parts.
     - An owed *drop report* {pair, key, bytes} is a fact about a started attempt. Only a publication or a settled refusal consumes it, and arm never erases it.
     - A *selection omission* is recomputed at each arm.
   - This is flagged as a ruling-5 nuance in §7.
2. **"End with one error policy: return the error, keep custody" cannot be realized at today's end sites.**
   - Three sites end a driver inside an `errdefer`, which cannot return an error [read driver.zig:556, :576, :1624, :1876]:
     - `openRestarted`;
     - `openCapsule` and its Root restore;
     - `Root.swap`.
   - That is why `discardUnadopted` panics [read :1950-1957; tested: tasks4-restart.log `panic: unhomed driver retirement failed: OutOfMemory`].
   - Refinement [derived, §1.4]: a driver is *owned from birth*, by a subject slot, a Root, or the reaper. So no end ever runs in an `errdefer`.
3. **"Refusals are values at every call site" has two counterexamples.**
   - Reference drivers used for validation and replay hold no attempt. They should keep plain errors [read root_turns.zig:332-443, checkpoint.zig:767, succession_validation.zig:299].
   - First turns (admission, work start, controller boot) have no row to block [read admission.zig:85-110, workspace_start.zig:560-612, controller_succession.zig:455-485].
   - Refinement: the value goes to the *subject's* verdict when the subject has a row. A first turn returns the value to its request, with reason and class (§1.3; owner question Q1).
4. **"The verdict is the only reader of the cut, with current() at read time" breaks the validators.**
   - The guest and control validators re-check historical transitions [read workspace_guest_validation.zig:415-440, workspace_control_validation.zig:620-638].
   - `current()` at validation time uses *today's* premises and fence set, not the ones in force at the decision. For example, a pair fenced after an abandonment would make the validator expect a re-run.
   - Refinement [derived, §1.6]: a decision persists the scoped record it decided on, in the same write ("normalize then act", which cancelRoot already does [read cut_refusals.zig:456-465]). Validators then read the persisted decision input.
5. **"One transition per subject" (the phase-1 hypothesis) cannot hold literally.**
   - Resident teardown is a Kosmos effect outside the store transaction [read driver.zig:1376-1389, :1358-1364].
   - Refinement [derived, §1.5]: one store transaction per subject decision, plus a fixed-order effect chain around it. One fence law covers the effects outside the transaction.
6. **The sketch missed three mechanisms**, so they are added:

## 0.1 v2: each material break run against v2 first

Each counterexample is the breaker's own path, replayed against the v2 construction. The entry says which v2 element stops it and how the claim is backed.

**B-1: a failed step b commits K's settlement through the fence barrier while the committed row still parks K.**
- Breaker's run [tested: refute-logs/b1-result.log]. The committed row parks K with its record stored as an object (`refusedOwner` + `heldAttempt`). A deterministic InvalidInput refusal comes at the publication. The commit that clears K is faulted. With the parked skip deleted, the fence barrier ran `record(K)`: refusals 0 → 1, ordinal 1 → 2.
- Against v2:
  - A settlement is never appended to the namespace's Pending queue. In v2 Pending has no refusal arm at all (§1.9).
  - `apply` stages the settlement inside the step-b transaction, after row' has cleared K's last slot (§1.5).
  - When step b fails, the rollback removes the staged refusal row and the settlement's bytes are freed. L9 fences, because a settlement did not commit.
  - The fence barrier flushes Pending, which holds no settlement for K, so `record(K)` cannot run there: refusals 0 → 0, ordinal 1 → 1, the same as today.
  - After the restart, the committed row still parks K. Restore re-adopts the stored record [read certification.zig:1695-1707, driver.zig:586 (breaker)]. The turn re-runs and re-refuses deterministically (E5-R1-4) [read e5/fold.md:27-30 (breaker)], and that refusal's step b commits row' and K's refusal together.
- Backing: [derived], plus the permanent test T-B1, which is the breaker's discriminator with its expectation fixed at "no refusal row and no ordinal while the row parks K".
- Form used: the preferred one. Its certification.zig cost is about +70/−170 lines (§5), well under the +150 limit that would trigger the fallback.

**B-2: a transient refusal at retain's `hand` fences the namespace.**
- Breaker's path. A `.requested` program-origin root refuses transiently at its publication. `retainTurn` then runs rebase and `hand` (beginAdvance) [read driver.zig:1801-1805], and beginAdvance refuses [read Kosmos resident.zig:1030-1050 (breaker)].
- Against v2:
  - `park` has one arm, the committed-state arm (§1.5.1) [N-2]. A `.requested` turn takes it, like every transient plan.
  - In that arm, row' keeps the task checkpoint and the turn's committed control and quantum. This is the shape restartRetained restarts from [read tasks/lifecycle.zig:402-432].
  - The arm makes no Kosmos call: no rebase, no `hand`, no capsule. So there is no second outcome to nest and nothing to fence.
  - The resident is torn down by `end(.discard)` [m-6]. K is fresh (no committed slot names it), so it is surrendered, which is not a fence (B-4). A drop report is moot: it is case (b) of §1.5.2 [N-2].
- Backing: [derived], plus T-B2. T-B2 asserts that beginAdvance is called zero times during the plan, that the namespace is not fenced, and that the retry starts from the checkpoint, including after a restart (A8).

**B-3: the boot has no backoff carrier.**
- Breaker's path. The boot refuses with Busy or OutOfMemory while its attempt is open. driveControllerBoot retires the driver, and controllerPreparationFailure returns OutOfMemory as a host error [read tasks/controller_succession.zig:425-475, :98-108].
- Against v2:
  - `ControllerSuccession` gains `cut: ?CutRecord` (§1.3, §1.6). `current()` scopes that record into the same `Scoped` type the other subjects use, and `Verdict.plan` decides it.
  - A transient plan writes the count into the succession row. It sets `until` on the parent task's runnable entry, because the boot is pumped from that entry [read tasks/scheduling.zig:336-341].
  - controllerPreparationFailure receives only settled refusals, with their reason, and non-refusal failures. A transient refusal never reaches its OutOfMemory arm. That arm stays only for host allocation failures outside `call`.
  - [m-1] The boot's arm is named: committed-state, which restarts the boot from scratch (§1.5.1). A blocked boot has the same way out as every other subject: resume, reopen count, -32012 at the limit, and `task.status` (§1.6.1).
- Backing: [derived], plus T-B3: the first two transient boot refusals back off 100 ms and 200 ms, and the 3rd blocks; the count survives a restart; there is never a host error.

**B-4: L9 counts surrender arrivals.**
- Breaker's path 1. A cancelling root refuses transiently, so the plan abandons. `end` surrenders K, and step b then fails with OutOfMemory. v1 fenced; today does not [read tasks/cut_refusals.zig:348-368 (breaker)].
- Against v2:
  - L9's inputs are now (the resident exists after step a) and (the plan's settlement did not commit).
  - The resident was torn down in step a, and an abandon plan carries no settlement, so the namespace is not fenced.
  - The surrender arrival stays in Pending and is re-flushed by epoch at the next barrier [read certification.zig:1269-1284]. There, `decide` skips it while the committed row still parks K [read certification.zig:1738-1744].
- Breaker's path 2. A sliced work on an adaptive key refuses with Busy, then OutOfMemory in the writer. A work takes the committed-state arm, and `end` surrenders K. That is not fenced, for the same reason.
- Backing: [derived], plus the T-L9 matrix, which gains the dimensions {default, adaptive} × {cancelling, not}.

**B-5: two fe351b94 tests contradict the merged transaction.**
- Breaker's evidence. The two retire tests inject storage faults at `controller.outer-suspend` and at `controller.residual-suspend` [read test/protean/native_tasks.zig:14033-14070, test/protean/workspace_programs.zig:17205-17207 (breaker)].
- Against v2:
  - Both tests are rewritten (§6) to inject a teardown failure at `end` effect 3, through a new seam `teardown_faults`. The seam has the shape of driver.zig's existing comptime-gated seams `kosmos_refusals` and `owner_faults` [read driver.zig:150-157, :801-809, :1257-1261].
  - When teardown fails, the resident still exists, so L9 fences.
  - The control "record fails → storage open" keeps its injection point, `controller.cut-refused`, which is the name of the merged step-b transaction, and still asserts not fenced.
  - When `watching` is false the seam compiles to `void`, so it costs nothing in the product [read driver.zig:154-157].
- Backing: witnessed by the two rewritten tests. Not UNWITNESSED.

**B-6: the validator cannot see a "runs" decision.**
- Breaker's path. A sliced work carries cut R. A cancel is admitted, then its pair is fenced. The executor lifts R and runs, and the publication commit clears the cut [read tasks/workspace_execution.zig:216-217 (breaker)]. The validator decides on before's R and rejects a valid archive.
- Against v2:
  - When a decision's `current()` differs from the stored record, `apply` first commits a normalizing transaction that writes only the lifted record (step n, §1.5). The effect comes after it.
  - The archive therefore holds before → lift → publication. The publication transition is validated against the lifted record, which says "runs".
  - The bare-lift transition is admitted by L14, which replaces cutTransition's rejection [read tasks/workspace_control_validation.zig:575-598]: the after row's premise digest differs, or the pair is fenced in the archive's certification rows at that revision.
- Backing: T-B6 (the F6 (C) work case, followed by archive validation). T-B19 is the forged lift, which must be rejected. The fence lookup by revision is A9 [assumed].

**B-7: the transient plan for a work is undefined.**
- Breaker's path. A sliced work refuses transiently. Reading 1 pairs the old capsule with a newer record. Reading 2 gives a surrender with no parked key, or K0 ≠ K plus a drop report, which is InvalidArchive at restore [read driver.zig:574].
- Against v2:
  - A work always takes the committed-state arm (§1.5.1), which is docs:406's "retries from its last parked state, under that state's key when it holds one".
  - [N-2] v2 recorded the drop report as an omission row at the park (record-at-park, confirmed 2026-12-08). v3 replaces that carrier. An omission row belongs to an outcome and is keyed by (pair, ordinal) [read certification.zig:926-947, :3090-3121], so a row written at a park, which takes no ordinal, has no key. §1.5.2 derives each case from what consumes the report.
  - row' leaves the committed outer, (capsule P0, K0, R0), untouched. The live capture past P0 is destroyed with the resident at teardown [read Kosmos interpreter_v2/resident.zig:1508-1512 (breaker)].
  - `end` surrenders K when no committed slot names K. That is not a fence (B-4).
  - A drop report for K is moot at this park. K ≠ K0 is fresh and is surrendered, which is case (b) of §1.5.2 [N-2]. The slot is untouched, so restore sees K0's attempt alone and never an attempt and an omission together [read driver.zig:574].
- Capsule/record consistency [derived]:
  - Only the suspend commit writes a (capsule, record) pair [N-1]. It takes the record copy at the same point P as the capsule, with no guest step between the two calls (§1.5.1).
  - A park never writes the slot, so it never rewrites one member of the pair without the other.
  - By induction over commits, every committed pair is consistent.
- Backing: T-B7.

**B-8: a blocked automatic cancel spins the scheduler.**
- Breaker's path. A residual's refused turn is itself a cancel, and the parent is cancelled. Cleanup issues the cancel on every pump, and pumpScheduled returns `.progressed` before it reaches pumpRunnable [read tasks/scheduling.zig:121-124, :201-243].
- Against v2:
  - Cleanup calls `react(residual, Command.cancel)`. The plan blocks.
  - `apply` commits one `blocked` event keyed {residual, control_revision, premise digest} and returns no progress.
  - residualCancellationPending scans newest first [read tasks/scheduling.zig:246-264]. It returns false at that event while the residual's control_revision and `current().premises` still match it (L13).
  - settleControllerResiduals returns false, so pumpScheduled falls through to pumpRunnable [read tasks/scheduling.zig:121-124]. The host idles when nothing else is runnable.
- Backing: T-B8.

**B-9: retainCapsule is outside `call`, and the pump → suspend span loses its fence.**
- Breaker's path. Kosmos publishCapsule allocates [read Kosmos interpreter_v2/resident.zig:1114-1143 (breaker)]. An OutOfMemory there crosses pumpRunnable as a raw error. Separately, the suspend commit after a successful pump has no fence owner once the :1259 errdefer is deleted.
- Against v2, on the call:
  - retainCapsule and the record copy run through `call` (L6). The copy is Kosmos `copyRecord`, which replaces take-then-adopt (B-16).
  - On the progress path (a work, residual or root suspend), a refused retainCapsule is the turn's outcome, and `react` plans it like any refusal.
  - [N-2] A park makes no Kosmos call, so no call inside a plan can be refused. v2's degrade of a refused capsule-arm call is deleted along with the capsule arm (§1.5.1, L15).
- Against v2, on the fence: the suspend commit is a subject commit under L9. The resident ran and still exists, so a failed suspend commit fences, decided by the same `fenceOf` as every plan.
- Backing: T-B9a (retainCapsule OutOfMemory ×2 on the progress path), T-N2 (a park makes no Kosmos call) and T-B9b (a failed suspend commit fences).

**Addendum [SIM]: simulator evidence on residual refusals (S10 part 2, simcov-e7 7262f699, local), run against v2.**

Evidence: succ5/sim-e10.md "Part 2" and succ4/sim-e-runs/s10/part2/ [read]. The two live probes are `residual_cut_refused` (deterministic, UnsupportedProducer) and `residual_cut_transient` (Busy until the third try blocks), both at seed 152.

- **SIM-1. A refused residual rejects cancel and dispose as well as advance.**
  - On 89fc090e the deterministic probe rejects all three with PublicationRefused (residual.cancel@4, residual.dispose@6). This confirms E5-R1-2.
  - Against v2:
    - `advance` is still rejected, because the verdict blocks it.
    - `cancel` reaches `react(residual, Command.cancel)`, and the plan abandons.
    - `dispose` follows the applied cancel. It no longer meets a refused row, so it is not rejected with PublicationRefused.
- **SIM-2. The gate change alone is not enough; an explicit abandon is needed.**
  - Even an admitted cancel lets the refused residual turn run again while it still carries its record. The transient probe shows this as residual.cancel@5, "ran again 1 times after its cancel was admitted".
  - The simulator agent's negative controls confirm it:
    - gating only `advance` still fails at @5;
    - gating plus a residual abandon, which clears the record, the outer operation and the pacing, makes every law hold.
  - Against v2, the abandon plan is the cancel command's own transition (§1.5, "Abandon is the command's transition"). In the command's transaction, row' clears:
    - the refused turn's outer operation;
    - the cut record;
    - the blocker;
    - the runnable `until`.

    The driver, if live, ends with `.discard`, and K is decided at the drain. The cancellation then runs from the last committed checkpoint. Nothing is left for the scheduler to resume, so the refused turn cannot run again.
- **SIM-3. A literal `cancels(row)` gate still refuses this cancel**, because the residual's cancellation was applied before the refusal (the simulator agent read this in the code).
  - Against v2, `cancelling = (input == Command.cancel) or cancels(row)` (§1.5, §1.7), as the breaker also required under L10 (D6-refute §9). The command itself makes the plan a cancelling one.
- **Kept on purpose.** After a deterministic refusal, a residual `task.resume` leaves the residual blocked: the deterministic probe ends blocked `publication_refused` after its resume. A resume changes no premise, so under "-32012 cancel_or_change_premises" the verdict still blocks. v2 keeps this behaviour (§3).
- **Not covered by the simulator: E5-R3-1**, where cancelling the parent makes the host's pump fail and exit 74. It stays a product test: WORK-C07 "a task cancel cleans up a controller residual refused at its cut", plus T-B8 (§6).
- Backing: T-SIM (§6), which runs both live probes against the constructed head and expects `failures=0` with an empty law list, as with the simulator agent's negative-gate + negative-abandon patches. The product tests listed in §6 back it as well.

## 0.2 v3: N-1, N-2 and N-3 replayed against v3 first [N-1, N-2, N-3]

Each entry replays the breaker's own path (D6-recheck.md §B) against v3, and names the v3 element that stops it.

**N-1: a capsule-arm park hands K's custody to a row' that never commits, and K leaks.**
- Breaker's path:
  1. A root or residual turn is `.advancing` or `.cut` under a fresh adaptive K.
  2. Busy arrives at pump or publish.
  3. v2's capsule arm passed K's custody to row'.slot, and `end` surrendered nothing.
  4. Step b failed with OutOfMemory. No fence (no resident, no settlement). The rollback dropped row'.
  5. K stayed in `namespace.custody` with no holder [read certification.zig:2085, :2322, :2982 (breaker)].
- Against v3:
  - There is no capsule arm. The transient plan takes the committed-state arm, which writes no slot (§1.5.1).
  - `end(.discard)` marks the driver. K is fresh (`armed.slot` is false), so `mark` moves K into `Ending.key`. Effect 1 reserves K's surrender and appends it to Pending, and teardown follows.
  - Step b fails. In `fenceOf` the resident is gone and the plan has no settlement, so there is no fence. The rollback discards row', which held only the count and the blocker.
  - The surrender arrival survives the rollback and is re-flushed by epoch [read certification.zig:1269-1284]. At the next barrier `decide` finds no committed slot naming K and releases it [read certification.zig:1738-1744].
  - At every barrier K has exactly one holder: the Pending arrival until the drain, and none after it (L1).
- The custody law (L16) generalizes this: custody passes to a row slot only in the transaction that commits that slot. The only transaction left that writes an attempt into a slot is the ordinary suspend commit. There the live driver keeps K as `armed` until the commit returns. A failed suspend commit fences, because the resident exists (L9, T-B9b), and the driver still holds K.
- Backing: [derived], plus T-N1. T-N1 is the new matrix cell {fresh adaptive K, transient, the commit of step b fails}: no fence, K surrendered, and the L1 count clean.

**N-2: decision (c)'s degrade drops a settling refusal from a park call, with its settlement, its custody and its drop report.**
- Breaker's path. Inside a capsule-arm park:
  - either retainCapsule hits Capacity twice;
  - or copyRecord hits a semantic error while the attempt is armed.

  `call` settles. The degrade then discards the settlement, and with it K's record, its custody and the drop report.
- Against v3:
  - No park makes a Kosmos call. An owned driver makes calls only at real call sites, and every refusal there reaches `react` (L6).
  - Decision (c), the degrade, and L15's degrade clause are deleted.
  - A settling refusal at a real site is planned as settled: Capacity takes an ordinal and blocks, as the owner text says. The owner's Capacity text therefore applies wherever a Capacity can occur, and the tension the breaker found has no site left (§1.5.1).
  - The drop report has a derived consumer in every case (§1.5.2).
- Backing: T-N2. A call counter shows zero Kosmos calls (beginAdvance, retainCapsule, copyRecord, adopt) during every transient plan, for root, residual, work and boot. T-N2 also covers the drop-report cases (a), (a′) and (b).

**N-3: today's control validator rejects the explicit abandon in a work's cancel transaction.**
- Breaker's path:
  1. A work is refused: blocker `publication_refused`, outer operation O, cut R.
  2. A client sends `cancel`.
  3. v2 abandoned in the command's transaction without bumping execution_revision.
  4. `changeControl(.cancel)` calls `held`, which returns false through `kept`, and falls to the else branch.
  5. cutTransition runs with `.carried` and finds a null outer operation, so it returns InvalidArchive [read tasks/workspace_control_validation.zig:536-560, :575-595, :746-774].
- Against v3:
  - The abandon bumps execution_revision. Its archive shape:
    - control_revision + 1;
    - execution_revision + 1;
    - cancellation set;
    - outer operation (or pending) cleared;
    - cut cleared;
    - blocker cleared.

    The runnable `until` is in memory, so it is dropped without an archive trace (§1.5).
  - `changeControl(.cancel)` gains an abandon arm, tried before `held`. It admits exactly this shape iff `Verdict.validate(before, cancel) == abandons`, and sets `cut_rule = .cleared`. cutTransition's `.cleared` arm then admits the null cut [read tasks/workspace_control_validation.zig:586-588].
  - The `iff` also rejects an outer-and-cut-cleared transition that the verdict does not abandon.
  - `abandonedTurn` [read tasks/workspace_guest_validation.zig:394-418] is redirected to the same predicate (§1.6). [r3 M-2] Superseded in v4: the abandon is validated by an early branch before replay, and `abandonedTurn` is deleted or reduced to that branch.
  - m-7: the residual validator gains the same cut checks, so the validator half of L7 covers residuals.
- Backing: T-N3 exports and validates the archive after each of these:
  - a work abandon;
  - a root abandon;
  - a residual abandon;
  - WORK-C07 "a cancel abandons a controller residual's refused turn".

  It also has a negative case.


## 1. The construction

The construction is built from:
- two carriers: the driver's attempt and the driver's life;
- one call-site function;
- one subject transition with one effect executor and one fence function;
- one verdict over one scoped record.

All of it is ordinary Zig: tagged unions, total functions and one executor. Underneath it are two ideas:
- a linear resource: the attempt key and its record, each held by exactly one owner;
- a pure decision followed by an effect interpreter.

### 1.1 Carrier: the attempt (driver.zig) [B-10, B-11, B-16, B-17, B-23]

```zig
const Attempt = union(enum) {
    none,
    armed: Armed,           // {key, pair, slot}: capture armed in Kosmos; custody(key) is held by this
                            // driver, or by the committed slot when `slot` is true [N-1]
    handed: Handed,         // {key}: record inside a Publication; ends when its job row is staged [B-17]
    unselected: Unselected, // {pair, reason}: selection skipped or omitted; recomputed at the next arm
    dropped: Dropped,       // {pair, key, started, bytes: ?u64}: capture destroyed by Kosmos drop, never
                            // materialized [B-23, m-2]; bytes null when unstarted or the measure failed;
                            // custody relinquished at the drop, as today [B-11]; an owed report
};
```

Changes from v1:
- **`taken` is removed [B-10].** v1 needed `taken` for two things: `move`, and a settling outcome.
  - `move` now copies the record (Kosmos `copyRecord`, §1.10) into the next driver and adopts it there. The old driver goes to `none` without ever holding a record.
  - A settling outcome takes the record straight into `Refusal.settlement`, inside `call`.
  - So no stored state holds a taken record, and v1's undefined `taken` cells cannot be written. [derived: the variant does not exist]
- **`dropped` carries no custody [B-11].** Today the drop relinquishes custody [read driver.zig:1110-1127, relinquish at :1124 (breaker)], and the owner text keeps only {key, bytes}. The dropped key is therefore data, not a held key (L1).
  - [N-1] When `armed.slot` is true, the drop surrenders nothing. Custody stays with the committed slot, and no surrender arrival is appended, so L1 never counts two holders. This is case (a) of §1.5.2.
  - [r3 M-1] It still calls `certifier.release(K)` (releaseCustody [read certification.zig:2083-2086 (breaker)]): infallible, no arrival. Without it, K stays in `namespace.custody` with no holder; `decide` returns early on that map [read certification.zig:1739 (breaker)], so the later abandon's, hold's or publication's `retireDisplaced` → `decide(K)` never takes the selection, and every later `acquire` of the task is refused as busy until a restart. `live()` still reports the selection busy through `parked()` while the slot names K [read certification.zig:2097-2103 (breaker)].

  - `bytes` is null when the capture had not started. In that case the row keeps no {key, bytes}, as the owner text says ("when the attempt had started"). [m-2] `bytes` is also null for a started capture whose measure pass failed. The row then keeps the key with bytes 0, and its `estimate` field still sizes it.
- **`armed.slot` [N-1].** It is true when a committed slot names the key. It is set by a committed suspend and by restore's adopt of a slot's copy. [r3 m-1] It resets on every exit from `armed` (`hand`, `settle`, `drop`, `move`), and `move` copies it into `next`; `arm` on `armed` leaves the value unchanged. `mark` reads it: when the committed slot names K, K does not move into `Ending`, so `end` surrenders nothing and custody stays with the slot. This is the ruling's "if the committed slot names K, `end` tears down without surrendering". [r3 M-1] `mark` then calls `certifier.release(K)`, which is infallible, so marking stays infallible.

Each operation takes the payload of the variant it accepts (for example `fn drop(self: *Driver, a: Armed)`). A call on any other variant does not compile. The table is total: it lists every operation against every variant [B-10].

| op | none | armed | handed | unselected | dropped |
|---|---|---|---|---|---|
| `arm` | select → armed or unselected | unchanged | release → none, then select (custody already left at the staged row) | re-select | unchanged: the report rides; no capture until a publication or refusal consumes it |
| `drop` (inside `call`) | not callable | Kosmos `drop` (§1.10): `.dropped` → dropped{started, bytes}; `.unstarted` → dropped{not started}; `.settled` and `.key_mismatch` → host fault [m-2, r3 m-7]; with `slot`, `certifier.release(K)` instead of the surrender [r3 M-1] | not callable | not callable | not callable |
| `settle` (`call`'s settle arm) | missing{evidence_unavailable} on a certified core resident, else no settlement | takeRecord → captured{key, record}; custody moves with it | not callable: its publication has left `call` | missing{reason} | missing{dropped: key, bytes} |
| `hand` (publication) | none, or no evidence | handed, or none if the capture never started [read driver.zig:1233-1246] | not callable | unselected → the publication's omission | dropped → the publication's omission (consumes the report, L3) |
| `stage` (job row staged) | not callable | not callable | → none | not callable | not callable |
| `copy` (suspend commit) [N-1] | yields no slot attempt | Kosmos `copyRecord` → slot{key, copy}; the value stays armed; `slot` becomes true only after the suspend commits | not callable | slot omission{reason} | the slot carries the report (case (a′), §1.5.2) |
| `move(next)` (Root.swap) | next gets none | copyRecord, then `next.adopt`; if copyRecord returns null (unstarted), `next.arm(key)` instead, as handOn does today [read driver.zig:1223-1228] [m-2]; `next.slot` = this `slot` [r3 m-1]; this → none. On failure: unchanged, error returned | not callable | next gets it | next gets it (the report moves whole) |
| `mark` (into `Ending`) | key none | key → Ending.key; key none when `slot` (custody stays with the committed slot) [N-1], and `certifier.release(K)` [r3 M-1] | key → Ending.key until staged | key none | key none (relinquished) |

The Kosmos effect always comes before the bookkeeping. When the Kosmos effect fails, the value is unchanged.

### 1.2 One call-site function (driver.zig) [B-9, B-23]

`call(site, f) Outcome(T)`, where:

```zig
fn Outcome(T) type { return union(enum) { ok: T, refused: Refusal }; }
const Refusal = struct {
    class: Failure, err: kosmos.Error, reason: []const u8, pair: ?Pair, site: Site,
    settlement: union(enum) { none, captured: Captured, missing: Missing }, // non-none iff class.settles()
};
```

**Sites [B-9].** Every Kosmos call that an owned driver makes while its attempt is not `none` goes through `call`. The sites are `beginAdvance`, `pump`, `publish`, `retainCapsule`, `copyRecord` and `adopt`. v1 named only the first three.

The body is the owner's decision text, written once:
1. Run f.
2. On the first failure whose class drops (OutOfMemory or Capacity) while the attempt is `armed`, run Kosmos `Certification.drop` (§1.10). It allocates nothing. On `.dropped` or `.unstarted`, run f once more. The caller never sees this [B-23].
   - [m-2] `drop`'s result is tagged.
     - `.settled` is a host fault, like `.key_mismatch` [r3 m-7]. It is unreachable from `call`: Kosmos settles an attempt's evidence only at a successful publish, after which the attempt is not armed.
     - `.key_mismatch` means the driver's `armed` names a key Kosmos does not hold. Only a defect produces that, because `armed` is set only by a successful arm or adopt of that key [derived]. It is a host fault.
   - [m-2] A10 is false. `drop` leases through the object registry, which raises Busy on re-entry [read Kosmos boundary/registry.zig:169 (breaker); tested: KT-3]. Busy from `drop` is a transient refusal: `call` returns `.refused` with class transient, and the attempt is unchanged. InvalidHandle, InvalidState and PublicationUncertain stay host faults.
3. On any remaining failure:
   - If the class settles, the `settle` op moves the attempt into `settlement`.
   - If the class is transient, the attempt stays in place.
   - Return `.refused`.

Two things are deleted:
- The error-returning arms `try self.refuse(err); return err;` [read driver.zig:760-768, :783-790].
- `overflowed`'s page_allocator take [read driver.zig:1113-1118].

Reference drivers (those with no `owned`) keep plain errors [read driver.zig:1286].

### 1.3 Where an outcome goes [B-3, B-12, B-25]

- **Root, residual and work turns** go to `react` (§1.5).
- **The controller boot [B-3]** goes to `react` on the succession subject. `ControllerSuccession` gains `cut: ?CutRecord`, which `current()` scopes. This follows the coordinator's Q1 answer: the boot retries transient classes with the backoff, and a settled class fails the succession with its reason through controllerPreparationFailure, as today. That function no longer receives transient refusals.
- **Admission and work start** are first turns with no row to block. They go to `apply`'s first-turn form (§1.11): the request fails with `error`, `class` and `reason`, and the fence comes from the same `fenceOf` [B-25].
- **The cut decision [B-12].** `drive` and `turnedOrRefused` no longer run `cutOf` + `reject` [read driver.zig:1708-1718]. `checkRootResult` no longer raises `.undecodable` or `.oversize` itself [read tasks/root_execution.zig:219-246 (breaker)]. Both causes join `certified_publication.decide`'s closed set [read tasks/certified_publication.zig:32-60], which is then the only source of cut refusals.

### 1.4 Carrier: the driver's life (driver.zig) [B-1, B-13, B-14, B-20, F-1]

```zig
const Life = union(enum) { live, ending: Ending, ended };
const Ending = struct {
    teardown: enum { retire, discard, close }, // fixed when marked
    lost: bool,
    key: ?Key,          // custody still held: surrender pending
    program: bool,      // program release pending [B-13]
    resident: bool,     // resident not yet torn down
    private: ?Private,  // realization only: private host and runtime still held [F-1]
};
```

**The settlement is no longer an `end` effect [B-1].** `end` returns the settlement to `apply` as a value, and step b stages it in the transaction that clears K's last slot (§1.5, L12). The owner's end order, "retries the surrender, then releases and tears down", is kept.

`end(teardown)` works as follows:
- From `live`, it **marks** the driver first. Marking is infallible: the attempt's key moves into `Ending.key` according to the `mark` row of §1.1. [r3 M-1] When the committed slot names K, marking releases K from `namespace.custody` instead (infallible, no arrival).
- It then runs its effects in a fixed order. Each effect clears its own field when it succeeds:
  1. **Surrender.** Reserve, then hand custody back and append a surrender arrival to Pending (the append is infallible). A key reaches `Ending.key` only when no committed slot names it (the `mark` row), so `end` never surrenders a key whose custody a committed slot holds [N-1].
  2. **Program release.** It is fallible and returns its error [B-13]. Today `Program.close` → `release` panics [read driver.zig:424-437, :455-465 (breaker)].
  3. **Teardown.** The Kosmos retire or discard, behind the `teardown_faults` seam [B-5].
  4. **Private host.** Destroy the host and release the runtime. This applies to realization drivers only [F-1].
  5. **`finish`.**
- On a failure it returns the error and stays `ending`, lost and owning.
- From `ending`, it resumes at the first effect not yet done.
- From `ended`, it returns `InvalidState` (R1-6).

**Owned from birth, through an intrusive Reaper [B-14, B-20].**
- Every driver's storage carries `reap_next: ?*Driver`. The Reaper is a list head, so a push is a pointer write: it cannot fail and needs no capacity. [derived; T-B14 exercises a push on a failed end] This retires A7's bound, which the breaker showed has no constant to read [read driver.zig:327-332].
- Every driver is reachable from exactly one owner, from construction to `destroy` (L5). The possible owners are:
  - **Subject drivers:** the subject slot (Lifecycle.install / attempts) or a Root, with the task owner's Reaper behind them.
  - **Reference drivers** (validation and replay) [read checkpoint.zig:750-775, succession_validation.zig:285-300 (breaker)]: the calling frame's Reaper. Their `defer destroy/discard catch fence` becomes `end`, plus a push onto that Reaper when the end fails. The frame drains its Reaper before it returns. A non-empty Reaper returns the error, and the caller fences, as it does today.
  - **The realization job driver [F-1, B-13]:** the job's Reaper (below).
- The scheduler retries one Reaper end per pass. `close` drains every Reaper, and a non-empty Reaper returns an error that the caller fences on [read checkpoint.zig:764-765].

**The realization job driver [F-1].**
- Today switchOn opens the driver, then runs `errdefer abandon(driver)`. `abandon`, `destroyHost` and `releaseRuntime` all panic [read tasks/realization.zig:163-215].
- In v2 the driver is registered with the realization job's Reaper when it is constructed. Its private host and runtime are `Ending.private`, and switchOn returns errors.
- It has no certifier, so its attempt is always `none` [read final-deltas lead 1], and its end runs only effects 3-5. discardResident fails only with Busy or InvalidHandle [read final-deltas lead 1]. Those errors go back to switchOn's caller, and the Reaper retries the end.
- All three panics are deleted.

Also deleted:
- `discardUnadopted` [read driver.zig:1950-1957];
- the `openRestarted` composite;
- the `errdefer discardUnadopted` in `openCapsule` and in the Root restore [read driver.zig:576, :1624].

`Root.swap` becomes: `move` the attempt into `next` (copy, then adopt, through `call`); set `owner.driver = next`; then `end(.retire)` on the old driver, which is now keyless. If that end fails, the old driver goes to the Reaper.

### 1.5 One subject transition, one effect executor, one fence function (tasks/cut_refusals.zig → tasks/turn_verdict.zig) [B-1, B-4, B-6, B-9, B-15, B-24, N-1, N-3, m-4, m-6]

```
react(subject, row, input: Outcome | Command) -> Step
  scoped = if (row.cut == null and input == .ok) .fast else current(row)       [B-24]
  plan   = Verdict.plan(scoped, input, cancelling, moment)                      // pure and total
           where cancelling = (input == Command.cancel) or cancels(row)
         = { row', end: ?teardown, park: bool, settle: ?Settlement, pace, blocker, event, hint }
  apply(plan):
    n. if scoped.record != row.cut: its own transaction writes only the lifted record,
       under the `lift` command (§1.6) [m-5]; commit                                [B-6]
    a. driver.end(plan.end) up to the last effect; a park writes row' only and calls nothing [N-2];
       a surrender only *appends* to Pending
    b. one store transaction: write row'; if plan.settle, stage the settlement (register, record(K))
       after row' has cleared K's last slot [B-1]; blocker; event; commit
       (here a drop report is consumed only by a settled refusal's own row, L3) [N-2]
    c. pacing deadline and runnable changes
  fenceOf(failed step) = (the subject's resident exists after step a)
                      or (plan.settle != null and step b did not commit)            [B-4, B-9]
```

**Plans by kind:**
- A **settled** plan ends the driver with `.discard`. Its settlement is a value until step b stages it.
- A **transient** plan parks in the committed-state arm (§1.5.1), then ends the driver with `.discard` [m-6]. The park writes no slot [N-1].
  - If the committed slot names K, `end` tears down without surrendering, and custody stays with the slot.
  - If K is fresh, `end` surrenders it. That is not a fence (B-4).
- **Every refusal plan (settled, transient, abandon) ends with `.discard` [m-6].**
  - `retire` is never used on a refusal path. It remains only for ends off that path: Root.swap's keyless old driver, and a turn's completion.
  - `discardResident` fails only at lease acquisition, before any Kosmos effect [read Kosmos boundary/host.zig:1082-1084 (breaker)]. So the `teardown_faults` seam, which fails before the Kosmos call, is exact.
- A **publication or suspend** plan keeps the driver live. Its resident exists, so any failed commit fences. This is today's "Kosmos may be ahead" fence [read tasks/root_execution.zig:146-148], now produced by `fenceOf` [B-9].
- A **command** plan (cancel or advance on a parked subject) has no resident and no settlement, so it never fences. (T-L9 command cells)
- **Abandon is the command's transition [SIM-1, SIM-2, N-3].** For every subject, the residual included, an admitted cancel on a refused row is an abandon plan applied in the command's own transaction. row' clears the refused turn's outer operation (or pending), the cut record, the blocker and the runnable `until`.
  - [N-3, r3 M-2] The abandon bumps execution_revision. Its exact archive shape:
    - control_revision + 1;
    - execution_revision + 1;
    - checkpoint, outcome and guest_work unchanged;
    - cancellation set and not applied;
    - outer operation (or pending) cleared;
    - cut cleared;
    - blocker cleared.

    For the root, `task.cancel` bumps both task.revision and the root operation's execution_revision. The runnable `until` is in memory, so it is dropped without an archive trace.

  - [N-3] An abandon can also come from a refusal on a row that was already cancelling (SIM-3). It has the same shape, committed in that refusal's step b, except for control_revision, which only a command bumps.
  - [N-3, r3 M-2] The validators admit exactly these transitions, each through an early abandon branch that runs before any execution replay (§1.6).
  - A live driver ends with `.discard`, and the cancellation runs from the last committed checkpoint.
    - A fresh K is surrendered by `end` and decided at the drain.
    - A K that the cleared slot named is decided in the command's own transaction, through `retireDisplaced` → `decide` [read certification.zig:1718-1735 (breaker)] [N-1].
 Today only the root has this (abandonRoot [read tasks/cut_refusals.zig:348-368 (breaker)]). The residual's cancel only passes the gate and leaves the turn for the scheduler to rerun [read succ5/sim-e10.md Part 2: residual.cancel@5]. A cancel is refused only when the refused turn is itself a cancel (docs/native-single-binary.md:783-784, as sim-e10 Part 2 cites it).

**Surrender arrivals are not fence inputs [B-4].**
- They live in Pending and survive a rollback, because they are re-flushed by epoch [read certification.zig:1269-1284].
- `decide` gates them on `parked()` at the drain, so a surrender never takes K while a committed slot names it [read certification.zig:1738-1744].

**Fence sites replaced by `fenceOf`.** It replaces every refusal-arm fence:
- tasks/cut_refusals.zig:305;
- tasks/root_execution.zig:148;
- tasks/controller_residuals.zig:1079;
- tasks/workspace_execution.zig:1259 and :1670;
- tasks/workspace_guards.zig:808 and :910;
- tasks/workspace_start.zig:592 and :598;
- tasks/admission.zig:93-97 and :100 [B-25].

It also covers the suspend span (workspaceSuspendPump [read tasks/workspace_execution.zig:1171-1213, :1246-1314 (breaker)]) [B-9].

**Custody law [N-1] (L16).**
- Custody of a key passes to a row slot only in the transaction that commits that slot, on every path.
- With the capsule arm gone, the only transaction that writes an attempt into a slot is the ordinary suspend commit (root, residual and work).
  - In it, the live driver keeps K as `armed` until the commit returns, and only then sets `armed.slot`.
  - A failed suspend commit fences, because the resident exists (L9, T-B9b). K's holder is still the driver.
- No park, refusal plan, command plan or step n writes an attempt into a slot. Abandons and settled plans only clear slots.

**The cleanup `blocked` event changes a client-visible revision [B-8, m-4].**
- Appending an event raises the task's `event_high` and stores the event at the task's revision [read tasks/records.zig:185-209]. The controller's runtime cut compares against `event_high` [read tasks/controller_context.zig:272].
- v3 therefore commits the event as an ordinary task transition that bumps `task.revision` by one, as reopenRoot's `controller.reopen-limit` already does when it blocks [read tasks/cut_refusals.zig:513-524].
- A client holding the old revision gets the usual revision conflict and re-reads.
- It happens once per {residual, control_revision, premise digest} (L13). The docs text states it. This replaces A12.

**Transaction names.**

- The root's two commits for a refusal (`controller.outer-suspend`, then `controller.cut-refused` [tested: F6 (B)]) become one step-b transaction named `controller.cut-refused`. The residual's two commits merge the same way.
- So the "record fails → storage open" controls keep their injection point [read test/protean/native_tasks.zig:14062-14065, test/protean/workspace_programs.zig:20448-20449 (breaker)].

### 1.5.1 Park: one arm, the committed state [N-1, N-2, m-1, B-2, B-7]

`park(subject, row) → row'` has one arm. It serves every transient plan of every subject: root, residual, work and boot.
- **The slot.** row' keeps the subject's committed slot unchanged.
  - For a `.requested` root, that is the checkpoint plus the committed control and quantum (A8).
  - For the boot, it is the succession row's committed state. The boot restarts from scratch: `driveControllerBoot` re-opens with `openSelected` [read tasks/controller_succession.zig:425-460 (breaker)] [m-1].
- **No Kosmos call [N-2].** The live capture past the committed point is destroyed with the resident at teardown [read Kosmos interpreter_v2/resident.zig:1508-1512 (breaker)].
- **The key [N-1].** `end(.discard)` tears down [m-6].
  - If the committed slot names K, nothing is surrendered and custody stays with the slot.
  - If K is fresh, K is surrendered.
- **The drop report** is consumed as §1.5.2 derives.

**Deleted [N-1, N-2].** The capsule arm and decision (c) are deleted. A turn that had begun advancing no longer parks its capsule at a transient refusal. It retries from its last committed suspend instead; §4 gives the cost.

**No nesting, no degrade.** A park calls nothing, so no refusal can arise inside a plan. There is nothing to degrade and nothing to nest (L15).

**The owner's Capacity text now applies only at real call sites [N-2].** The text is "Capacity is a deterministic refusal that takes an ordinal and blocks". It applies at every real call site, because every refusal there reaches `Verdict.plan`. The tension the re-check found, a Capacity inside a park that took no ordinal, has no site left.

**Why this realizes B-2 and B-7:**
- B-2's ruling asks for a `.requested` turn to be parked as checkpoint plus control, without `hand`. That is this arm.
- B-7's ruling asks for a work to retry from its last parked state. That is this arm too.
- D6-rulings-2 extends the arm to every subject and every transient refusal.

### 1.5.2 The drop report under the committed-state arm: derivation [N-2]

The owner text presupposes a turn that continues after the drop: "OutOfMemory is transient, takes no ordinal, and its omission rides to the next publication or refusal." Under the committed-state arm the turn restarts instead. Each case below is derived from what an omission row is and what consumes it.

**What an omission row is** [read certification.zig:926-947, :3090-3121]:
- An omission (`Overflow`) row is keyed by (pair, ordinal). It carries:
  - an `outcome` (publication or refusal);
  - the dropped key and bytes;
  - a boundary reason.
- It is written in an outcome's transaction, at that outcome's ordinal. It increments the pair's `overflow`, and under probation also `omitted_publications` or `omitted_refusals` [read :3115-3120]. Those counters feed `Statistics` [read :4092-4095].
- So an omission row is the evidence-side record of an outcome whose capture is missing. Its consumer is that outcome.
- A row with no outcome has no ordinal, and so no key [derived]. v2's park-time row had exactly this defect.

**Notation.** At the transient refusal, the driver holds the report D = dropped{K, bytes}, and S is the subject's committed slot.

**(a) S names K.** This is a resumed turn. S = {capsule P0, attempt K with copy C0}, where C0 is K's record at P0, taken by the suspend that committed S (L16).
- The retry restores S: the capsule P0 and, through `adopt`, K's capture as C0 [read driver.zig:586, :1335-1348 (breaker)]. The guest then re-executes from P0 under K.
- K's eventual outcome carries C0 plus the capture of the execution that produces it. That capture is complete for that outcome [derived]. This needs no determinism, because the record describes the execution that actually publishes.
- The execution D described, from P0 to the drop, is discarded with the resident. No outcome ever publishes it.
- An omission row for K would therefore state that K's outcome lacks evidence, which is false. **No omission is owed.** The park discards D.
- The same holds after a restart: D is in memory and is lost, and restore re-adopts C0.
- If restore's `adopt` is itself refused, that is a new outcome at a real call site with its own class:
  - a transient class parks again, and S still names K;
  - Capacity with nothing armed settles as `missing`. K's refusal row then records K's evidence as unavailable in full, which subsumes D [derived].

**(a′) S carries D.** The drop happened earlier and its retry succeeded. A suspend then committed S with D as its omission (the `copy` row on `dropped`). Later the turn refused transiently.
- D's committed carrier is S. The driver's D is the same report, so the park discards the driver's copy, and S keeps D.
- The retry restores S, and openCapsule returns D to the driver [read driver.zig:574-584]. The turn resumes from S without capture, because `arm` leaves `dropped` unchanged.
- D rides to the turn's next publication or settled refusal, and that row records it. This is the owner text taken literally.

**(b) K is fresh.** No committed slot names K, and S does not carry D. An example is a `.requested` root, whose S is a checkpoint.
- K's custody was surrendered at the drop (B-11) [read driver.zig:1124]. `decide` releases K at the drain, because no committed slot names it [read certification.zig:1738-1744]. No outcome under K will ever exist.
- The retry restarts from S. It re-executes every step K had captured, because K was armed after S was committed.
- The retry's outcome is captured under the key the retry arms (a fresh key, or S's own key). Or it is unselected, and then its omission is the selection's own (§1.1). Either way, the outcome's evidence does not depend on D [derived].
- **No omission row is owed, and nothing could consume one.** It would have to do one of two things, and both fail:
  - take an ordinal of its own, which "takes no ordinal" excludes;
  - attach to the retry's outcome, whose capture is complete. That would misstate the outcome and inflate `omitted_publications`.

  The surrender makes D moot, and the park discards D.

**L3 in v3.** Every drop report is consumed exactly once, by exactly one of:
- the next publication's row (case (a′), and the continuing turn after a successful retry);
- a settled refusal's row, for example a second Capacity, which keeps {key, bytes};
- the restore (a) or the surrender (b) that makes it moot. The park is where (a) and (b) are recognized and D is discarded.

A suspend that commits D into S carries the report; it does not consume it. `arm`, `move` and restore preserve it.

**At a pair change [B-15, revised].**
- v2 recorded a report whose pair changed "as an omission row on its own pair" at step n. That row has the same defect: it has no outcome, so it has no ordinal on its own pair [derived from the key above].
- v3 lets such a report ride, like (a′), to the turn's next outcome. That outcome's row records {key, bytes} on the outcome's pair, the pair `omitMissing` already uses [read certification.zig:2985-3006]. Step n consumes no report.
- This changes the carrier in the B-15 ruling ("on its own pair"). [r3 Q6] Accepted: it is the carrier the owner's own text names ("its omission rides to the next publication or refusal").


**Consequence for the owner (reported to the coordinator).**
- A transient refusal no longer leaves an omission row for a capture that the retry re-captures, or that no outcome will use.
- The overflow count and the probation omitted counts then count only outcomes whose evidence is actually missing.
- The rule's purpose holds:
  - the caller never sees the drop;
  - the drop takes no ordinal;
  - every outcome's evidence is complete or has its omission row.

**The rewritten fe351b94 test** "two OutOfMemory drops on a requested turn keep its dropped attempt" [read test/protean/native_tasks.zig:14126-14167] is case (b). A `.requested` root's S is a checkpoint, so K is fresh. The test is renamed "two OutOfMemory drops on a requested turn restart it without an omission", and it asserts:
- no host failure, and `execution_revision == 1` once the retry publishes;
- zero publication or refusal overflow rows for the task (`rows == 0`), so no row carries K;
- K is released at the barrier after the park, and the L1 count is clean;
- the publication's key K′ ≠ K has a job row, so its evidence is present (A13).

Cases (a) and (a′) get their own tests in T-N2 (§6).

### 1.6 One verdict over one scoped record [B-3, B-6, B-19, N-3, m-5, m-7]

- `Verdict.plan` is the only function that returns blocks, abandons, runs or retries.
- It accepts only `Scoped`, which only `current()` constructs.
- `current()` covers four subjects: the root operation, the residual, the work, and the controller succession [B-3].
- The `pub fn verdict(case: Case, …)` and the callers' `Case` literals are deleted [read tasks/cut_refusals.zig:122; tasks/scheduling.zig:348-351; tasks/workspace_execution.zig:1472-1478; tasks/workspace_guest_validation.zig:429-437; tasks/workspace_control_validation.zig:627-637].

**Normalize, then act [B-6].** A decision whose `current()` differs from the stored record commits the lift in its own earlier transaction (step n). It writes only the lifted record, using today's lift [read tasks/cut_refusals.zig:66-70 (breaker)]. The effect follows in its own transaction. So the archive shows the decision's input before the effect that may clear it.

**Validators.**
- They decide every transition on its before row's stored record. That record is now always the input the executor decided on [derived from step n].
- A bare-lift transition is admitted only under L14 [B-6, B-19]. This replaces cutTransition's rejection of every bare lift [read tasks/workspace_control_validation.zig:575-598].
  - The validator recomputes `premises(task, turn)` from the archive's rows at that revision. The inputs are those of cut_refusals.zig:34-54: runtime identity, profile, and the turn's runtime and realization revision.
  - It requires stored == recomputed, and never trusts the stored digest. Today's validator builds its base from `after.premises` [read tasks/workspace_control_validation.zig:563-571 (breaker)].
  - It admits the lift iff recomputed ≠ before.premises, or the turn's pair is fenced in the archive.
- **The fence lookup (A9), decided by evidence [B-19].**
  - A pair's fence lives in a single `PairState` row per pair, where `fenced` goes 0 → 1. `put(.pair, pair, value)` overwrites that row [read certification.zig:137-170, :3233-3238].
  - A pair is never unfenced, and every fenced pair is re-committed at startup [read certification.zig:470-490].
  - So the archive holds the final row, not a history. "Fenced at that revision" cannot be derived from the certification rows in order.
  - Adding a revision to PairState would not give an order either. A pair fence is namespace-wide. It is raised at a certification verdict that belongs to no subject's revision, and no durable clock is shared by PairState rows and subject rows: the store's `transition_epoch` is a field of the in-process Store, initialized to 2 and advanced per transaction [read store.zig:224, :420]. That it is never stored in a row is [assumed]; it is checked at step 8.

  - **v3 takes the derivation, with no format change.** L14's fence case checks that the pair is fenced in the archive's final PairState row. Fences are monotone, so this admits exactly the lifts whose fence exists. Archive-format consequence: none.
  - **Remaining gap.** A lift placed earlier in revision order than its real fence is still admitted. Closing that needs a durable store-wide commit sequence in both PairState and every subject transition row, which is two format changes. v3 does not take them; see §7 Q7.
- **The lift-only transition's command shape [m-5].**
  - Step n's transaction is the only lift-only transition, now that the capsule arm is gone.
  - It records a new command arm, `lift = { execution, control }`, in the work's `PublicationCommand`. The residual's and the root operation's transition records get the same arm [assumed: step 8 checks their record types].
  - [r3 m-6] The succession gets it too: `validateControllerSuccession` [read tasks/workspace_publication.zig:620 (breaker)] gains the lift and L14's recompute. The `lift` tag is a new arm of a serialized union, so the archive format changes. Step 8 follows the repository's existing archive-format version rule, with no compatibility shim (owner: PAREDROS ships without legacy or prototype-data compatibility).
  - Its acceptance is `commandLift`:
    - execution and control equal before's (no revision bumps);
    - every field except `cut` equals before's;
    - L14 holds on the cut.
  - `commandPump`'s checks assume pump progress [read tasks/workspace_control_validation.zig:396-431], and they never see a lift.
- **Abandons [N-3, r3 M-2].**
  - v3's arm in `changeControl(.cancel)` is not enough: every validator treats an execution bump as an executed and published segment and replays it, so the v3 shape was rejected before the arm mattered [read D6-recheck-v3.md M-2 (breaker)].
  - [r3 M-2] The abandon is its own validated transition. The work, residual and root validators each get an early branch, modelled on the observer-succession branch [read tasks/workspace_control_validation.zig:116-124 (breaker)]. The branch applies iff `Verdict.validate(before, input) == abandons`, and checks the exact shape of §1.5: execution + 1; checkpoint, outcome and guest_work unchanged; outer, cut and blocker cleared; cancellation set and not applied. It returns before runtimeProgress, outerProgress and guest replay. The residual's branch runs before `progress()`. The root's branch checks both task.revision and the root operation's execution_revision.
  - `abandonedTurn` [read tasks/workspace_guest_validation.zig:394-418] is deleted, or reduced to a call of the branch, whichever step 8 finds smaller. Its `Case` literals go with the others. The SIM-3 abandon (a refusal on a cancelling row) reaches the same branch with input = the refusal.
  - m-7: the residual validator has no cut checks today [read grep (breaker)]. It gains the same three: a refusal, a lift under L14, and a clear by an abandon. So L7's validator half covers residuals.
- Validators keep v1's second entry point, `Verdict.validate(before_row, after_row, moment)`. It calls the same private pure decision as `plan`, on the before row's stored record. After step n, that record is always the executor's input [derived].
  - v1's clause "decide on the after row's record when it is a lift" is deleted: a lift is now its own transition, and L14 checks it.
  - The executor has no after row at decision time, so it cannot call `validate`. [derived] That keeps the R5-1 shape (an executor deciding on a raw record) unexpressible.
  - `Scoped` keeps a single constructor, `current()`.

### 1.6.1 The blocked boot's way out [m-1, B-3]

"One rule for all subjects" gives the boot the same exit as the others.
- **Resume, reopen and status.** `gateResume`, `reopenRoot` and `task.status` read only the root operation today [read tasks/cut_refusals.zig:491-513; client.zig:572-585 (breaker)]. Each gets a succession variant, used while the task's `controller_succession` is set:
  - `gateResume` admits against the succession's `cut`.
  - A resume reopens the boot and counts toward the reopen backstop. At count ≥ 8 the resume fails with `PublicationRefused` (-32012), and the boot blocks with class `unclassified`, as the root does.
  - [r3 m-3] The boot restarts from scratch, so for it "its guest has run since" means "committed progress since". Each boot reopen therefore counts toward N=8, and the 8th fails with -32012 whatever the fixture does between reopens.
- **Cancel [r3 m-2].** On cancel, a blocked boot's verdict is "runs": the boot aborts through Canceled. `pumpSuccession` checks Canceled before the cut gate, so a blocked cut never holds a cancelled succession. The succession's end, aborted or done, clears the boot's held `publication_refused` blocker.
  - `task.status` returns the boot's `refusal`.
- **Premises.** `premises()` gets a `.succession` variant [read tasks/cut_refusals.zig:34-54]. Its inputs:
  - the common `runtime_identity` and `profile.digest`;
  - the succession's `successor` runtime digest;
  - its `converter` digest;
  - its `policy` digest.

  Each is "-" when absent. The fields are read at state.zig:290-310. That these are the boot's runtime inputs is [assumed], and step 6 checks it against driveControllerBoot.
- **The deadline.** The boot's pacing deadline lives on the parent task's runnable entry, in memory, so a restart loses it, as it does for every subject (§1.8). The count is durable in `ControllerSuccession.cut`. So the first retry after a restart runs at once, and the block still comes at the 3rd attempt.

### 1.7 The hint comes from the verdict

At the point where `PublicationRefused` is raised, `hint = Verdict.plan(current(row), cancel).blocks ? change_premises : cancel_or_change_premises`. `plan` derives `cancelling` from `command == .cancel or cancels(row)`, as the work gate does [read tasks/workspace_control.zig:458-463 (breaker)]. host.zig reads the hint instead of `record.cancel` [read host.zig:226-233].

### 1.8 Pacing lives on the runnable entry [B-3, B-22]

- `runnable` becomes `ArrayList({ subject, until })` [read tasks.zig:72].
- A transient plan sets `until = now + min(5 s, 100 ms·2^((count-1) mod 3))`. That is today's step `(refusals - 1) % retries` [read tasks/cut_refusals.zig:214-216 (breaker)], so the waits are 100 ms and 200 ms and the 3rd refusal blocks (owner: "blocking at the 3rd attempt"); the waits start over at each reopen [B-22].
- Any other plan clears `until`, and so does removing the entry.
- The boot sets `until` on its parent task's entry [B-3].
- Every deadline is in memory and is lost at a restart. The count is durable, so the first retry after a restart runs at once [m-1].
- The `Pacing` table and its 16-slot bound are deleted [read tasks/cut_refusals.zig:195-232].

### 1.9 Arrivals: settlements ride with row', surrenders queue [B-1, B-4, B-11, B-15]

- **Pending holds only surrender arrivals [B-1].**
  - The refusal arm of `Pending.action`, the parked skip in `Pending.flush` [read certification.zig:977-997], and `refuseAttempt`'s append path [read certification.zig:3335-3372] are deleted.
  - A settlement is staged by `Owner.settleIn(subject, settlement)` inside step b, after row'. The function registers the artifact and runs `record(K)`.
  - The fence barrier, `close`, `idleWait` and the selection commit in `arm` therefore cannot flush a settlement, because no queue holds one. (L12; T-B1) That is the obligation the breaker gave for every barrier path.
- **Surrender.** Reserve, then an infallible append. It is decided at the drain through `parked()`, and it is re-flushed by epoch after a rollback.
  - `settleUnparked`'s barrier is removed from both surrender and refusal [read certification.zig:2316-2328, :3368-3372]. A surrender returns once custody is handed back (R1-3).
- **Spool [B-1].** The refusal captures' `retained` count and `saveExcess` spool [read certification.zig:3355-3364] go away with the queue. A settlement's record is one object write in step b. CaptureSpool's other users are checked at implementation: it is deleted if none remain.
- **Slots.** `slots(subject)` enumerates only attempt keys: the root's `pending.attempt`, the residual's and the work's `outer.attempt`, `guard.reference.attempt`, and the subject's request stage when its key equals the settled key. A dropped key is not a held key [B-11].
- **Marks.** The `settled` and `retired` epoch marks and the markSettled assert [read certification.zig:1709-1715, :2978-2983] are deleted. A settlement is staged once, in the transaction that commits it, and a rollback discards it with that transaction.
- **A drop report at a pair change [B-15, revised by N-2].**
  - `openCapsule` no longer replaces a mismatched omission [read driver.zig:579-584].
  - `certified()` no longer drops one [read driver.zig:1265-1268].
  - The report rides to the turn's next outcome, whose row records it (§1.5.2; Q6).

### 1.10 The drop path does not allocate: Kosmos `Certification.drop` on #92 [B-23, m-2]

**The pinned-Kosmos check, as the ruling required.** Pinned Kosmos has no call that disarms a capture without materializing it.
- The Certification API is `attach`, `detach`, `follow`, `arm` [read Kosmos boundary/host.zig:1296], `takeRecord` [:1303], `adopt` [:1314], `executing` [:1320] and `planned` [:1326]. There is no disarm or drop.
- `takeRecord` destroys an unstarted attempt without allocating, but it seals a started one into the caller's allocator [read Kosmos interpreter_v2/resident.zig:1200-1221].
- `retire` destroys the attempt without materializing it, but it ends the resident [read Kosmos interpreter_v2/resident.zig:1508-1512 (breaker)].

**The Kosmos API on #92, as built [m-2].** It is commit 657c1a7d, based on b292c988 and pushed to perf/direct-evaluator. 67cfb7e2 follows it with one line in src/compiled/source_tests.zig. The pin target is 67cfb7e2.

- `Certification.drop(host, resident, key) errors.Error!Dropped` sits in boundary/host.zig next to `takeRecord`. `Dropped = union(enum) { dropped: ?u64, unstarted, key_mismatch, settled }`. It delegates to `Resident.dropRecord(key)`:
  - **Evidence for K already settled** (`.attempt` or `.sealed`): `.settled`, and the evidence stays in place.
  - **No attempt, or an attempt for another key:** `.key_mismatch`, and the attempt stays armed.
  - **K's attempt, not started:** destroy it, `.unstarted`.
  - **K's attempt, started:** measure, destroy, `.dropped = bytes`. If the measure pass fails, destroy anyway with `.dropped = null`.
  - **Errors:** InvalidHandle (bad handle), InvalidState (released resident), PublicationUncertain (pending switch), and Busy (registry re-entry). A fence does not stop it.
- `Attempt.measure(open)` runs `projection.encode` with an allocator that records the one length `encode` requests and refuses it. `encode` measures first and then requests exactly that length [read Kosmos semantic/projection.zig:933-936]. So `measure` returns the sealed length, allocates nothing, and agrees with `takeRecord` by construction (KT-1 checks it).
- [step 0, 2026-12-08] A first form added `projection.measure` to semantic/projection.zig. That file is part of the packaged core's source identity [read Kosmos src/semantic/source_identity.zig], so the change made `semantic_packaged.zig` stale and failed eight lineage and guest tests that are bound to the core. The refused-allocation form touches only files outside that identity (semantic/certification.zig, interpreter_v2/resident.zig, boundary/host.zig). The packaged core, its digests and Protean's view of them are therefore unchanged.
- `Certification.copyRecord(host, resident, output, key) errors.Error!?[]u8` [B-16, m-2] has takeRecord's four arms, without the destroy:
  - settled `.attempt` → sealed closed;
  - settled `.sealed` → a copy of its bytes;
  - K's attempt started → sealed open;
  - unstarted, or no attempt for K → null, with the attempt left armed.
- **Wasm ABI.** The new calls are Host functions, not kernel exports. The kernel wasm ABI exports a fixed operation list [read Kosmos src/kernel/abi.zig:28-46], so the ABI is unchanged.
- **Verification:**
  - KT-1..KT-5 pass in check-compiled group third: 51 passed, plus 1 skip that predates the change [tested: k92-logs/third6.log].
  - A mutation of the change fails all five [tested: k92-logs/mut1.log].
  - TigerStyle passes [tested: k92-logs/tiger2.log].
  - The Host API reference is regenerated and checked [tested: k92-logs/gen3.log, checkapi3.log].
  - **A gap in my step-0 gate.** I ran only check-compiled group third locally. Hosted CI's Qualify / compiled-first lane failed on 657c1a7d in src/compiled/source_tests.zig, "compiled-path token scans pass and find the expected capacity owners and sites": `certification.zig:144:33: AmbientAllocator at 'vtable'`.
    - Cause: `SealedLength.allocator` builds an Allocator vtable, and certification.zig is on the compiled path.
    - Fix: the coordinator adds a reviewed scan entry `{ certification.zig, allocator }`, matching projection.zig's, in a follow-up #92 commit.
    - Consequence: the Protean pin target moves to that commit (step 0d).
    - Lesson for the gate: a change to a compiled-path file needs group first (the source token scans) as well as the group holding its tests.



Protean deletes `overflowed`'s page_allocator take [read driver.zig:1113-1118]. The drop path has no allocation left that could fail.

### 1.11 First turns [B-25]

Admission, work start and the boot's settled class run `apply` in its first-turn form:
- Step b is the request's own failure transaction. A first turn parks nothing, so no slot names K, and a settlement there satisfies L12 trivially.
- `fenceOf` is the same function.
- admission.zig's errdefer `end`-or-fence and its unconditional fence [read tasks/admission.zig:93-97, :100 (breaker)] are deleted.
- The request fails with the `Refusal`'s `error`, `class` and `reason`.

### 1.12 The publication arm and the suspend [B-9, B-17, B-24]

- A publication or suspend is a plan whose driver stays live. Its commit fails under `fenceOf`, so it fences: the resident exists.
- A cut refusal that comes out of `decide` is an `Outcome.refused` input to `react`. So no fence installed for a publication ever covers a refusal arm.
- `handed` ends when the job row is staged (the `stage` op) [B-17]. At the commit, the key therefore has one holder, the staged job row.
- A publication on a row with `cut == null` never calls `current()` [B-24]. (T-B24)

### 1.13 Realization leads [F-2, F-3, F-4, nits]

- **F-2, validateProducer [read tasks/workspace_realization.zig:205-209 (final-deltas lead 2)].**
  - The family comes from `rootFamily(root)`.
  - `deps.len == 2` holds if and only if the producer is packaged.
  - `deps.len == 3` holds if and only if it is authored (producer == root, bytes equal).
  - `IncompatibleRuntime` maps to `InvalidArchive` in this validator.
  - The validator's own manifest branch is deleted, which removes a second family producer (class C).
- **F-3, the families map [final-deltas lead 3: types.zig:908].** `runtime_cache.families` gets a bound: at most one family per held runtime, so at most `host_capacities.runtime` (256) entries [read driver.zig:327-332]. An insert beyond the bound returns Capacity. Whether the entries really are tied to held runtimes is [assumed]; T-F3 decides it.
- **F-4 (optional).** Not taken: D6 does not need it, and it is not simpler.
- **Nits:**
  - delete `Root.realize` if only tests use it (R23);
  - `inspectController` acquires the selected runtime once (R23);
  - remove the unused `evaluator` import at tasks/workspace_realization.zig:12 (R24).
- "Keep IncompatibleRuntime" stays. R19-R22 found no defects in tasks/workspace_realization.zig [read final-deltas].

### 1.14 Laws (checkable statements) [B-1, B-4, B-6, B-8, B-9, B-11, B-12, B-13, B-14, B-16, B-17, B-22, N-1, N-2, N-3, m-4]

- **L1 key linearity [B-11, B-17, N-1, r3 M-1].** At every commit, each selected attempt key in custody has exactly one custody holder. [r3 M-1] The debug count also checks the in-memory map: `namespace.custody` ⊆ {keys held in a live driver's `armed`/`handed`, `Ending.key`, Pending}.
  - If a committed row slot names the key, that slot is the holder.
  - Otherwise the holder is exactly one of:
    - a live driver's `armed` (with `slot` false) or `handed`, where `handed` ends at the staged job row;
    - an `Ending.key`;
    - a settlement in flight (`Refusal.settlement` or `plan.settle`);
    - a Pending surrender arrival;
    - a committed certification row.

  A live driver armed under a key that its committed slot names holds the capture, not the custody. A dropped key is relinquished and held by none of these. Checked in debug at the barrier by counting.
- **L2 record linearity [B-16].** Each evidence record has exactly one live owner: Kosmos, `Refusal.settlement`/`plan.settle`, or a Publication. A row slot's stored object is the durable owner of K's image while the slot names K. Every move between owners is infallible after its reserve. A copy (`copyRecord`) creates the slot's image and moves no record.
- **L3 drop report [B-7, B-15, N-2].** Every drop report is consumed exactly once: by the next publication, by a refusal, or by the restore or surrender that makes it moot. Concretely, exactly one of:
  - the subject's next publication row;
  - its next settled refusal row;
  - the restore that re-adopts the committed copy under the dropped key (case (a));
  - the surrender of a fresh dropped key (case (b)).

  A suspend that commits the report into the slot carries it (case (a′)). `arm`, `move` and restore preserve it. No park and no step n writes an omission row (§1.5.2).
- **L4 end [B-13].** A non-`live` driver accepts only `end` (to resume) and `destroy` (after `ended`). Each effect runs at most once, in the fixed order. `end`, `finish`, `release` and the realization teardown return errors and never panic.
- **L5 ownership [B-14, B-20].** Every driver, whether subject, Root, reference or realization, is reachable from exactly one owner (a subject slot, a Root, or a Reaper) from construction to `destroy`. A Reaper push cannot fail.
- **L6 refusal is a value [B-9].** Every Kosmos call that an owned driver makes while its attempt is not `none` returns an `Outcome`, including `retainCapsule`, `copyRecord` and `adopt`. No `Refusal` crosses `pumpRunnable`'s `else => return err` [read tasks/scheduling.zig:147-153].
- **L7 one verdict [B-3, N-3, r3 M-2, r3 m-2].** blocks, abandons, runs and retries for any subject (root, residual, work or succession) and any command come only from `Verdict.plan(Scoped)`. The record a decision decides on is committed no later than its effect. The validators admit exactly the abandons the verdict produces, for works, roots and residuals (m-7), through their early abandon branches, which replay no execution [r3 M-2]. The succession's abort on cancel is the verdict's "runs" for a blocked boot [r3 m-2].
- **L8 one cut source [B-12].** Every cut refusal comes from `certified_publication.decide`, whose closed set includes undecodable and oversize.
- **L9 fence [B-4, B-9, B-25, N-1].** A failed commit inside `apply` (step n, step b, a publication, a suspend, or a first-turn request) fences if and only if the subject's resident exists after step a, or the plan's settlement did not commit. Surrender arrivals are not inputs. No other refusal-path fence exists. Named cell: {fresh adaptive K, transient, the commit of step b fails} → not fenced, K surrendered, and the L1 count clean.
- **L10 hint.** The recovery hint offers `cancel` if and only if `Verdict.plan(current(row), cancel)` does not block.
- **L11 pacing [B-22].** While a subject stays runnable, its next transient retry comes at least min(5 s, 100 ms·2^((count-1) mod 3)) after its latest refusal, for any number of subjects, the boot included.
- **L12 settlement [B-1].** A settlement for K commits only in a transaction after which no committed slot names K. It is staged only in the step-b transaction that writes row', and no queue holds a settlement.
- **L13 cleanup progress [B-8, m-4].** An automatic cleanup step that the verdict blocks returns no progress. Its record is one task transition that bumps `task.revision`. It is re-issued only after the residual's control_revision or its premise digest changes.
- **L14 lift admission [B-6, B-19, r3 m-6].** For every subject, the succession included [r3 m-6], a validator admits a bare-lift transition, recorded under the `lift` command, if and only if the premise digest it recomputes from the archive's rows equals the stored digest and differs from before's, or the turn's pair is fenced in the archive. This checks that the fence exists, not when it came (§7 Q7).
- **L15 no nested verdict [B-2, N-2].** A plan's effects never feed a second outcome into `Verdict.plan`. A park makes no Kosmos call, and a failed `end` effect is a fence input, not an outcome. The v2 degrade clause is deleted with the capsule arm.
- **L16 custody moves on commit [N-1, r3 M-1].** Custody of a key passes to a row slot only in the transaction that commits that slot, on every path. Today that is only the ordinary suspend commit. If that commit fails, L9 fences, and the driver still holds the key. [r3 M-1] It holds in the in-memory map as well as in the abstract holder: a driver that stops holding a slot-named K (`end` or `drop` with `slot`) removes K from `namespace.custody`.


## 2. Why each defect cannot occur

### Classes [B-1, B-2, B-9, B-12, B-25]

- **(A) A refusal leaves its call site as an error.**
  - `call` has only two results, `ok` and `refused`. It now covers every Kosmos call an owned driver makes while its attempt is open, including retainCapsule, copyRecord and adopt [B-9] (§1.2, L6).
  - Each result has a destination: `react` for subjects, including the boot [B-3]; `apply`'s first-turn form for admission and work start [B-25].
  - Plans make no Kosmos call at all [B-2, N-2] (L15).
  - So no refusal can reach `else => return err` [derived].
- **(B) Attempt end under error.**
  - A driver is marked first, and its effects are resumable fields of `Ending`.
  - Every driver has an owner from birth: a subject slot, a Root or a Reaper, and the Reaper is intrusive and cannot fail [B-20].
  - One function, `fenceOf`, computes the fence [B-4] (§1.4, §1.5, L4, L5, L9).
  - The panics in `release`, `abandon`, `destroyHost` and `releaseRuntime` are deleted [B-13, F-1].
- **(C) More than one producer for a decision.**
  - `Scoped` has one constructor, `current()`, for all four subjects [B-3].
  - Cut refusals have one source, `decide`, with undecodable and oversize moved into it [B-12].
  - Validators read the persisted input. Step n makes that input the executor's, and L14 checks the lift itself [B-6].
  - validateProducer's second family producer is deleted [F-2].
- **(D) The attempt moves piecewise.**
  - One tag holds the attempt, the table of operations is total, and no stored state holds a taken record [B-10].
  - Settlements are values until the one transaction that clears K's last slot [B-1]. Custody reaches a slot only in the transaction that commits it [N-1] (L16).
  - A drop report is consumed exactly once: by an outcome's row, or by the restore or surrender that makes it moot (L3, §1.5.2) [N-2].

### Admitted findings

| finding | construction element (why it cannot occur) |
|---|---|
| E5-R1-2 residual cancel rejected; hint names it | §1.5: `cancelling` comes from the command itself [SIM-3]. The admitted cancel is an explicit abandon in its own transaction [SIM-2], so the refused turn cannot rerun, and a dispose after it is admitted [SIM-1]. §1.7: the hint is the verdict on `cancel`. Simulator-confirmed on 89fc090e (residual.cancel@4/@5, residual.dispose@6). |
| E5-R3-1 automatic residual cancel exits 74 | `react(.., Command.cancel)` returns a Step. A blocked step records one `blocked` event and returns no progress [B-8] (L13). |
| E5-R6-1 hint names a refused command | L10. |
| E5-R15-2 pump/beginAdvance refusal → host failure | §1.2, L6. The sites now include retainCapsule, copyRecord and adopt [B-9]. |
| E5-R17-1 drive/complete drop the reason; boot transient | §1.3: first turns get the `Refusal` value. The boot is a `Scoped` subject with a durable count [B-3]. |
| E5-R2-1, E5-R4-1 split fence | `fenceOf` with settlement-only inputs [B-4]. The publication, the suspend and admission use the same function [B-9, B-25]. |
| E5-R13-1 reject settles before lose | §1.4: mark first. The settlement is a value that step b stages [B-1]. A failed step b drops it from memory and fences, and the deterministic re-run re-refuses after the restart. |
| E5-R15-1 discardUnadopted panics | §1.4: deleted, with an intrusive Reaper [B-20]. The R15-1 witness keeps a product-path variant [B-21]. |
| E5-R9 item 3 refuseAttempt partial failure skips relinquish | §1.9: no refusal queue, so the settlement and its relinquish commit together in step b [B-1]. |
| E5-R5-1 raw `initial.cut` readers | §1.6: `Scoped` has one constructor. Validators read the normalized persisted input [B-6]. |
| E5-R17-2 second cut decision in drive/turnedOrRefused | §1.3, L8 [B-12]. |
| E5-R14-1, E5-R15-3 omission lost on hand-over and arm | §1.1: the `dropped` variant; L3 and its derivation (§1.5.2) [B-7, B-15, N-2]. |
| R16 armed without custody after a teardown failure | §1.1: `armed` implies custody. `mark` moves the key into `Ending` (L4). |
| delta 1 (R18): the OOM drop allocates | §1.10: Kosmos `drop` measures without an allocator [B-23]. |
| R1-3 surrender/settle conflation | §1.9: a surrender only appends. Settlements are not queued [B-1]. |
| R1-6 lose on an ended driver | §1.4: `end` on `ended` returns InvalidState. |
| R1-7 check_added_lines header | Tool fix (step 10). |
| R4-2 full pacing table | §1.8 (L11), with today's step formula [B-22]. |
| R11/R12 settled/retired marks | §1.9: deleted; L12 makes them redundant [B-1]. |
| `.restricted` stated twice | One `restrictedIncomplete(outcome)` [read fold R11; not re-read]. |

### Phase-1 gaps 1-10 (F6.md) [B-1, B-7]

1. **Two attempt slots per work row.** `slots(subject)` enumerates both slots, and step b clears the settled key from every one before it stages the settlement (L12).
2. **Parking through other rows.** The parked skip is gone, because no queue holds a settlement [B-1]. `parked()` now gates only surrenders. A3 is unproven and the ruling takes no action on it.
3. **The root arm is two transitions.** It is one step-b transaction, `controller.cut-refused`.
4. **Effects with no storage transition.** They are `Ending` effects, with `fenceOf` and the Reaper. The work-retire cell is reached through the `teardown_faults` seam [B-5].
5. **Pacing is in memory and bounded.** Per-entry deadlines, with no bound and today's step formula [B-22].
6. **Readers recompute without the fence history.** Step n and L14 [B-6].
7. **Fences are not subject events.** A fence enters through `current()` at the next decision, and step n persists it [B-6].
8. **The hint comes from a side channel.** L10.
9. **Internal cancels fail the pump.** `react(Command)` returns a Step, and a blocked cleanup records once [B-8].
10. **The driver attempt moves piecewise.** §1.1, §1.4 and §1.5.1.

### Minor breaks B-10 to B-25: where each is repaired

| break | repair | section, law, test |
|---|---|---|
| B-10 op table not total | `taken` removed. Operations take variant payloads, so illegal calls do not compile. The table is total. | §1.1 |
| B-11 dropped key without an enumerator | Custody relinquished at the drop, as today. The report keeps {key, bytes} as data. | §1.1, L1 |
| B-12 checkRootResult is a second cause producer | undecodable and oversize join `decide`'s closed set. | §1.3, L8, T-B12 |
| B-13 finish→release and realization abandon panic | `release` is fallible and is `end` effect 2. The realization driver is under `end`. | §1.4, L4, T-B13 |
| B-14 reference and realization drivers unowned | Each has a Reaper owner (the frame's or the job's). | §1.4, L5, T-B14 |
| B-15 drop report lost at a pair change | No longer replaced or dropped. It rides to the next outcome's row [revised by N-2; Q6]. | §1.9, §1.5.2, L3, T-B15 |
| B-16 park's adopt failure frees the record | Kosmos `copyRecord` replaces take-then-adopt at the suspend; a park makes no call [N-2]. The row slot is in L2. | §1.10, L2, T-B16 |
| B-17 handed double-counted at the commit | `handed` ends at `stage`. | §1.1, §1.12, L1 |
| B-18 A1 false | Restated (§8). | §1.5.1 |
| B-19 forged lift | L14. | §1.6, T-B19 |
| B-20 no driver-count bound | Intrusive Reaper. | §1.4, A7 |
| B-21 unlisted test moves | native_certification.zig:1290-1315 moves to `decide`'s causes. A product-path R15-1 variant through restartResidual. | §6 |
| B-22 pacing formula | k = ((count-1) mod 3)+1. | §1.8, L11, T-B22 |
| B-23 first OOM surfaces when the take fails | Kosmos `drop` (none exists today). | §1.10, KT-1..KT-5, T-B23 |
| B-24 publication pays for `current()` | Fast path when `cut == null`. | §1.5, §4, T-B24 |
| B-25 admission keeps its own fences | First-turn `apply`, through `fenceOf`. | §1.11, L9, T-L9 |

### v3: where each new break is repaired [N-1 … N-3, m-1 … m-7]

| break | repair | section, law, test |
|---|---|---|
| N-1 custody passed to an uncommitted slot | Capsule arm deleted. Custody moves only on the commit of the slot. `armed.slot` decides who surrenders. | §0.2, §1.1, §1.5, L1, L16, T-N1 |
| N-2 the degrade drops a settling refusal | No park makes a Kosmos call. Decision (c) and the degrade are deleted. The drop report is derived per case. | §0.2, §1.5.1, §1.5.2, L3, L15, T-N2 |
| N-3 the validator rejects the abandon | The abandon bumps execution_revision. Abandon arm in `changeControl(.cancel)`. `abandonedTurn` redirected. | §0.2, §1.5, §1.6, L7, T-N3 |
| m-1 boot residues | Arm named. Succession variants of gateResume, reopenRoot and task.status. A premises variant. The deadline is stated to be in memory. | §1.5.1, §1.6.1, §1.8, T-B3, T-m1 |
| m-2 Kosmos contract | Tagged `drop`; Busy is transient; `copyRecord` has four arms; `move` gets an arm fallback. | §1.1, §1.2, §1.10, KT-1..KT-5 |
| m-3 decision (a)'s reading | Superseded: there is no park-time row. | §1.5.2 |
| m-4 blocked event | Committed as a task transition that bumps task.revision. | §1.5, L13, T-m4 |
| m-5 lift command shape | A `lift` command arm and `commandLift`. | §1.6, T-B6, T-B19 |
| m-6 teardown seam | `.discard` on every refusal plan. | §1.5, the rewritten teardown tests |
| m-7 residual cut checks | The residual validator gains the cut checks. | §1.6, T-N3 |

### v4: where each re-check break is repaired [r3 M-1, r3 M-2, r3 m-1 … r3 m-8]

| break | repair | section, law, test |
|---|---|---|
| M-1 a slot-named K stays in `namespace.custody` | `mark` and `drop` with `slot` call `certifier.release(K)`. The L1 count checks the map. | §1.1, §1.4, L1, L16, T-M1 |
| M-2 the abandon shape is replayed as an execution | An early abandon branch in the work, residual and root validators, before replay. `abandonedTurn` deleted or reduced to the branch. | §1.5, §1.6, L7, T-N3 |
| m-1 `slot` not reset | `slot` resets on leaving `armed`; `move` copies it. | §1.1 |
| m-2 a blocked boot on cancel | Verdict "runs"; abort through Canceled before the cut gate; the end clears the blocker. | §1.6.1, L7, T-m2 |
| m-3 boot reopen count | Committed progress; every boot reopen counts. | §1.6.1, T-m1 |
| m-4 T-N3 too weak | Cells assert the exact shape. | T-N3 |
| m-5 T-B7 case | A sliced work keeps K0: case (a). A separate fresh-K cell for (b). | T-B7 |
| m-6 succession lift | L14 and `lift` on `validateControllerSuccession`; archive-format version rule. | §1.6, L14, T-m6 |
| m-7 `.settled` drop | Host fault. | §1.1, §1.2 |
| m-8 T-N1's slot cell | Replaced by T-M1. | T-N1, T-M1 |

## 3. Preserved behaviour

### Owner decisions and where the construction realizes them [B-1, B-3, B-4, B-22, B-23]

| owner decision (verbatim) | realized by |
|---|---|
| "Blocker publication_refused. Transient = {OutOfMemory, Busy, RegistryFull}." | `Failure.transient` [read driver.zig:225-262] classifies `Refusal.class`. `Verdict.plan` sets the blocker `publication_refused` (unchanged values). |
| "Backoff 100 ms·2^k, capped at 5 s, blocking at the 3rd attempt" | Today's step formula, kept exactly: min(5 s, 100 ms·2^((count-1) mod 3)) [B-22] [read tasks/cut_refusals.zig:142-145, :214-216]. The deadline moves to the runnable entry, the boot included [B-3]. |
| "Reopen backstop N=8" | `Verdict.plan`'s limit, unchanged [read tasks/cut_refusals.zig:147-150]. |
| "Per-subject premise digest" | `current()` is the only producer of `Scoped`, for four subjects [B-3]. |
| "Cancel abandons a refused turn" | `Verdict.plan` abandons for every subject. The abandon bumps execution_revision, and the validators admit exactly the abandons the verdict produces [N-3]. |
| "-32012 cancel_or_change_premises" | Code unchanged; the hint comes from the verdict (§1.7). |
| "One rule for all subjects" | One `Verdict.plan`, `react`, `call`, `end` and `fenceOf`, with the boot as a subject [B-3]. One park arm for every subject [N-2]. The blocked boot has the same resume, reopen count and status as the others [m-1]. |
| "Keep IncompatibleRuntime" | Not touched. It is raised only in tasks/workspace_realization.zig [read grep], R19-R22 found no defects there [read final-deltas], and F-2 maps it only inside validateProducer. |
| "A lost driver and a released attempt key are separate states. Losing a driver marks it lost first and unconditionally; its later steps fail with InvalidState. If surrendering its key fails, the driver keeps custody of the key and its resident; its end retries the surrender, then releases and tears down, and on failure returns an error and stays lost and owning." | `Life`/`Ending` (§1.4). The driver is marked first. Effects run in the order surrender → release → teardown and are resumable. Errors are returned. A Reaper holds an ending driver that has no other owner. |
| "On the first OutOfMemory or Capacity with an armed attempt, the driver drops the capture and retries the call once without it; the caller never sees that drop. A second failure settles by class: Capacity is a deterministic refusal that takes an ordinal and blocks, and its row keeps the dropped record's {key, bytes} when the attempt had started; OutOfMemory is transient, takes no ordinal, and its omission rides to the next publication or refusal. With nothing armed, Capacity settles at once as missing, with no capture and no retry." | `call` (§1.2) with Kosmos `drop` (§1.10): the drop allocates nothing, so the caller never sees the first failure [B-23]. A second Capacity settles as `missing{dropped}`: it takes an ordinal and blocks. A second OutOfMemory is transient, and `dropped` rides (L3). With nothing armed there is no drop, and Capacity settles as `missing`. The committed-state arm restarts the turn instead of continuing it [N-2]. The report rides to the next publication or refusal when the committed slot carries it (case (a′)). Otherwise the restore (a) or the surrender (b) makes it moot, and no omission row is written (§1.5.2). Capacity takes an ordinal and blocks at every real call site, and no park makes a call. |
| "After Kosmos publishes, one decision with a closed set of causes is the only source of cut refusals." | L8, now including undecodable and oversize [B-12]. |
| "fix in Horos/Kosmos rather than Protean whenever a lower layer can solve it" | Kosmos #92 gains `Certification.drop` [B-23] and `copyRecord` [B-16]. Kosmos already makes Capacity, Busy and RegistryFull impossible at pump and beginAdvance [read F6 delta 7]. Custody, rows and verdicts stay owner concepts. |
| "Performance is the top priority" | §4. |
| "Do not open an epoch with unmet obligations or a Linux-red test." | §6: every fe351b94 test is green or rewritten to the law, and every named lane passes. |

### Consequences to state (they follow from existing decisions and rulings; no new trade-offs)

- **Blocked cleanup.** When a residual's refused turn is itself a cancel, the parent's `task.cancel` cleanup stays blocked until a premise or the residual row changes. That block is recorded once, and the scheduler idles instead of spinning [B-8].
- **A residual resumed after a deterministic refusal stays blocked [SIM].** A resume changes no premise, so under "-32012 cancel_or_change_premises" the verdict still blocks. The simulator's deterministic probe ends in exactly this state [read succ5/sim-e10.md Part 2]. The way out is a cancel, which abandons, or a premise change.
- **A failed driver end fences** while the resident remains (Q4, kept). The rewritten retire tests witness it through the teardown seam [B-5].
- **Every transient refusal restarts its turn from the committed state [N-1, N-2].**
  - All subjects (root, residual, work, boot) retry from their last committed state, not from the point of refusal.
  - A root or residual that had begun advancing re-executes at most one slice, because roots and residuals commit at every suspend (§4).
  - K is surrendered unless the committed slot names it. When K is surrendered, the retry selects again.
  - This replaces v2's capsule arm and its degrade (decision (c)), as ruled in D6-rulings-2 on 2026-12-08.
- **A drop that a restart makes moot leaves no omission row [N-2].** This is to be reported to the owner.
  - The report rides to the next publication or refusal when the committed slot carries it.
  - When the retry re-adopts the committed copy under the dropped key (a), or runs under a new key because the dropped key was never committed (b), the dropped capture is re-captured and nothing is recorded (§1.5.2).
  - The rule's purpose holds: the caller never sees the drop, it takes no ordinal, and no outcome's evidence is lost.
  - The fe351b94 requested-drops test changes to assert this.
- **An abandon advances the turn's execution revision [N-3].** A blocked cleanup advances the task's revision once [m-4].

### Docs text for docs/native-single-binary.md:754-782 (replacement) [B-2, B-3, B-7, B-8, B-22]

> A refusal while a turn's attempt is open does not stop the host. The refusal can come from Kosmos at any call the turn makes while its attempt is open, or from the owner at its cut. The owner counts it on the subject's own turn row (the root operation, which the first refusal creates if absent, the residual or work record, or the controller succession for a controller boot), per premise digest: the executable (with the Kosmos it links), profile, and the runtime of the subject's own turn (for the root, the controller runtime and realization revision). A transient refusal (`OutOfMemory`, `Busy`, `RegistryFull`) is retried in process for at most three tries, after 100 ms doubled per try up to 5 s, starting again at 100 ms after each reopen. A transient refusal takes no pair ordinal. After a transient refusal, every turn, the controller boot included, retries from its last committed state, under that state's key when it holds one; a turn that has begun advancing re-runs at most the slice since its last suspend. `OutOfMemory` or `Capacity` while an attempt is open drops its evidence and retries the call once in process, before the first of those three tries. The dropped capture's key and size stay with the turn until its next publication or refusal records them. A retry that re-adopts the committed record under the dropped key, or that runs under a new key because the dropped key was never committed, captures again what was dropped, and nothing is recorded. Every driver end (retire, discard, close or lose) first marks the driver ended. It then surrenders a key the driver holds unless a committed row holds it, releases the program, and tears down the resident. If a step fails, the driver stays lost and keeps its key and resident, the end is retried, and the namespace is fenced while the resident remains. A refusal is recorded in the same commit that removes its key from the turn's row. If that commit fails, the namespace is fenced, and the turn re-runs and is refused again after a restart. Every non-transient refusal and a third transient try block the subject with blocker `publication_refused` and a `blocked` event carrying `error`, `class` and `count`. While a refused root turn or controller boot blocks the task, `task.status` returns `refusal` with `error`, `class`, `count` and `reason`. Under unchanged premises, while the turn's certified pair is not fenced, `task.resume` then fails with `PublicationRefused` (-32012, the same `refusal` in its data) after a non-transient refusal, after 8 refusals, or at the reopen that reaches the limit. Its recovery is `cancel_or_change_premises`, or `change_premises` when a cancel of that subject would be refused. A work or residual `advance` is rejected with `PublicationRefused`, and a later commit clears the blocker. Each resume of a root, residual, work or boot turn in flight, and each cancel of a root turn in flight, counts a reopen unless its guest has run since; the eighth blocks it with class `unclassified`. A cancel ends a root, residual or work turn that carries a refusal, including the cancel the owner issues to a residual when its task is cancelled. Its attempt key is decided, its commit advances the turn's execution revision, and the cancellation runs from the last committed checkpoint. A cancel is refused when the refused turn is itself a cancel; an owner-issued cancel refused this way is recorded once, as a task transition that advances the task's revision, and not retried until the residual or its premises change. The turn's commit, reject or restart, or a cancel that ends it, clears the record. A refusal of task admission or work start fails that request with the refusal's `error`, `class` and `reason`, and blocks no row. A controller boot retries transient refusals as above and fails its succession with the reason on any other refusal. A guest that loops is not refused; it keeps running.

Changes from today's text:
- the scope widens from "at a turn's cut" to every open-attempt call (R15-2, B-9);
- the subjects include the controller succession (B-3);
- "while at most 16 subjects wait" is removed, and the step restarts at each reopen (R4-2, B-22);
- the dropped capture rides (R14-1), and is moot when the retry captures it again (B-7, B-2, N-2);
- the driver-end sentence becomes the end protocol (R13-1, R15-1);
- a refusal commits with its key's removal from the row (B-1);
- the hint is stated as a verdict (R1-2, R6-1);
- residuals join the cancel sentence, and the cleanup block is recorded once (R1-2, R3-1, B-8);
- the first-turn and boot sentences are new (R17-1, Q1);
- v3: every transient refusal retries from the committed state, and a dropped capture that the retry captures again records nothing (N-1, N-2); the boot joins status and reopen (m-1); the abandon and the cleanup record advance revisions (N-3, m-4).

## 4. Hot-path cost (pump and publish) [B-9, B-16, B-24, N-1, N-2]

[derived; to be measured with the short-turn benchmark and the agent-turn replay, before and after, on macOS, Linux and wasm]

- **`call` on success.** The work is the same as today's: `reserveRefusal` if armed, then the Kosmos call, then `clearReceipt` [read driver.zig:779-797]. `Outcome(T)` has the shape of an error union with its payload.
  - The three new sites (retainCapsule, copyRecord, adopt) add one tag test each on success.
  - Those sites run at suspend and restore, not at every pump step.

- **Suspend [B-16].**
  - `copyRecord` replaces `takeRecord` + `adopt` at the suspend commit.
  - Today that pair costs one seal, one decode and one re-arm. v2 costs one seal and one Kosmos call fewer per suspend.
  - The suspend path should therefore get cheaper, which T-B24's benchmark pass checks.
- **Publication [B-24].**
  - A publication on a row with `cut == null` skips `current()`. That is the SHA-256 premise digest [read tasks/cut_refusals.zig:34-54 (breaker)] plus the pair-fence read.
  - So a successful turn with no refusal history adds no digest and no fence read.
- **Store.**
  - No new write on a successful turn.
  - Step n writes only when `current()` differs from the stored record, which takes a refused row plus a fence or premise change.
  - A settlement costs one commit instead of two, and its Pending queue and spool are gone [B-1].
- **Drop path [B-23].** One measure pass with no writes, and no allocation. It runs only after an OutOfMemory or Capacity failure.
- **Transient refusal [N-1, N-2].**
  - The park makes no Kosmos call, so the refusal path itself is cheaper than v2's capsule arm: no retainCapsule and no copyRecord.
  - The cost moves to the retry, which re-executes from the last committed state:
    - at most one slice for a root or residual, which commit at every suspend;
    - the slice since the last suspend for a sliced work, or the whole call for a one-call work;
    - nothing past the checkpoint for a `.requested` root;
    - the whole boot.
  - Pacing (100 ms, then 200 ms) and the block at the 3rd attempt bound this to two re-executions per refusal episode, and N=8 bounds the episodes.
  - On the success path the arm is never entered: no added branch, call or write [derived].

- **Scheduler pass.**
  - Checking the Reaper is one pointer test.
  - The pacing check compares `until` only when it is non-zero.
  - The cleanup gate [B-8] computes one digest only for a parked residual of a cancelling parent whose newest event is a matching `blocked`.
- **`react`, the hint and `current()`** run only on refusal, command and refused-row paths.

Conclusion: no added work per pump step, and less work per suspend [derived]. Refusal paths do bounded work, and their commit count goes down.

## 5. Implementation plan [B-1 … B-25, F-1 … F-3]

The steps run in this order. Each step builds, passes its own tests, and leaves the earlier ones green. §6 lists the step that turns each fe351b94 test green.

0. **Kosmos #92: `Certification.drop` and `Certification.copyRecord` [B-23, B-16, m-2].** This step starts the critical path. **Steps 0a-0c are done:** commit 657c1a7d, pushed by the coordinator to perf/direct-evaluator as a fast-forward from b292c988. The coordinator then pushed 67cfb7e2, which adds one reviewed entry to the compiled-path allocator scan (§1.10). 67cfb7e2 is the pin target for 0d.
   - a. In a Kosmos worktree on the #92 branch, based on b292c988:
     - semantic/certification.zig: add `Attempt.measure(open)` (encode through an allocator that refuses the one request and records its length) and `Attempt.record(open)`;
     - interpreter_v2/resident.zig: add `dropRecord(key) Refusal!Dropped` (with an unfenced entry) and `copyRecord(output, key) !?[]u8`;
     - boundary/host.zig: add the `Certification.drop` and `Certification.copyRecord` wrappers next to `takeRecord`.
   - b. Kosmos tests KT-1..KT-5 (§6). Done: group third, TigerStyle, the Host API reference, and a mutation run (§1.10). The wasm ABI is unchanged, so the wasm lane is left to hosted CI.
   - c. Make a local commit on #92. **It needs a push by the coordinator.** This successor pushes nothing, and the re-pin needs a GitHub-reachable commit, as fde43abc's did ("b292c988 is the pushed #92 head").
   - d. Re-pin Protean in the shape of fde43abc: build.zig.zon url and hash, plus conformance/protean/dependencies.lock.json, relocked against GitHub's commit archive and the commit's Git tree [read git show --stat fde43abc]. **Done:** local commit eed50807 on succ6/v pins 67cfb7e2, and is not pushed.
     - The archive was authenticated against the Git tree: 505/505 paths, blob ids and modes [tested].
     - `verify-native` passes [tested].
     - `zig build protean` builds [tested: repin/logs/protean-build.log].
     - Earlier, a check-native run against 657c1a7d compiled the whole native product. I stopped it at 33 min. Its failures were the expected fe351b94 set plus two Protean-side failures that predate the re-pin (repin/logs/check-native.log).

     - Until the push, local builds use a tarball of the local commit in .protean-native/inputs. That directory is never committed.
     - Steps 2-3 can be written against the local tarball, so the push blocks only the final re-pin commit.
1. **certification.zig: arrivals [B-1].**
   - Delete Pending's refusal arm, the parked skip, the refusal `retained` count and `saveExcess` path, `settleUnparked`, and the settled/retired marks.
   - Add `Owner.settleIn(subject, settlement)`, which stages a settlement inside a caller's transaction.
   - Add `slots(subject)`.
   - Make `.restricted` one function.
2. **driver.zig: the `Attempt` carrier [B-10, B-11, B-16, B-17, B-23].**
   - Remove `taken`. Operations take variant payloads.
   - Add `drop` through Kosmos `drop` and its tagged result, `copy`/`move` through `copyRecord` with `move`'s arm fallback, `stage`, and `armed.slot` [N-1, m-2]. `slot` resets on leaving `armed` and `move` copies it [r3 m-1]; `.settled` is a host fault [r3 m-7]; `drop` with `slot` releases K [r3 M-1].
   - Delete `armed`, `custody`, `evidence`, `omission`, and `overflowed`'s page_allocator take.
3. **driver.zig: `Life`, `Ending`, `end`, the intrusive Reaper and the `teardown_faults` seam [B-5, B-13, B-14, B-20].**
   - Make `release` fallible.
   - `mark` with `slot` calls `certifier.release(K)`, and the debug L1 count checks `namespace.custody` [r3 M-1].
   - Delete `discardUnadopted` and `openRestarted`.
   - Reorder `Root.swap`.
   - Move the reference drivers in checkpoint.zig and succession_validation.zig to frame Reapers.
4. **tasks/realization.zig and types.zig [F-1, F-3].**
   - Put the realization driver under `end` with the job's Reaper, and delete the three panics.
   - Bound the families map.
   - tasks/workspace_realization.zig: validateProducer's family construction [F-2], and the nits (briefs/f6-final-deltas.md).
5. **driver.zig and callers: `call` and `Outcome` [B-9, B-12, B-25].**
   - Six sites go through `call`.
   - `drive` and `complete` return values. Delete cutOf/reject.
   - Move undecodable and oversize into `decide`.
   - First turns use `apply`'s first-turn form, and admission's fences are deleted.
6. **tasks/cut_refusals.zig → tasks/turn_verdict.zig [B-1, B-2, B-3, B-4, B-6, B-7, B-8, B-9, B-15, B-24].**
   - Add `Scoped` for four subjects, `Verdict.plan`/`validate`, `react`, and `apply` with steps n, a, b and c.
   - Add `fenceOf` and the one-arm committed-state park, which makes no Kosmos call [N-2]. Every refusal plan ends with `.discard` [m-6].
   - Add the abandon's execution_revision bump [N-3].
   - Add the cleanup `blocked` event as a task transition that bumps task.revision, and the residualCancellationPending stop [m-4].
   - Add `ControllerSuccession.cut` (state.zig) and the boot through `react`, plus the boot's succession variants of gateResume, reopenRoot, task.status and `premises()` [m-1]. Every boot reopen counts [r3 m-3]. Cancel aborts a blocked boot through Canceled, checked before the cut gate, and the succession's end clears the blocker [r3 m-2].
   - Delete the ten refusal-arm fences listed in §1.5, the raw readers, and the `cancelling=false` sites.
7. **tasks/scheduling.zig and tasks.zig: runnable deadlines [B-22].** Delete `Pacing`.
8. **Validators [B-6, B-19].**
   - Use `Verdict.validate` on before's stored record.
   - Add L14 lift admission to cutTransition, recomputing the premise digest [read tasks/workspace_control_validation.zig:575-598] [B-6].
   - Add the `lift` command arm and `commandLift` [m-5].
   - Add the early abandon branch to the work, residual (before `progress()`) and root validators; delete `abandonedTurn` or reduce it to the branch [N-3, r3 M-2].
   - Give the residual validator the cut checks [m-7].
   - Give `validateControllerSuccession` the lift and L14, under the archive-format version rule [r3 m-6].
9. **host.zig: the hint** (host.zig:226-233). Schemas are unchanged.
10. **tools/check_added_lines.sh (R1-7).** Then docs/native-single-binary.md:754-782 (the §3 text).
11. **The two pre-existing failures (D6-rulings-3, last section).** adaptive_recovery "adaptive cancellation retries the same capture after output allocation fails": an OutOfMemory from Adapter.normalization_allocator escapes `pump` (responses.zig:565). test/protean/native_archive.mjs:22 expects 3 certification fields; da258f33 added `stages`. Report which CI lane runs each, if any; add no lane.

### Line estimate [assumed, ±40%; A5 is checked during implementation]

| area | added | removed |
|---|---|---|
| Kosmos #92 (certification, resident, host, docs): **actual** | 109 | 4 |
| driver.zig | 330 | 300 |
| certification.zig | 70 | 170 |
| cut_refusals → turn_verdict (incl. step n, fenceOf, one-arm park, cleanup event) [N-2: capsule arm gone] | 290 | 210 |
| scheduling and tasks.zig | 80 | 70 |
| controller_succession and state (boot subject, its gate, reopen, status, premises, cancel abort) [m-1, r3 m-2] | 115 | 15 |
| caller files (root_execution, controller_residuals, workspace_execution/guards/observers/start, admission, lifecycle, checkpoint, succession_validation) | 200 | 260 |
| validators (L14 recompute, `lift`, abandon branches ×3, residual cut checks, succession lift) [N-3, m-5, m-7, r3 M-2, r3 m-6] | 190 | 80 |
| realization, types, workspace_realization (F-1..F-3, nits) | 60 | 70 |
| host (hint, boot status) | 20 | 5 |
| tool | 8 | 3 |
| docs | 35 | 25 |
| pre-existing failures (responses.zig OOM path, native_archive.mjs) | 15 | 5 |
| **product total** | **≈ 1,520** | **≈ 1,215** |
| tests: Protean | ≈ 1,300 | ≈ 200 |
| tests: Kosmos: **actual** | 220 | 0 |

Net:
- v4: product about +305 (Protean about +200; Kosmos +105 actual, of which docs +14); tests about +1,320 (Kosmos +220 actual). The v4 growth is the three abandon branches, the succession lift, the boot cancel, the M-1 release and its tests.
- v3: product about +240 (Protean about +135; Kosmos +105 actual, of which docs +14).
- v3: tests about +1,170 (Kosmos +220 actual).
- v2 was product about +130 and tests about +940. v1 was product about +10 and tests about +550.
- v3's growth comes from the validators (N-3, m-5, m-7), the boot's way out (m-1), and the Kosmos step as built. The capsule arm's deletion takes about 30 lines back.
- The growth comes from:
  - the boot subject (B-3);
  - step n and L14 (B-6);
  - the cleanup event (B-8);
  - the Kosmos API (B-23, B-16);
  - the realization driver (F-1);
  - the L9 matrix's two new dimensions (B-4).

### Deleted (named)

- `discardUnadopted` and the `openRestarted` composite;
- `Driver.refuse`'s error-returning arms;
- `overflowed`'s allocation;
- the `taken` state;
- `openAttempt`'s take-then-adopt;
- v2's capsule arm of park and decision (c)'s degrade [N-1, N-2];
- the park-time omission row and step n's omission row [N-2];
- `abandonedTurn`'s own `Case` decision (deleted, or reduced to the early abandon branch) [N-3, r3 M-2];


- cutOf/reject in `drive` and `turnedOrRefused`;
- `checkRootResult`'s own cause raising;
- `pub fn verdict(Case)` and the `Case` literals;
- the `Pacing` table;
- Pending's refusal arm, the parked skip, the refusal spool, `settleUnparked`, and the settled/retired marks;
- ten refusal-arm fences: the eight in v1 plus admission.zig:93-97 and :100;
- the :1259 errdefer, replaced by `fenceOf` for the suspend;
- the `cancelling=false` residual special cases (three sites);
- the side-channel `record.cancel` hint;
- `openCapsule`'s replacement of a mismatched omission, and `certified()`'s silent drop;
- the panics in `release`, `abandon`, `destroyHost` and `releaseRuntime`;
- validateProducer's manifest branch;
- `Root.realize`, if only tests use it;
- the unused `evaluator` import.

## 6. Test plan [B-1, B-2, B-3, B-4, B-5, B-6, B-7, B-8, B-9, B-21, B-23, N-1, N-2, N-3, m-1, m-4]

### fe351b94 failing tests that must go green (debug, filtered; F6 logs final-native2, tasks4-restart, ws6-run)

| test | class | step | note |
|---|---|---|---|
| native_tasks "root cut refusal: a transient one whose resident fails to retire fences storage" | B | 3, 6 | **Rewritten [B-5]:** inject through `teardown_faults` at `end` effect 3, not a storage fault at `controller.outer-suspend`. The refusal plan's teardown is `.discard` [m-6], so the name changes "retire" to "tear down". Assert: fenced, the resident is held by the Reaper, and a second `end` resumes at teardown without repeating the surrender. |
| native_tasks "root cut refusal: a fence after a cancel reruns the turn" | C | 6 | Also passes archive validation (T-B6). |
| native_tasks "root cut refusal: a full pacing table still backs off before each try" | R4-2 | 7 | Setup rewritten to 17 subjects refused transiently at once. The assertion stays. |
| native_tasks "two OutOfMemory drops on a requested turn keep its dropped attempt" | D | 2, 6 | **Rewritten [B-2, N-2]** and renamed "two OutOfMemory drops on a requested turn restart it without an omission". The obligation is unchanged: the report is consumed exactly once, and the host does not fail. This is case (b) of §1.5.2: a `.requested` root's slot is a checkpoint, so K is fresh, is surrendered, and makes the report moot. Assertions: `execution_revision == 1` once the retry publishes; zero publication or refusal overflow rows for the task (`rows == 0`, `carried == 0`); K released at the barrier after the park, with the L1 count clean; and the publication's key K′ ≠ K has a job row (A13). It no longer reads `pending.omission` [read test/protean/native_tasks.zig:14138-14139]. v2's positive `rows == 1` assertion is withdrawn, because that row would have no ordinal (§1.5.2). |
| native_tasks "two OutOfMemory failures at a pump back off without failing the host" | A | 5 | `pacing.waits` becomes the runnable-deadline accessor. |
| native_tasks "a semantic failure at a pump blocks its subject without failing the host" | A | 5-6 | |
| native_certification "a discarded driver refuses to be lost" | R1-6 | 3 | |
| native_certification "a refused work's turn cancelled after its pair's fence reruns" | C | 6, 8 | Also passes archive validation (T-B6). |
| native_certification "a restarted driver whose surrender fails returns the failure" | B (R15-1) | 3 | Rewritten to open → register → `call` → `end`. **Plus a product-path variant [B-21]:** restartResidual [read tasks/controller_residuals.zig:626-647 (breaker)] with a surrender fault. Assert: the error returns, there is no panic, and custody stays with the owner. |
| workspace_programs "workspace commands leave storage open when a sliced transient refusal fails to record" | B | 6 | |
| workspace_programs "WORK-C07 a cancel abandons a controller residual's refused turn" | A | 6 | |
| workspace_programs "WORK-C07 a task cancel cleans up a controller residual refused at its cut" | A | 6 | |
| workspace_programs "WORK-C07 a residual's transient refusal that fails to retire fences storage" | B | 3, 6 | **Rewritten [B-5, m-6]**, as for the root test. |
| tools/test-check-added-lines.sh R1-7 case | R1-7 | 10 | |

### Controls that must stay green

- Root, residual and one-call "record fails → storage open". Each still injects at the merged transaction `controller.cut-refused` and asserts not fenced [B-5].
- Root "cancel after fence reruns".
- Work "cancelled without a fence is abandoned" and "advanced after its fence reruns".
- "a start refusal whose settlement fails keeps its record". Re-read at step 5: a first-turn settlement now commits in the request's transaction.
- "a Capacity drop at a pump retries and keeps the reopened attempt's key".
- "WORK-C07 a controller residual refused at its cut blocks with its refusal" (cancel-turn hint `change_premises`).
- The driver.zig in-file tests "a physical failure drops an armed capture…" and "a transient failure keeps an armed capture…".

### Existing tests moved or updated to the law

- workspace_programs.zig:20284-20304 (residual advance, cancel and dispose all raise) [read fold R3-1]. New expectation: advance raises, cancel abandons, and dispose succeeds after the cancel applies.
- driver.zig:2684-2710 "a driver whose surrender fails stays live…". New expectation: lost and owning; `end` resumes at the surrender.
- **[B-21]** native_certification.zig:1290-1315. It drives `driver.drive` with the `cutOf` injection and expects UnsupportedProducer (breaker). It moves to `decide`'s cause injection, with the same expectation through `react`.
- **[B-12]** Every test that injects undecodable or oversize through checkRootResult moves to `decide`'s causes. They are listed by grep at step 5.

### Permanent break tests (one or more per material break)

- **T-B1 [B-1]** native_tasks "root cut refusal: a fence after a failed settling commit records no refusal while the row parks its key". This is the breaker's discriminator as a fixed test:
  - setup: `refusedOwner` + `heldAttempt`, then a deterministic InvalidInput at publication, with `controller.cut-refused` faulted;
  - assert: fenced; the committed row still parks K; refusals stay 0 → 0 and the ordinal 1 → 1;
  - after a restart: the turn re-runs and its refusal commits with the row' that clears K, so refusals reach exactly 1.
  - Residual variant: the same, at the residual's merged transaction.
- **T-B2 [B-2]** "a requested root refused transiently at publication parks without advancing":
  - a Busy refusal at publication on a `.requested` program-origin root;
  - a Kosmos call counter shows beginAdvance called 0 times during the plan;
  - not fenced; the retry starts from the checkpoint with the committed control;
  - a restart variant decides A8.
- **T-B3 [B-3]** "a controller boot's transient refusals back off and never fail the host": Busy three times at boot: waits of 100 ms and 200 ms, then a block at the 3rd refusal; the count survives a restart. Plus a deterministic variant that fails the succession with the reason.
- **T-m1 [m-1]** "a blocked boot resumes, counts reopens and reports its refusal":
  - `task.status` shows the boot's refusal;
  - each resume counts a reopen, and the 8th fails with -32012, independently of what the fixture runs between reopens [r3 m-3];
  - after a restart, the first retry runs at once and the count is kept;
  - the succession's `premises()` changes when its successor runtime changes.
- **T-B6 [B-6]** "a work run after its pair's fence passes archive validation": the F6 (C) work case, then export and validate the archive.
- **T-B19 [B-6/B-19]** "a forged lift is rejected": an archive with a bare lift, unchanged premises and an unfenced pair → InvalidArchive. The positive case is a fenced pair at that revision → accepted. This test decides A9.
- **T-B7 [B-7, r3 m-5]** "a sliced work's transient refusal retries from its parked state": parked (P0, K0, R0), a drop under K0, then Busy. A sliced work keeps K0 across slices, so this is case (a). Assert:
  - row' still holds (P0, K0, R0);
  - no omission row, because restore re-adopts K0's committed copy (case (a), §1.5.2) [N-2];
  - nothing is surrendered, K0 is released from `namespace.custody`, and the namespace is not fenced [r3 M-1];
  - restore succeeds with no InvalidArchive;
  - the next publication certifies under K0.

  Plus an adaptive-key variant, and a separate fresh-K cell (case (b)) [r3 m-5]: a work whose first slice drops under a fresh K and refuses transiently; K is surrendered, no omission row, the retry re-captures.
- **T-B8 [B-8]** "a blocked automatic residual cancel idles the scheduler": a refused cancel-turn residual, then the parent is cancelled, then pump.
  - Assert: one `blocked` event, then `.idle` on the next pumps, and a second runnable task still progresses.
  - Then a premise change re-issues the cancel once.
- **T-B9a [B-9]** "retainCapsule OutOfMemory twice is a refusal value": on a work, root and residual suspend, the transient plan runs, and there is no host error. v2's case (ii), the capsule-arm degrade, is deleted [N-2].
- **T-B9b [B-9, N-1]** "a failed suspend commit after a pump fences": a sliced work's pump succeeds, then the suspend commit is faulted → fenced. The driver still holds K, and the committed slot is unchanged (L16).
- **T-N1 [N-1]** "a fresh adaptive key's transient refusal whose record fails leaks no custody". This is the new L9 cell {fresh adaptive K, transient, the commit of step b fails}. Assert:
  - not fenced;
  - K surrendered at the next barrier;
  - the L1 count is clean.

  [r3 m-8] v3's slot cell ("nothing is surrendered") asserted the leak's precondition. T-M1 replaces it.
- **T-M1 [r3 M-1]** "a slot-named key's selection is taken once its slot clears". One process, root: arm a fresh adaptive K, suspend on an outer operation (the commit sets `slot`), end with `slot` true, restore, Busy three times → blocked, then `task.cancel`. Assert: `ledger.outstanding` is cleared, the cancellation turn's `arm` selects, and the L1 count (with the map check) is clean. Cells for the breaker's other paths:
  - a work hold: a sliced work suspends with K, then `holdWorkspace` retires it and clears `outer_operation`;
  - (a′) in-process: a warm driver with `slot` drops under K, its retry succeeds, and the next suspend writes the report in place of K;
  - a continuing turn that drops with `slot`, retries and publishes the omission.

  Each asserts the selection is taken (no `ledger.outstanding` for K) and the next `acquire` of the task selects.
- **T-N2 [N-2]** "a transient plan makes no Kosmos call, and a moot drop records nothing":
  - A call counter is zero for beginAdvance, retainCapsule, copyRecord and adopt across every transient plan, for root (requested and advancing), residual, work and boot.
  - Case (a): a resumed root drops under its slot's key K, then refuses transiently. It publishes under K with complete evidence (the record equals the twin of an undropped run) and no overflow row.
  - Case (a′): a drop whose retry succeeds is carried by a suspend, followed by a Busy refusal. The report is recorded once, on the next publication's row.
  - Case (b): the rewritten requested-drops test.
- **T-N3 [N-3, r3 M-2, r3 m-4]** "every abandon the verdict produces validates". Each cell asserts the exact shape (execution + 1, checkpoint/outcome/guest_work unchanged, outer/cut/blocker cleared, cancellation set and not applied; for the root, task.revision and the root operation's execution_revision both bumped), so each fails on eed50807. Export and validate the archive after:
  - a work abandon;
  - a root abandon;
  - a residual abandon;
  - WORK-C07 "a cancel abandons a controller residual's refused turn";
  - a refusal-input abandon on a cancelling row (SIM-3), through the abandon branch.

  Negative: an outer-and-cut-cleared cancel on a row the verdict blocks → InvalidArchive.
- **T-m4 [m-4]** "a blocked cleanup records one task transition": task.revision is bumped exactly once, and the archive validates.
- **T-m2 [r3 m-2]** "a cancelled blocked boot aborts and clears its blocker": block the boot (three Busy), then cancel. Assert: the succession aborts through Canceled, the task's `publication_refused` blocker is cleared, and no reopen is counted.
- **T-m6 [r3 m-6]** "a succession lift is admitted only under L14": a succession bare lift with a recomputed digest change is accepted; with unchanged premises and an unfenced pair, InvalidArchive.


### Tests for the minor breaks and the final-delta leads

- T-B12: decide's closed set: undecodable, oversize.
- T-B13: a `finish` whose release fails returns the error and resumes. A realization `switchOn` whose discard fails returns Busy and the Reaper holds the driver [F-1].
- T-B14: a validation-thread reference driver whose discard fails: the frame Reaper holds it, the caller fences, and `close` retries it.
- T-B15: a drop carried by a suspend, then a premise change → the report rides to the next outcome and is recorded once, on that outcome's row [N-2; Q6 accepted].
- T-B16: a suspend whose `copyRecord` fails with a transient class that does not drop (RegistryFull) is a refusal value. The attempt stays armed, the slot is unchanged, and the transient plan runs [N-2]. With OutOfMemory, `call` drops the armed attempt and runs the copy once more (§1.2), which yields no slot attempt: the suspend commits without one and nothing is refused (T-B16b). v3's "OutOfMemory twice" could not reach a second copy [s6b: logs/s8f-cert.log].
- T-B22: transient waits run 100 ms, then 200 ms, the 3rd refusal blocks, a reopen, then 100 ms again.
- T-B23: "the first OutOfMemory at publish never reaches the verdict even when the allocator is exhausted": with a failing allocator, the drop succeeds, the retry runs, and the count is unchanged.
- T-B24: a debug counter shows zero `current()` calls across a successful publish with `cut == null`.
- T-F3: families map at the bound → Capacity. This decides F-3's assumption.

### Kosmos tests on #92 (step 0)

As built in 657c1a7d (src/compiled/certification_tests.zig) [m-2]:
- **KT-1** "a dropped attempt reports its sealed length and allocates nothing":
  - `.dropped` equals the length a twin's takeRecord returns;
  - a counted failing allocator shows zero allocations;
  - takeRecord afterwards returns null;
  - a re-arm succeeds.
- **KT-2** "dropping an attempt that never started reports it unstarted and disarms it".
- **KT-3** "a drop of another key or on re-entry keeps the attempt and an invalid handle is refused":
  - `.key_mismatch` twice, with the attempt kept;
  - Busy when `drop` re-enters during copyRecord, which shows A10 is false;
  - the copy equals the later take;
  - InvalidHandle for `drop` and copyRecord on a released resident.
- **KT-4** "a drop leaves a settled record in place and reports it settled": `.settled`, no allocation, and copy == take == the twin's.
- **KT-5** "a copied record leaves its attempt armed and equals the record taken later":
  - an unstarted copy returns null and leaves the attempt armed, so a re-arm returns InvalidState;
  - an OutOfMemory copy leaves it armed;
  - copy == second copy == take == twin.
- **Falsify first.** Each KT test calls an API absent at b292c988, so none compiles before the change. A mutation of the change made all five fail, with 46 of 52 tests passing [tested: k92-logs/mut1.log]. The mutation:
  - a settled drop destroyed the evidence;
  - a mismatch destroyed the attempt;
  - unstarted was reported as dropped;
  - a started drop materialized the record;
  - copyRecord destroyed the attempt.
- **Known gap.** copyRecord's settled `.attempt` arm is not exercised directly. It shares takeRecord's seal(false) path.

### New law tests (one per law; names as they will appear)

- L1 "every selected attempt key has one holder at each barrier": a debug count over the L9 matrix, with `stage` as the hand-off instant.
- L2 "a suspend copy and a live attempt are one record": T-B16, plus a restore that re-adopts the copy.
- L3 "a dropped capture is reported exactly once": parametrized over cases (a), (a′) and (b), a second Capacity, a restart, and a pair change (§1.5.2) [N-2].
- L4 "a failed end resumes at its failed effect without repeating earlier ones": parametrized over surrender, release, teardown and private host.
- L5 "a driver whose first step fails is still owned": for each constructor, the reference and realization drivers included.
- L6 "no refusal escapes the pump":
  - dimensions: sites {advance, pump, publish, retainCapsule, copyRecord, adopt} × {semantic, Capacity when armed, OOM×2, Busy, RegistryFull} × {root, residual, work, boot};
  - plus a serve-level check that the daemon keeps serving;
  - plus a first-turn variant that asserts `reason` reaches the request.
- L7 "executor and validator agree": T-B6 plus a premise change between the cancel and the pump.
- L8 "every cut refusal comes from decide": the cutOf injection and checkRootResult's causes moved.
- **L9 "the fence matrix" [B-4, B-25].**
  - Dimensions: {root, residual, one-call work, sliced work, admission, boot} × {Kosmos transient, Kosmos deterministic, owner certified, owner uncertified} × {record fails, teardown fails} × {default, adaptive} × {cancelling, not}.
  - Every reachable cell expects fenced iff (resident exists after step a) or (settlement uncommitted).
  - Unreachable cells are listed in the table with their reason, for example "first turns are never cancelling" and "a transient plan carries no settlement".
  - The named cell {fresh adaptive K, transient, the commit of step b fails} is T-N1 [N-1].
  - The surrender arrivals of the adaptive cells are asserted to commit at the next barrier.
- L10 "the hint never names a refused command", for every subject and every refused-turn kind.
- L11 "17 subjects back off" (shared with the R4-2 test), plus T-B22.
- L12 = T-B1, plus "a refusal under a guard reference key is recorded" and "a PrivateStageUnavailable import refused at its cut is recorded" (F6 gaps 1-2).
- L13 = T-B8.
- L14 = T-B19, plus a lift whose stored digest was forged to differ (rejected by the recompute) [B-6].
- L15 = T-B2 + T-N2.
- L16 = T-M1 + T-N1 + T-B9b [r3 M-1].

### Re-injection of each defect against the constructed head (edabbcf1) [B-1 … B-9]

Conventions. Paths are relative to the repository root; line numbers are `git show edabbcf1:<path>`, each checked at edabbcf1 by a script that prints every cited line with its enclosing function (the rows were carried from the f7f284fa table by text and function, and the rows whose code moved were re-derived by hand). `cut_refusals.zig` is `turn_verdict.zig` since 7f8186f3. Snippets omit leading indentation; `old` is the whole line after its indentation, `new` keeps that indentation, and `⏎` separates lines; `\|` inside a cell is the table escape for `|`. "insert before L" means `old` = line L, `new` = inserted line `⏎` line L; "append after L" is the mirror. "one toggle, two lines" means both lines are applied together; "separate toggle" means a second, independent run. Apply one toggle at a time. A test filter is a substring of a test name at edabbcf1 in `test/protean/*.zig` (native_certification names carry the prefix `native_certification. `) unless marked "planned" (D6 §6 name; no test at edabbcf1 covers that cell) or "in-file" (`runtime/native/driver.zig`). Every edit keeps referenced locals and parameters used; `false and …`, `if (false) …` and `if (true) return …;` stand in for deletions that would leave a local unused or turn the next line into a braceless `if`'s body. Compilation is checked by reading only; no edit was built at edabbcf1. Status: ready (edit verified against edabbcf1 by reading, not run); caught (the toggle, or a head without the guarded code, was run at the commit named and failed; logs are under `s6b/logs/`; the three validator toggles were built together at f7f284fa by `s6b/tog-chain.sh` from `s6b/toggles-validator.patch`, each failing at its own check); not built; needs owner input. Explanations in the rows were read at f7f284fa unless they name edabbcf1.

| re-injected defect | file | exact edit (file:line @edabbcf1: `old` → `new`) | catching test filter | status |
|---|---|---|---|---|
| residual verdict `cancelling=false` (R1-2) | runtime/native/tasks/controller_residuals.zig, runtime/native/tasks/turn_verdict.zig | one toggle, two lines: controller_residuals.zig:389: `const input: turn_verdict.Input = .{ .cancel_command = command == .cancel };` → `const input: turn_verdict.Input = .{ .cancel_command = false };` and turn_verdict.zig:45 (`Turn.facts`): `.residual => \|row\| !row.cancellation_applied,` → `.residual => false,` (`Turn.facts` ORs the command with the row's `!cancellation_applied`; line 389 alone is the SIM-3 toggle) | `WORK-C07 a cancel abandons a controller residual's refused turn`; `WORK-C07 a task cancel cleans up a controller residual refused at its cut`; a residual L10 cell (planned; the landed L10 test refuses a work) | ready |
| scheduler cleanup raising (R3-1) | runtime/native/tasks/controller_residuals.zig, runtime/native/tasks/turn_verdict.zig | one toggle, two lines: controller_residuals.zig:389 as in SIM-3 (`.cancel_command = command == .cancel` → `.cancel_command = false`, so the cleanup's cancel is refused) and turn_verdict.zig:1157 (`cleanup`): `if (err != error.PublicationRefused) return err;` → `if (true) return err;` (at edabbcf1 `cleanup` records a refused cleanup cancel as one `blocked` event [B-8] through `cleanupBlocked` instead of raising; the second line raises it out of `settleControllerResiduals` via `else => return err`) | `WORK-C07 a task cancel cleans up a controller residual refused at its cut` | ready |
| a residual cancel admitted without an abandon (SIM-2) | runtime/native/tasks/controller_residuals.zig | controller_residuals.zig:548 (`commitResidualControl`): `if (command == .cancel and turn_verdict.Verdict.plan(decided, .reopen) == .abandons) {` → `if (false and command == .cancel and turn_verdict.Verdict.plan(decided, .reopen) == .abandons) {` | `WORK-C07 a cancel abandons a controller residual's refused turn`; T-SIM (planned) | ready |
| `cancelling` from `cancels(row)` only (SIM-3) | runtime/native/tasks/controller_residuals.zig | controller_residuals.zig:389: `const input: turn_verdict.Input = .{ .cancel_command = command == .cancel };` → `const input: turn_verdict.Input = .{ .cancel_command = false };` (cancelling then comes from the row's `!cancellation_applied` alone, turn_verdict.zig:45) | `WORK-C07 a cancel abandons a controller residual's refused turn`; T-SIM and a residual L10 cell (planned) | ready |
| a park that calls Kosmos (N-2) | runtime/native/tasks/turn_verdict.zig | insert before turn_verdict.zig:704 (`applyRefusal`; :756 has the same text in `refuseBoot`): `Lifecycle.endActive(self, .discard) catch \|err\| {` → `if (staged.settlement == null) _ = try driver.copyAttempt(a);⏎Lifecycle.endActive(self, .discard) catch \|err\| {` | `root cut refusal: a requested root's transient` (both T-B2 cells assert `kosmos_calls == .{ .adopt = 1 }`); `T-N2 a sliced work's transient plan makes no Kosmos call`; T-N2 residual and boot cells (planned) | caught at 18195d91 (pre-rebase head): T-B2a "Field copy_record incorrect. expected 0, found 1" [tog-n2-root.log]; T-N2 "expected 0, found 1" [tog-n2-work.log] |
| custody passed to a slot before its commit (N-1) | runtime/native/tasks/turn_verdict.zig | insert before turn_verdict.zig:704: `Lifecycle.endActive(self, .discard) catch \|err\| {` → `if (staged.settlement == null) driver.slotCommitted(true);⏎Lifecycle.endActive(self, .discard) catch \|err\| {` | T-N1 (planned); L1 count (planned) | ready |
| no `certifier.release(K)` on an end or drop with `slot` (r3 M-1) | runtime/native/driver.zig | end half: driver.zig:1718 (`mark`): `if (owner.attempt == .armed and owner.attempt.armed.slot)` → `if (false and owner.attempt == .armed and owner.attempt.armed.slot)` (acaac3f2 moved the release into this guard; deleting :1719 would make :1720 its body). Drop half, as a separate toggle: driver.zig:1287 (`call`): `if (armed.slot) self.releaseSlot(armed.key) else {` → `if (armed.slot) {} else {` | drop half: `T-B7 a sliced work's transient refusal retries from its parked state` (asserts K0 has left `namespace.custody` after the barrier); end half: T-M1 (planned); L1 map check (planned) | ready |
| the abandon routed through execution replay, or a branch that skips a shape check (r3 M-2) | runtime/native/tasks/workspace_control_validation.zig | workspace_control_validation.zig:127: `if (try ctx.abandoned()) return;` → (line deleted). Check-skip variant, as a separate toggle: :213 (`abandoned`): `if (turn_verdict.Verdict.validate(record, facts, .reopen) != .abandons)` → `if (false and turn_verdict.Verdict.validate(record, facts, .reopen) != .abandons)` | deletion: `a refused work's turn cancelled without a fence is abandoned` (its `exportCheckpoint` runs the validator); `T-N3 an outer-and-cut-cleared cancel on a row the verdict blocks is rejected` (its `validateWorkspace` after the real abandon); check-skip: the same T-N3 test (its forged blocking-cut cancel must be InvalidArchive) | ready |
| `slot` kept after leaving `armed` (r3 m-1) | runtime/native/driver.zig | driver.zig:1542 (`moveAttempt`; the same text is at 1344 and 1351 `settle`, 1521 `surrenderHeld`, 1531 `releaseHanded`, 1571 `handed` and 1720 `mark`): `owner.attempt = .none;` → (line deleted; the old driver keeps `armed{K, slot}` after `successor.attempt` takes it) | T-M1 (a′) cell (planned); an L1 armed-key cell (planned; `L1 a rebase moves a handed key with the root's driver` was not checked against this edit) | ready |
| a cancelled blocked boot held by its cut gate (r3 m-2) | runtime/native/tasks/controller_succession.zig | controller_succession.zig:77 (`saveControllerSuccession`): `if (operation_value.diagnostic != null and value.blocker == .publication_refused)` → `if (false and operation_value.diagnostic != null and value.blocker == .publication_refused)` (the aborted boot keeps its held `publication_refused`, the stale-blocker finding of r3 m-2; at edabbcf1 `pumpSuccession` gates only through `controllerCutCurrent` (controller_succession.zig:206), which raises Canceled at :157 before anything reads the boot's cut, so the gate half has no one-line toggle) | `WORK-C07 a cancelled blocked boot aborts and clears its blocker` | ready |
| a succession lift admitted without L14 (r3 m-6) | runtime/native/tasks/succession_validation.zig | none: `validateSuccessionCut` (fe930a55) checks only the final record's class, counts and reopen limit | T-m6 (planned) | not built: no succession transition in the archive (only the succession's final record is kept) |
| an omission row written at a park, or for a moot drop (N-2) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:687 (`applyRefusal`, in the `staged` literal at :686-689; :640 has the same text in `refuseFirst`): `.settlement = value.settlement,` → `.settlement = value.settlement orelse if (driver.omission()) \|held\| evaluator.Settlement{ .missing = held } else null,` | `root cut refusal: two OutOfMemory drops on a requested turn restart it without an omission` (case b); `root cut refusal: a resumed root's slot-key drop then transient refusal keeps its evidence` (T-N2 a; asserts zero overflow rows) | ready |
| an abandon without an execution bump, or a validator that rejects one (N-3) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:333 (`abandon`, work arm; :328 has the same text in the residual arm): `row.execution_revision = try std.math.add(u64, row.execution_revision, 1);` → (line deleted) | `a refused work's turn cancelled without a fence is abandoned`; `T-N3 an outer-and-cut-cleared cancel on a row the verdict blocks is rejected` (both assert execution + 1) | ready |
| a residual validator without cut checks (m-7) | runtime/native/tasks/workspace_residual_validation.zig | workspace_residual_validation.zig:679-680 (`cutChanged`, last arm of the `moment` initializer): `else⏎return error.InvalidArchive;` → `else⏎.refusal;` (0a1c1746 folded the refusal/reopen admission into `moment`; any changed residual cut is then admitted and only the blocker check remains, as with the 0ce507a0 toggle) | T-N3 residual case (planned) | ready |
| `retire` on a refusal path (m-6) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:704: `Lifecycle.endActive(self, .discard) catch \|err\| {` → `Lifecycle.endActive(self, .retire) catch \|err\| {` | `a transient one whose resident fails to tear down fences storage`; `WORK-C07 a residual's transient refusal that fails to tear down fences storage`; a test that counts `.discard` (planned) | ready |
| a validator that trusts the stored premise digest (B-6) | runtime/native/tasks/workspace_control_validation.zig | workspace_control_validation.zig:672 (`refusal`): `return turn_verdict.refusalOf(prior, after, try ctx.recomputed(after));` → `_ = ctx;⏎return turn_verdict.refusalOf(prior, after, after.premises);` (validator toggle (b)) | `B-6 a first refusal under a premise digest the validator does not recompute is rejected` | caught [s6b/logs/tog-b6.log: "expected error.InvalidArchive, found void"] |
| cleanup re-issued while blocked (B-8) | runtime/native/tasks/scheduling.zig | scheduling.zig:301 (`residualCancellationPending`): `if (saved.value.kind == .blocked and` → `if (false and saved.value.kind == .blocked and` (the matching `blocked` event no longer ends the scan, so the cleanup cancel is re-issued on every pump) | `WORK-C07 a blocked automatic residual cancel records one transition and idles` (T-B8; asserts eight idle pumps and one `blocked` event) | ready |
| hint from `record.cancel` (R6-1) | runtime/native/host.zig | host.zig:229 (`clientFailure`): `const recovery = client.refusalHint();` → `const recovery = if (record.cancel) "change_premises" else failureRecovery(kind);` | none possible (equivalent mutant; left out of the catch-rate count) | equivalent, by reading at edabbcf1 (coordinator ruling: no owner input). `raise` (turn_verdict.zig:596-604) sets `cut_cancel_refused` to `Verdict.plan` of the raised record with cancelling = true and cancel = record.cancel. Both callers raise only a record that blocks at `.reopen` (`admit` :614; `reopenTurn` :1041), so the record holds a class and refuses (`decide`, :233-247). With cancel false that plan abandons, and with cancel true it blocks; the boot (`restarts`) plans `.runs` and its record's cancel is always false (`refuseBoot` passes false, :760). So `cut_cancel_refused` equals `record.cancel` at every raise, and the toggled hint (`failureRecovery(.PublicationRefused)` is "cancel_or_change_premises", host.zig:393) equals `client.refusalHint()` (client.zig:575-578) |
| `return err` after settle in pump (R15-2) | runtime/native/driver.zig | driver.zig:983 (`pump`; the same text is at 966 `beginAdvance`, 1025 `retainCapsule`, 1061 `copyAttempt`, 1229 `publish`, and in Root at 2138 `advance`, 2150 `ended`, 2198 and 2202 `retainTurn`): `.refused => \|refused\| return .{ .refused = refused },` → `.refused => \|refused\| return self.failed(refused),` | `two OutOfMemory failures at a pump back off without failing the host`; `a semantic failure at a pump blocks its subject without failing the host`; L6 (planned) | ready |
| retainCapsule outside `call` (B-9) | runtime/native/driver.zig | driver.zig:1023-1026 (`retainCapsule`): `const receipt = switch (try self.call(retainCall, .{provenance})) {⏎.ok => \|value\| value,⏎.refused => \|refused\| return .{ .refused = refused },⏎};` → `const receipt = try self.retainCall(provenance);` | `root cut refusal: retainCapsule OutOfMemory twice at a suspend is a refusal value` (T-B9a root cell); `T-B9a a work suspend's retainCapsule OutOfMemory twice is a refusal`; `T-B9a a residual suspend's retainCapsule OutOfMemory twice is a refusal` | ready |
| an unfenced suspend commit (B-9) | runtime/native/tasks/workspace_execution.zig | workspace_execution.zig:1253 (`workspacePumpDriver`, which reaches `workspaceSuspendPump`; :1678 has the same text in `workspaceOneCall`): `errdefer Refusals.fenceOf(self);` → (line deleted) | `T-B9b a failed suspend commit after a pump fences and keeps its slot` | ready |
| drive returns a bare error (R17-1) | runtime/native/tasks/admission.zig | admission.zig:98: `.refused => \|refused\| return Refusals.refuseFirst(self, refused),` → `.refused => \|refused\| return root.driverOf().failed(refused),` | L6 first-turn variant (planned) | ready |
| boot transient as a host error (B-3) | runtime/native/tasks/controller_succession.zig | controller_succession.zig:410 (`refusedBoot`): `if (transient and refused.settlement == null)` → `if (false and transient and refused.settlement == null)` (a transient boot refusal then goes to `refuseFirst` and `controllerPreparationFailure`, which raises OutOfMemory as a host error and fails the succession on Busy) | `WORK-C07 a controller boot's transient refusals back off and never fail the host` | ready |
| an unconditional caller fence on a refusal arm (R2-1, R4-1) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:672 (`refuseCut` catch; :636 has the same text in `refuseFirst`): `self.scheduling.fence_decided = true;` → (line deleted) | `workspace commands leave storage open when a sliced transient refusal fails to record`; L9 (planned) | ready |
| a surrender counted as a fence input (B-4) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:708 (`applyRefusal`): `errdefer if (staged.settlement != null) self.namespace.fence();` → `errdefer if (staged.settlement != null or self.namespace.refusals.count != 0) self.namespace.fence();` | L9 adaptive and cancelling cells (planned) | ready |
| a settlement appended to Pending (B-1) | runtime/native/tasks/turn_verdict.zig | one toggle, two lines: turn_verdict.zig:798 (`commit`): `try store(self).begin();` → `try store(self).begin();⏎try staged.stage(self.certifier);⏎try self.namespace.commit("certification.refusal");⏎try store(self).begin();` and :837 (`put`): `try staged.stage(self.certifier);` → `_ = staged;` (at edabbcf1 every turn kind stages its settlement in `put`, inside `commit`'s transaction; the toggle commits it alone first) | `root cut refusal: a fault at the refusal's commit leaves the refused attempt settled once`; `root cut refusal: a fence after a failed settle records no refusal and parks the key` (T-B1) | ready |
| a Kosmos call inside park for `.requested` (B-2) | runtime/native/tasks/turn_verdict.zig | insert before turn_verdict.zig:704: `Lifecycle.endActive(self, .discard) catch \|err\| {` → `if (staged.settlement == null) _ = try driver.beginAdvance(.none, 0);⏎Lifecycle.endActive(self, .discard) catch \|err\| {` | `root cut refusal: a requested root's transient` (T-B2 cells; `kosmos_calls` must stay `.{ .adopt = 1 }`) | ready |
| a work parking K with its old capsule (B-7) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:284 (`settledTurn`): `if (record.class == .transient) return kept;` → `_ = record;` (a transient park no longer keeps its (P0, K0, R0) slot; nearest toggle, a literal "K with old capsule" write needs new code) | `root cut refusal: a blocked transient turn resumes under its key after a restart` (root analog); `T-B7 a sliced work's transient refusal retries from its parked state` (asserts the outer operation is unchanged) | ready |
| the validator deciding on the pre-lift record (B-6) | runtime/native/tasks/turn_verdict.zig | insert before turn_verdict.zig:439 (`scope`): `const lifted = scoped.lift() orelse return scoped;` → `if (true) return scoped;⏎const lifted = scoped.lift() orelse return scoped;` (removes step n: decisions still use `current()`'s lifted record, but no `lift` transition reaches the archive, so the validator decides on before's record) | `T-B19 a bare lift is admitted only when its pair is fenced or its premises changed`; `L14 a lift written before an import validates on the importing binary` (both require a `lift` event via `liftedAt`); T-B6 archive check after a fenced cancel (planned) | ready |
| a bare lift admitted without cause (B-19) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:576 (`liftAdmitted`): `if (contracts.eql(prior.premises, recomputed) and` → `if (false and contracts.eql(prior.premises, recomputed) and` | `T-B19 a bare lift is admitted only when its pair is fenced or its premises changed` (its unfenced, unchanged-premise lift must be InvalidArchive) | ready |
| a storage-fault proxy for teardown (B-5) | runtime/native/driver.zig | driver.zig:1729 (`tearDown`): `try endFault(.teardown);` → (line deleted; the seam moved into `endFault`, driver.zig:349, which the `.release` and `.private` effects still use) | `a transient one whose resident fails to tear down fences storage`; `WORK-C07 a residual's transient refusal that fails to tear down fences storage`; `a failed end resumes at a failed teardown without a second surrender` (each needs the injected teardown to fire) | ready |
| settle before mark in reject (R13-1) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:654 (`settleFirst`): `try Lifecycle.endActive(self, .discard);` → `defer Lifecycle.endActive(self, .discard) catch self.namespace.fence();` | L2 (planned); an L4 cell through `settleFirst` (planned) | ready |
| a panic in an end path (R15-1, B-13) | runtime/native/driver.zig | driver.zig:1683 (`end`; :1387 has the same text in `lose`, :1520 in `surrenderHeld`): `try self.giveBack(key);` → `self.giveBack(key) catch @panic("surrender failed");` | `a restarted driver whose surrender fails returns the failure`; its product-path variant [B-21] (planned) | ready |
| a raw `initial.cut` verdict (R5-1) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:613 (`admit`): `const scoped = try scope(self, a, parent, turn, input);` → `const raw = turn.stored();⏎var scoped = try scope(self, a, parent, turn, input);⏎if (raw) \|held\| scoped.record = held;` (`admit` now scopes, and lifts, before deciding; the toggle decides on the row as read) | `root cut refusal: a record is void while its turn's pair is fenced`; L7 (planned) | ready |
| `cutOf` in drive, or causes in checkRootResult (R17-2, B-12) | runtime/native/tasks/root_execution.zig, runtime/native/tasks/certified_publication.zig | none faithful. d7d3a834 (now landed) moved checkRootResult's undecodable/oversize causes unchanged into `decideRoot` (certified_publication.zig:73), and `Driver.drive` (driver.zig:1196) runs no `cutOf` and has no product caller. Nearest, which removes the causes rather than moving them: one toggle, two lines, root_execution.zig:151: `var decided = try cuts.decideRoot(Types, self, a, .{` → `var decided = try cuts.decide(self, a, .{` and :156: `}, &checked);` → `});`. Separately, at edabbcf1 the first turn's `Driver.cutOf` runs outside `decide` in `Root.completed` (driver.zig:2082), which admission.zig:96 calls | L8 structural check (F6, pending) | pending F6: L8 is a structural check (coordinator ruling; owner decision: "After Kosmos publishes, one decision with a closed set of causes is the only source of cut refusals."). `Root.completed` (driver.zig:2082) builds a `.cut` refusal from `Driver.cutOf` after the turn published, outside `decide`, and admission.zig:96-98 routes it through `refuseFirst`: a second source. F6 routes the first turn through `certified_publication.decide` and adds a whole-tree check; this row's toggle and catcher are filled when that lands |
| `arm` erases `dropped` (R14-1, R15-3) | runtime/native/driver.zig | one toggle, two lines: driver.zig:1471 (`arm`): `.armed, .dropped => return,` → `.armed => return,` and driver.zig:1473: `.none, .unselected => owner.attempt = .none,` → `.none, .unselected, .dropped => owner.attempt = .none,` | L3 (planned) | ready |
| a drop report replaced at a pair change (B-15) | runtime/native/driver.zig | driver.zig:1602 (`certified`): `const dropped = if (report) \|omitted\| omitted.dropped else null;` → `const dropped = if (report) \|omitted\| (if (contracts.eql(omitted.pair, pair)) omitted.dropped else null) else null;` | T-B15 (planned) | ready |
| `move` from an ending driver (R16) | runtime/native/driver.zig | driver.zig:1720 (`mark`): `owner.attempt = .none;` → (line deleted; the ending driver stays `armed` after its custody moved) | in-file `a transient failure keeps an armed capture until a retired driver surrenders it` (asserts `.none` after `retire`); L4 `a failed end resumes at` | ready |
| an allocation on the drop path (delta 1, B-23) | runtime/native/driver.zig | insert before driver.zig:1303 (`drop`): `const dropped = try Certification.drop(owner.host(), owner.resident, armed.key);` → `owner.parent.free(try owner.parent.alloc(u8, 1));⏎const dropped = try Certification.drop(owner.host(), owner.resident, armed.key);` | T-B23, KT-1 (planned) | ready |
| a barrier inside surrender (R1-3) | runtime/native/certification.zig | append after certification.zig:2174 (`surrender`; file unchanged since 0ce507a0): `arrivals.append(.{ .owner = self, .subject = subject, .key = key });` → `arrivals.append(.{ .owner = self, .subject = subject, .key = key });⏎try self.namespace.barrier();` | "a surrender whose drain fails reports storage and returns custody" (planned) | ready |
| `lose` on an ended driver passes (R1-6) | runtime/native/driver.zig | driver.zig:1381 (`lose`; :1675 has the same text in `end`): `.ended => return error.InvalidState,` → `.ended => return,` | `a discarded driver refuses to be lost` | ready |
| a bounded pacing table, or cumulative k (R4-2, B-22) | runtime/native/tasks/scheduling.zig | bounded table: append after scheduling.zig:120 (`pace`; :127 has the same text in `unpace`): `const index = runnableIndex(self, subject) orelse return;` → `const index = runnableIndex(self, subject) orelse return;⏎var paced: usize = 0;⏎for (self.runnable.items(.until)) \|until\| paced += @intFromBool(until != 0);⏎if (paced >= 16) return;`. Cumulative k, as a separate toggle: scheduling.zig:121: `const step: u6 = @intCast((refusals -\| 1) % @import("turn_verdict.zig").retries);` → `const step: u6 = @intCast(@min(refusals -\| 1, 6));` | bounded: `root cut refusal: sixteen waiting subjects still leave a backoff before each try`; `root cut refusal: seventeen subjects refused transiently each back off` (L11); cumulative: `root cut refusal: transient waits are 100 then 200 ms, block at the third, reset on reopen` (T-B22) | ready |
| an abandoned root whose final row keeps its refused cut (root abandon validator) | runtime/native/tasks/workspace_replay.zig | workspace_replay.zig:501 (`PublicationValidation.finish`): `if (validation.root_history.abandoned) try Controller.validateAbandonedRoot(` → `if (false and validation.root_history.abandoned) try Controller.validateAbandonedRoot(` (validator toggle (a)) | `root cut refusal: an abandon whose final row keeps the refused cut fails validation` | caught [s6b/logs/tog-root.log: "expected error.InvalidArchive, found void"] |
| a lift recomputed with the validating binary's executable instead of the record's (L14) | runtime/native/tasks/turn_verdict.zig | turn_verdict.zig:572 (`liftAdmitted`): `const executable = after.executable;` → `const executable = parent.runtime_identity;` (validator toggle (c)) | `L14 a lift written before an import validates on the importing binary` | caught [s6b/logs/tog-l14.log: InvalidArchive at liftAdmitted's `!contracts.eql(after, fresh)` on the importing binary] |
| an imported lift checked only against the importer's committed fences (L14, import order) | runtime/native/tasks/checkpoint.zig | checkpoint.zig:266 (`validateImportedArchive`): `self.carried_fences = manifest.certification.fences.items;` → `self.carried_fences = &.{};` | `L14 a lift written before an import validates on the importing binary` | caught: the head before 24b8ee2a, which lacked the carried fences, FAILs it [s8d-ws.log]; PASS after [s8i-ws, s8l-ws, s8o-ws]; the toggle itself not built |
| a rebase that refuses a handed key instead of moving it (L1) | runtime/native/driver.zig | insert after driver.zig:1536 (`moveAttempt`): `std.debug.assert(successor.attempt == .none);` → `std.debug.assert(successor.attempt == .none);⏎if (owner.attempt == .handed) return error.InvalidState;` | `L1 a rebase moves a handed key with the root's driver` | caught at the tree that became ccd3ba18 [tog-l1.log] |
| a residual cancel turn's retain refusal decided without the turn's cancel (43d23910) | runtime/native/tasks/lifecycle.zig | lifecycle.zig:276 (`retainActive`): `_ = try Refusals.refuseCut(self, a, subjectOf(self.active.?), refused, cancel, .{});` → `_ = try Refusals.refuseCut(self, a, subjectOf(self.active.?), refused, false and cancel, .{});` | `T-B9a a residual suspend's retainCapsule OutOfMemory twice is a refusal` | caught at the tree that became f379df36: `residual.cut.?` is null after the park [tog-retain-ws.log] |
| a cancel command's abandon of a turn refused inside it rejected when the row holds no cut (54a2b563) | runtime/native/tasks/workspace_control_validation.zig | workspace_control_validation.zig:210 (`abandoned`): `return try ctx.cancelAbandoned(before, control);` → `return false;` | `workspace commands abandon a refused work's turn at resume while its cancel is pending` | not built |
| a work row that keeps a refused turn's cut while a cancel waits on that turn (forged archive; the shape the deleted held arm judged) | runtime/native/tasks/workspace_control_validation.zig | workspace_control_validation.zig:118 (`run`): `try refusedUnderCancel(ctx.self, ctx.a, ctx.item);` → `if (false) try refusedUnderCancel(ctx.self, ctx.a, ctx.item);` | `workspace commands validation refuses a refused turn's cut kept under a pending cancel` | caught by a head without the check: c15ebe79 accepts the forged archive, "expected error.InvalidArchive, found void" [kc1-ws.log]; PASS with the check [kc2-new.log] |

Rows whose catching test may not catch the edit (only the rows marked caught were run; every other row is by reading; these notes were read at f7f284fa unless they name edabbcf1):
- `retire` on a refusal path (m-6): `endFault(.teardown)` (driver.zig:1729) fires before the teardown-kind switch, and neither teardown test nor the L4 cells check the kind; only a test that counts `.discard` catches it.
- a residual validator without cut checks (m-7): B-6, T-B19, L14 and T-N3 forge work cuts only (`forgeLastCut`); no test forges a residual cut that is neither a refusal nor a reopen.
- a raw `initial.cut` verdict (R5-1): the work "cancelled after its pair's fence" test admits the cancel under either record (a cancel on a held record abandons), and its fenced branch returns before `exportCheckpoint`; only a resume shows the raw verdict, so use the root "record is void" test.
- `arm` erases `dropped` (R14-1, R15-3): the requested-OOM-drops test and T-N2 (a) never call `arm()` on a `.dropped` attempt (the publish retry runs inside `call`, and `arm()` returns early while advancing); only L3 catches it.
- scheduler cleanup raising (R3-1): turn_verdict.zig:1157 alone is not caught by WORK-C07, whose cleanup cancel abandons; it needs the :389 line (as given) or T-B8's refused cancel-turn residual.
- settle before mark in reject (R13-1), `slot` kept after leaving `armed` (r3 m-1), and the end half of no release with `slot` (r3 M-1): no test exercises the order or the moved/marked slot. The landed L4 cells (`a failed end resumes at`) drive a bare driver with a fresh key, not `settleFirst` or a slot; these rows still depend on L2, T-M1 and L1. The M-1 drop half is caught by T-B7's custody assertion.
- `move` from an ending driver (R16): the in-file test catches it by its `.none` assertion after `retire`; the L4 cells never read the attempt after `end`, so they may pass.
- custody passed to a slot before its commit (N-1), a surrender counted as a fence input (B-4): T-B2 and T-B7 refuse under a slot-named key, where `slotCommitted(true)` changes nothing, and no step after the errdefer fails; only T-N1 and the L9 cells catch them.
- a panic in an end path (R15-1, B-13): `T-B13 a realization whose discard fails twice still decides and leaves no host behind` injects a discard failure, not a surrender failure, so it never reaches the toggled `giveBack`; it is not listed as a catcher.
- an allocation on the drop path (B-23): caught only if T-B23 fails the driver's `parent` allocator.
- a work parking K with its old capsule (B-7): the toggle is still the nearest one (the slot is cleared, not rewritten); T-B7 now covers the work path.
- hint from `record.cancel` (R6-1): an equivalent mutant at edabbcf1 (see its status); it is not counted.
- Resolved since 0ce507a0: `cancelling` from `cancels(row)` only (SIM-3). The WORK-C07 residual scenario asserts that its refusal blocks, which at f7f284fa requires `cancellation_applied == true` (`refuseResidual` returns CorruptState on an abandon), so the cancel is cancelling only through the command and the test catches the toggle.
- Resolved since f7f284fa: retainCapsule outside `call` (B-9) now has work (9b58419e) and residual (f379df36) T-B9a cells besides the root cell; the N-2 park row is caught by the toggle runs named in its status.
- Resolved in S6B: the held arm of `abandonedTurn` (workspace_guest_validation.zig), which accepted a pump-time abandon on the stored cut, is deleted (c15ebe79; reasoning in impl/logs/deleted-tests.md), and the row shape it judged is rejected where each work row is admitted (144c364d, `refusedUnderCancel`; the last table row).

### Simulator acceptance [SIM]

- **T-SIM.** Run the two live probes, `residual_cut_refused` and `residual_cut_transient` (seed 152, simcov-e7 7262f699; `sim-e-tools/fam.sh … 152..152`), against the constructed head.
  - Expect `failures=0` with an empty law list. That means residual.advance, residual.cancel, residual.dispose and residual.resume all hold, and the refused turn reruns 0 times.
  - Expect the deterministic probe to stay blocked after its resume.
  - On 89fc090e these probes fail at residual.cancel@4/@5 and residual.dispose@6, so they are the falsifier [read succ5/sim-e10.md Part 2].
- **Product tests for the residual path.**
  - WORK-C07 "a cancel abandons a controller residual's refused turn" asserts that the abandoned turn never reruns, for both the deterministic and the transient cause [SIM-2].
  - workspace_programs.zig:20284-20304 asserts that dispose succeeds after the cancel applies [SIM-1].
  - "a residual resumed after a deterministic refusal stays blocked" is new [SIM].
- **E5-R3-1 stays a product test,** because the simulator does not cover it: WORK-C07 "a task cancel cleans up a controller residual refused at its cut", plus T-B8.

### Simulator laws to add (local only)

- key linearity (L1);
- drop-report conservation (L3);
- a refusal never ends the serve loop (L6);
- executor and validator agree (L7);
- the fence law (L9);
- the pacing bound (L11);
- settlement with slot clearance (L12);
- cleanup progress (L13).

### CI lanes the implementation must pass

- Kosmos #92: its own native, wasm and TigerStyle lanes for step 0.
- Hosted Linux: build, native, downstream, owner tasks, workspace, TigerStyle+ty, added-lines and laws.
- macOS fallback (workflow_dispatch): native, downstream, owner and realization. The 600 s per lane is a time gate only.

## 7. Open questions [B-23, N-2, B-19]

- **Q1 (answered by the coordinator).** Admission and work start fail the request (a). The boot retries transient refusals with the backoff, realized by B-3 (§1.3).
- **Q2 (ruling-5 nuance; unchanged, no ruling seen).**
  - Apply ruling 5 to the owed drop report.
  - Recompute selection omissions at each arm [read driver.zig:1151-1174].
  - **Recommend** this as in v1.
- **Q3 (closed by B-23).** Kosmos `drop` is pulled into this successor (step 0), together with `copyRecord` [B-16]. **The re-pin needs a push of #92 by the coordinator.**
- **Q4 (kept).** Keep the fence for a failed teardown. The breaker found it sound once B-5's seam exists.
- **Q5 (closed by B-7, B-15; reopened as Q6 by N-2).** v2 recorded a drop report whose pair changed on its own pair, at step n or at the publication row.
- **Q6 (accepted, D6-rulings-3) [N-2, B-15].**
  - At a pair change, v3 records a drop report on the next outcome's row, using that outcome's pair, not "on its own pair".
  - The reason: an omission row needs an outcome's ordinal, and none exists on the old pair without taking one (§1.5.2).
  - **Recommend** the next-outcome carrier. It is the owner text's own carrier ("rides to the next publication or refusal"), and it needs no ordinal.
- **Q7 (left as is; recorded residual, D6-rulings-3) [B-19].** Reopen it if a review shows a lift admitted earlier than its fence that changes behaviour.
  - L14's fence case checks that the fence exists, not when it came. Ordering would need a durable store-wide commit sequence on PairState and on subject rows, which is two format changes.
  - **Recommend** leaving it open for now. Fences are monotone, so the only forgery admitted is a time shift of a lift whose fence is real.

## 8. Assumptions and known limits for the breaker [B-18, B-20, A3, A5, m-2, m-4, B-19]

- **A1 [B-18; v3: the suspend only].**
  - The suspend commit is "capsule at point P, then the record at the same P". Today that is retainCapsule [read driver.zig:1806] and then openAttempt's take and adopt [read driver.zig:1811, :1335-1340]. In v3 it is retainCapsule and then `copyRecord`, both through `call`. No park writes the pair [N-2].
  - Kosmos publishCapsule serializes no attempt [read Kosmos interpreter_v2/resident.zig:1114-1143 (breaker)].
  - The row's `OpenAttempt` stored object is a durable copy of the record [read certification.zig:1686-1693 (breaker)], and restore re-adopts it [read driver.zig:586, :1335-1348].
  - L12 (B-1) and case (a) of §1.5.2 depend on that copy.
- **A2 [B-2; replaced].** Today retainTurn runs beginAdvance for a `.requested` turn [read driver.zig:1801-1805]. v2 removes that call: such a turn takes the committed-state arm.
- **A3 [unproven; no action, per the ruling].** That a work whose remote state is newer never runs a local turn.
- **A4 [replaced by L14].** Validators now check a lift's justification, not only its shape.
- **A5 [assumed; checked during implementation].** The §5 estimate is ±40%.
- **A6.** First turns follow the Q1 answer. The boot is a `Scoped` subject (B-3).
- **A7 [B-20; restated].** The Reaper is intrusive: a `reap_next` link in each driver's storage, with a list head per owner. A push is a pointer write, so it cannot fail and needs no capacity or driver-count bound [derived]. The v1 bound was false: no driver-count constant exists [read driver.zig:327-332].
- **A8 [assumed].** A `.requested` turn's control and quantum are durable before the turn runs, so the committed-state arm can retry from the checkpoint after a restart. restartRetained reads them from the stored operation [read tasks/lifecycle.zig:402-432]. T-B2's restart variant decides it.
- **A9 [decided by evidence; B-19].** The archive cannot place a pair fence by revision. PairState is a single overwritten row per pair, and no durable clock is shared with subject rows (§1.6). L14 checks that the fence exists. The ordering gap is Q7.
- **A10 [false; repaired by m-2].** Kosmos `drop` can fail with Busy on registry re-entry [tested: KT-3]. Busy is a transient refusal (§1.2). InvalidHandle, InvalidState and PublicationUncertain stay host faults.
- **A11 [assumed].** `runtime_cache.families` entries exist only while their runtime is held. T-F3 decides it.
- **A12 [replaced by m-4].** The B-8 record reuses the existing `blocked` event kind with {residual, control_revision, premises} data, inside a task transition that bumps task.revision, as reopenRoot's `controller.reopen-limit` does (§1.5). T-m4 checks that the archive validates it.
- **A13 [assumed; N-2].** In the rewritten requested-drops test, the fixture re-selects the retry at the same ordinal, so K′ is captured. If it does not, the assertion becomes the selection's own omission. This is checked when the test is rewritten.
- **Dependency.** Step 0's re-pin needs the coordinator to push the Kosmos #92 commit (§5, step 0c). Steps 1-10 can proceed against the local tarball.

Status: v4, revised in place on 2026-12-08 from D6-recheck-v3.md and D6-rulings-3.md. The design gate is closed; implementation of §5 steps 1-11 proceeds on eed50807. Q6 accepted; Q7 a recorded residual. Earlier status (v3): revised from D6-recheck.md and D6-rulings-2.md.
 Open for a ruling: Q6 (the carrier for a drop report at a pair change) and Q7 (the fence-order gap). Steps 1-10 are held until the coordinator says otherwise. v2's status was: accepted pending the breaker's re-check, with record-at-park, the requested-turn test rewrite and the B-9 degrade ruled. v3 supersedes the first and third of those.


Actual: v2 finished 05:34 PST, against the 45m estimate (started 05:16, due 06:15). v1 is kept at d6-logs/v1-design.md.
Actual: v3 finished 06:16 PST, against the 30m estimate (due 06:42). Reading the code for v3 ran from about 06:03, in parallel with step 0's last gates; writing ran 06:12-06:16. That is about 13 min of v3 work. v2 is kept at d6-logs/v2-design.md; the v3 edit scripts are in d6-logs/v3/.
