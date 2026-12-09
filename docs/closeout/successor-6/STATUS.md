# PR #80 successor 6: status and how to continue

This is the entry point for continuing PR #80. Everything needed is in this folder and in the branch history.
**Delete `docs/closeout/` before the PR lands.** It is working material, not product documentation.

Continue with bare `/actuating` on PR #80 and this goal:
"finish successor 6 per docs/closeout/successor-6/STATUS.md, then review-closeout PR #80".
Don't use plain `/actuating review-closeout`. It would start by reviewing a head that is known to be unfinished.

## Where things stand

- Epoch 5 of the #80 review-closeout closed and was invalidated, which started successor 6.
  - It found material classes A-D, all from one family: how a certification attempt and its refusals end.
  - Successor 6 implements design D6 v4 (`design/D6-design.md`) and every test obligation in D6 §6.
- The work was stopped early on 2026-12-08 at the owner's request. Nothing was lost.
- The head **is not ready to merge and has not been gated**. Hosted CI is expected to go red, and may fail to compile.
- Kosmos PR #92 (perf/direct-evaluator) is at edf21cdb. Its CI is red. See "Kosmos #92" below.

### What the branch contains, after 89fc090e (the last green head of #80)

1. **Main line**, 55 commits ending at c651e368. Built by F6/S6V; report `reports/F6.md`, from the "S6V handoff" section on.
   - The last three commits are unbuilt:
     - 85d064ac: first-turn PublicationRefused with class and reason, plus TigerStyle function splits. One shadowing fix at workspace_commands.zig:234 has not been rebuilt.
     - b863536a: abandon clears runtime_capsule and runtime_dependencies, and the abandon validator requires it (workspace_control_validation.zig:273).
     - c651e368: tests. T-B7a, T-M1 work, PSU and the T-B1 residual are unverified.
2. **Law matrices L3/L6/L9**, 8 commits. Built by S6C; report `reports/S6C.md`.
   - Passing: L3 and T-B15; L6 115/140; L9 34 root/admission, 18 adaptive (including T-N1) and 39/42 workspace.
   - Red: 15 L6 cells (10 residual/controller-root advance, 5 rehome snapshot) and 3 L9 sliced cancelling-teardown cells. Their fixes were written but never built; they are now squashed into a1fb0caf, 0479bce5 and 3d5c381d.
   - Unverified: 10 guard cells.
   - Toggles: only R17-1 was ever built.
   - tiger reports 8 diagnostics in the main line's commits.
3. **Cut order and revision floors**, 4 commits. Built by S6B; report `reports/S6B.md`.
   - 2849b7d4: succession cut events.
   - 610938da: pins Kosmos edf21cdb. This commit compiled.
   - 5566c292: WIP. Orders cuts, stamps refusals forward only, floors restarted lifetimes and publishes root cut changes. It compiled, but its gates have not run.
   - 86747874: WIP T-m6 cells. 5 of the 15 tasks cells pass; the ws cells have never run.
     - It holds **temporary S6BDIAG prints** (`grep -n S6BDIAG test/protean/native_tasks.zig test/protean/native_certification.zig`). They are needed to fix cells 4 and 15. Remove them before the final gates.
4. **This docs commit.**

Merge notes (2026-12-09):
- Parts 2 and 3 were cherry-picked onto the main line, and S6C's three fix-up commits were squashed into their targets.
- Two conflicts were resolved, both additive:
  - `turn_verdict.zig`: both import lines kept.
  - `driver.zig`: S6B's new `outerRevision` added beside the main line's `snapshot`, which now returns `Outcome([]u8)`.
- **The merged head has never been compiled.**

### Old commit ids in the reports → commits on this branch

The reports were written before the merge and use the ids on the left.

| In the reports | On this branch | Subject |
|---|---|---|
| 2a701d34 | 04437835 | Check that a refused observation or runtime read at a guard stays a value |
| 9bc9128a | a1fb0caf | Check that a refused snapshot at a root's return home stays a value |
| 37157e59 | 8218b881 | Check that a refused runtime read at a root, work or residual suspend stays a value |
| 7b9c7594 | 0479bce5 | Check the fence of residual, boot and cancelling work refusals whose record or teardown fails |
| 9ebc398c | 3d5c381d | Check that a controller root's and a residual's advance refusal stays a value |
| a7f247ed | 69a1b092 | Check that a refused first turn settles exactly its deterministic refusals |
| a5e1f121 | 4b04418e | Check that an owner refusal of an uncertified publication fences only when its teardown fails |
| 63ba352f | e46151c6 | Check that a dropped capture is reported exactly once across continuations, restarts, capacity and a pair change |
| b523b149 | skipped (already on the main line) | Fail an L6 reach of a refusal site the cells do not drive |
| 51b4635c | 86747874 | WIP: T-m6 root, residual and work floor cells with temporary S6BDIAG prints (5 of 15 tasks cells pass at d3; fixes since d3 unbuilt; ws cells not run) |
| de365e2b | 5566c292 | WIP: order cuts by capsule revision, stamp refusals forward only, floor restarted lifetimes and publish root cut changes (compiles at d3; T-m6 cells not passing yet; gates not run) |
| 198035e4 | 610938da | Pin Kosmos edf21cdb for the restore revision floor and the resident revision |
| 364e26d4 | 2849b7d4 | Publish each succession cut change in a cut event and refuse a succession row whose cut the walk did not see published |

The S6C fix-up commits 6e9d8df9, fd1cfe6e and 4e068322 were squashed into a1fb0caf, 0479bce5 and 3d5c381d. The main line's ids (up to c651e368) are unchanged.

The reports' commands use machine-local worktrees: `succ6/v` (main line), `succ6/w` (cut order) and `succ6/x` (law matrices). They are all this one branch now; run those commands from a checkout of it. The scripts they call are in `tools/` and `patches/`. Their absolute paths point at the original machine, so adjust `S=`/`T=` before running them.

## Next steps, in order

1. **Fix Kosmos #92** (below). This branch pins edf21cdb through 610938da. After the fix, re-pin it to the fixed head.
2. **Make the head compile.** Build the owner-tasks and workspace check binaries (see "Commands"). Fix what the merge or the unbuilt commits broke.
3. **Finish each part** per its report:
   - Main line: `reports/F6.md` "Open items and exact next steps".
   - Law matrices: `reports/S6C.md` "Open items, next step and command". Fix the 18 red cells, verify the 10 guard cells and fix the 8 tiger diagnostics.
   - Cut order: `reports/S6B.md` "Exact next steps", steps 1-8. Cells 4 and 15 have specific diagnosis notes there.
   - Apply `patches/cut-order/kc-exemption.patch` (the outerRevision exemption in `tools/check_kosmos_calls.sh`).
4. **Re-injection toggles**: re-inject each confirmed defect and show the tests catch it.
   - `patches/main-line/tog7-chain.sh` is falsification round 2 and has never run.
   - S6C's 8 toggle specs are in `patches/law-matrices/` (`*.json`, `tg-*.diff`, `first-turn-request-form.py.txt`).
   - Also S6B's toggle builds, and the falsification patch `patches/cut-order/f-364e26d4-falsification-tests.patch`.
5. **Fold the pending design edits** into `design/D6-design.md`:
   - the §1.5 clause in `reports/F6.md` ("D6 §1.5 addition: abandon clears the runtime capsule");
   - the pending §6 edits in `reports/S6B.md` ("Pending D6 §6 edits", including 6 toggle rows).
6. **Final gates** on the head, with counts:
   - ReleaseSafe;
   - owner-tasks, ws-general, ws-runtime and executor-transcripts;
   - aarch64 Linux container (support step only);
   - `bash tools/tiger-style.sh 89fc090e HEAD` and `bash tools/check_added_lines.sh 89fc090e HEAD`;
   - `xargs zig fmt --check < repo_zig_paths.txt`, `sh tools/check_zig_paths.sh`, `tools/check_kosmos_calls.sh` and `tools/check_cut_causes.sh`.
7. **Push, then CI.** Push, then start the macOS fallback with `gh workflow run macos.yml -R tkersey/protean --ref perf/protean-p2`.
8. **Remaining open items** (details in the reports):
   - a shared adaptive warm-up helper for T-M1 work, T-B7a and S6C's 18 adaptive cells. Certification probation is at `runtime/native/certification.zig:172-174`; it needs N = 32 work publications;
   - T-M1 m1d via the root drop-half cell;
   - the stronger L1 form (a threadlocal key event log seam);
   - PSU in the fair app;
   - the T-B1 residual;
   - keep-the-cut;
   - 25 guard × advance/pump/retain/copy/publish cells;
   - uncertified residual/boot cells;
   - the open question at `runtime/native/driver.zig` near the realization request: a snapshot refusal during a realization request becomes a bare InvalidState;
   - after integration, consider collapsing the `*Floored` variants.
9. **Simulator re-injection** on the finished head:
   - 37 rows, 7 stale law pins, and power-loss-recovery@34343.
   - The simulator branches are local to the owner's machine and are never pushed.
   - Then run the performance A/B against 89fc090e.
10. **Epoch 6** of the #80 review-closeout. Then Kosmos #92, then Horos #192.
11. **Open question for the owner**: should a hosted Linux CI job be added for the owner-tasks and workspace suites? No CI lane runs the L6/L9 matrices today. The recommendation is yes. Ask before building it.

## Kosmos #92: CI red on edf21cdb (previous head 67cfb7e2 was green, run 48083910092)

- Run 48190583506 failed the lockstep, lockstep-second and lockstep-third lanes. The budget and "Complete qualification" jobs failed as a result.
- The wasm kernel traps with `RuntimeError: memory access out of bounds` in:
  - `node ./test/current/one_shot.mjs <kosmos-kernel.wasm> ./test/direct/release-9.3.0/loop.bpi3`;
  - `test/current/kernel.mjs`.

  The build steps are check-one-shot and check-lockstep-portable.
- Those lanes were never run locally for the change (`reports/K6.md`). The only change since green is the three revision-floor commits:
  - 63210732 floors the restart's outer revision;
  - 9a0fdbca reports a direct resident's revision;
  - edf21cdb pins the host API digest.
- Likely cause, unverified: the wasm kernel ABI is generated from Host signatures, and adding `Host.restoreFloored` and `Host.residentRevision` changed the exports or layout. Another candidate: the floor, or the projectCore assert, behaves differently in wasm.
- First step: run `zig build check-one-shot check-lockstep-portable` on edf21cdb and on 67cfb7e2. Fix in Kosmos, the lowest layer.

## Design in force (full text: `design/D6-design.md`, rulings in `design/D6-rulings*.md`)

- **Kosmos revision floor**:
  - `Host.restoreFloored(prepared, allocator, state, producer, revision_floor)` gives revision = max(restored, floor). `Host.restore` delegates with 0.
  - `Host.residentRevision(resident)` gives the revision a direct resident's move to the core takes, which is max(1, floor).
- **One law for every subject**: a turn's outer_revision strictly increases across all its driver lifetimes.
- **Floors**:
  - They are kept on RootOperation.floor, ControllerResidual (written by the hold) and Work.floor (written at park, at the in-memory restart and at the abandon restart).
  - They are cleared at suspend, publication and abandon.
  - The walk ignores floors.
- **CutRecord.at**:
  - It is {capsule, revision}.
  - A refusal stamps {pending, its outer_revision}, or {null, Driver.revision()} when nothing is pending.
  - A null `at` occurs only for succession cuts.
  - Stamping is forward only: at := now iff now ≥ at.
- **Walk checks per publication**:
  - after.at == stamp(base.at, now);
  - a capsule in `at` is anchored;
  - progressed(last) is accepted only if after.at is later than last.at.

  later(P,Q) holds when P and Q have the same provenance and artifact, P.outer_revision > Q.outer_revision, and P.guest_revision ≥ Q.guest_revision.

## Owner rulings and rules that bind this work (verbatim)

- Refusals:
  - "Blocker publication_refused. Transient = {OutOfMemory, Busy, RegistryFull}."
  - "Backoff 100 ms·2^k, capped at 5 s, blocking at the 3rd attempt"
  - "Reopen backstop N=8"
  - "Per-subject premise digest"
  - "Cancel abandons a refused turn"
  - "-32012 cancel_or_change_premises"
  - "One rule for all subjects"
  - "Keep IncompatibleRuntime"
- "After Kosmos publishes, one decision with a closed set of causes is the only source of cut refusals."
- "fix in Horos/Kosmos rather than Protean whenever a lower layer can solve it"
- CI:
  - "Failing only on time means every test ran and passed and only an elapsed-time gate failed. A job stopped by its limit before its tests finished is NOT run — it blocks until a run where the tests complete and pass."
  - "before relaying any GREEN, check no job is cancelled/timed out and every lane's 'Qualify the lane' step ran."
  - The macOS fallback keeps per-lane 600 s budgets. Kosmos timeout-minutes is "a runaway backstop only, not a time gate".
  - "a doc change shouldn't invalidate an epoch."
- Don't open an epoch with unmet obligations or a test that is red on Linux.
- Reviews: Opus only, serial reviews, one at a time.

## Commands

The tools are in `tools/`. Adjust their absolute paths first.

- Build the check binaries (ReleaseSafe; `-j4` keeps memory in bounds):

  `zig build -j4 build-native-owner-tasks-check build-workspace-general-check -Doptimize=safe --prefix out --summary failures`

  This produces `out/verification/native-owner-tasks` and `out/verification/workspace-general`.
- Run selected tests by name substring:

  `node docs/closeout/successor-6/tools/run-tests.mjs out/verification/native-owner-tasks "T-m6" "root cut refusal"`

  Each argument is a filter. With no filter, it runs every test.
- `tools/wd.sh` runs a command under a memory and wall-clock cap. `zb.sh` and `zt.sh` are the builders' build and test wrappers. `gates.sh` is the fmt/paths/tiger/owner-tasks/workspace gate sequence.
