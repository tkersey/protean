Estimate: 6 h from 13:37:57 PST, due 21:40 PST; revised to 22:40 PST at 14:52 (pending-cell obligations added). Actual: 13:37:57 to 16:36 PST (2 h 58 min), stopped by the coordinator at 16:27 on the owner's request before the work was complete.

# S6C handoff: L3, L6 and L9 law matrices (PR #80 successor 6)

## Branch
Worktree succ6/x, branch closeout/p80-s6c, head **6e9d8df9**. Not pushed. The branch lives in /Users/tk/workspace/tk/protean/.git. The tree is clean apart from untracked zig-out dirs.

Base: S6V's canonical line 4b5bd177. Runtime product code is identical to 6ae95169 and to the toggle tree 801ef60a; `git diff 801ef60a HEAD -- runtime` is empty.

My commits, oldest first:

| commit | subject | state |
|---|---|---|
| 1a770b0b | Check that no refusal escapes the pump at any armed call site of a root, residual, work or boot turn | green (r7) |
| 44f3ccb9 | Check that a failed refusal commit fences only while a resident survives or a settlement is uncommitted | green (r7) |
| b523b149 | Fail an L6 reach of a refusal site the cells do not drive (S6V's arm; identical text is in S6V's c651e368, so expect a trivial conflict) | - |
| 63ba352f | L3 plus T-B15 pair_change | green (r7-tasks) |
| a5e1f121 | owner refusal of an uncertified publication (fourth L9 class) | green (r7) |
| a7f247ed | refused first turn settles exactly its deterministic refusals | green; its assertion is to change, see "First-turn cell" |
| 9ebc398c | controller root and residual advance refusal | **RED**: 10 cells fail in r7-ws; the message says so |
| 7b9c7594 | fence of residual, boot and cancelling work refusals | **RED**: 3 cells fail in r7-ws; the message says so |
| 37157e59 | refused runtime read at root, work and residual suspend | green (r7-tasks, r7-cert, r7-ws) |
| 9bc9128a | refused snapshot at a root's return home | **RED**: 5 cells FaultNotReached in r8-tasks |
| 2a701d34 | refused observation or runtime read at a guard | built (b13); the run did not finish |
| 4e068322 | fixup! for 9ebc398c | UNVERIFIED: not built or run |
| fd1cfe6e | fixup! for 7b9c7594 | UNVERIFIED: not built or run |
| 6e9d8df9 | fixup! for 9bc9128a | UNVERIFIED: not built or run |

I rewrote the messages of 9ebc398c onward at 16:30 (filter-branch, message only, tree unchanged). The old hashes were f10535cc, 14383bce, f889da4f, 5f77022a, 1b310e31, 7bb25740, 59a0dde5 and 018ad1a8.

Gates at 1b310e31 (same tree as 2a701d34):
- zig fmt --check: pass.
- check_added_lines edabbcf1..HEAD: rc 0.
- tiger-style edabbcf1..HEAD: 8 diagnostics. By git blame every one is in S6V's f4105597 or 4b5bd177, none in mine; reported to S6V.
- The controls ("root cut refusal", "native_certification.", "WORK-C07", "transient refusal fails to record") were **not run** at any head of mine.

## L6 "no refusal escapes the pump"
Each cell is one site × one subject × 5 faults (InvalidInput, Capacity, OutOfMemory, Busy, RegistryFull).

Tests:
- native-owner-tasks "root cut refusal: L6 no refusal escapes the pump: root, first-turn and serve cells"
- native-owner-tasks "native_certification. L6 no refusal escapes the pump: work and work-start cells"
- workspace-general "WORK-C07 L6 no refusal escapes the pump: residual, boot, controller root and guard cells"

| subject | sites with cells | cells | at head | e807b (eed50807) |
|---|---|---|---|---|
| root (native, parked) | adopt pump publish retain copy runtime | 30 | pass (r7-tasks) | adopt/pump/retain/copy fail (20); publish passes; runtime not ported |
| root rehome | snapshot | 5 | FAIL at 9bc9128a (r8-tasks FaultNotReached). Fixup 6e9d8df9 reaches it through witness.convertUndeclared, the path that "an undeclared core-only root ..." uses (native_tasks.zig:12825-12858): unverified | not ported |
| first turn | publish | 5 | pass (r7-tasks) | passes; its catcher is toggle R17-1 (not run) |
| serve | pump | 5 | pass | 5 fail |
| work | advance adopt pump publish retain copy runtime | 35 | pass (r7-cert) | advance/adopt/pump fail; the retain cell panics GuestCutUnavailable (e2-run-tasks.log:1389) |
| work start | publish | 5 | pass | not falsified |
| boot | publish | 5 | pass (r7-ws) | e2-run-ws |
| residual | adopt pump publish retain copy runtime | 30 | pass (r7-ws) | adopt/pump/retain/copy fail (20) |
| residual | advance | 5 | FAIL (r7-ws, r8-ws: CellNotReached). Fixup 4e068322 forces one pump of a runnable residual (s6cAdvanceOnce): unverified | - |
| controller root (ws, selected origin) | advance | 5 | FAIL (r7-ws, r8-ws: MissingRefusalRecord). Fixup 4e068322: unverified | - |
| guard | observe runtime | 10 | not verified. r8-ws was killed at the stop while on the second fault; no guard failure had been printed, which proves nothing. | - |

Totals:
- 140 cells built.
- 115 verified passing at head.
- 15 failing at their commits, with unverified fixups.
- 10 unrun.

Falsification of the new-site cells: the tg-sites toggle build (patches/sites.json and patches/tg-sites.diff; every new refusal arm made to `return error.S6cEscaped`) built at 1b310e31. Its tasks run finished (logs/tg-sites-tasks.log, 430 s):
- All 5 root runtime cells and all 5 work runtime cells fail with S6cEscaped, so they catch it.
- The only other failures are the 5 rehome cells, which fail FaultNotReached at head too; they are not catchers.
- The ws run (residual runtime, guard runtime/observe) did not run.

Unreachable site × subject entries, and the FaultNotReached arms still in place:
- **take**, every subject: no non-OOM take failure is reachable [derived by S6V, not run].
  - resident.zig:402-408 and :1207 refuse only on a fence.
  - Only core residents arm (driver.zig:1507-1527).
  - `.diverged` is lockstep-only (execution.zig:256-261).
  - Resident.certify (resident.zig:1513) has no caller.
  - seal's encode is exactly sized (horos wire.zig:88-106, projection.zig:933-940).
  - Lease/entry errors are host faults (driver.zig:1323-1327).
- **capsule**, every subject: reads after publication or realization fail by design (request_stage.zig:98-104, workspace_execution.zig:96-103, workspace_realization.zig:1316 → Root.parkCapsule → failed, driver.zig:2275-2278). Covered by F6's "a read that fails after a publication leaves the handed key with that publication".
- **observe**, every subject except guard: the only product caller is workspace_guards.zig:874. driver.zig:3138 and :3313 are the driver's own seam tests.
- **snapshot**:
  - Every subject except root: only Root.rehome and Root.rebase call it (driver.zig:2329-2354).
  - The controller root: it is selected origin with home core (driver.zig:2402-2406) and never settles (driver.zig:2148-2155).
  - Open question (not verified): Root.parkCapsule and Root.realize turn a rebase snapshot refusal into error.InvalidState (driver.zig:2273, :2289). These are realization requests, not the pump.
- **runtime** at first turn, work start and boot: those turns publish only (admission.zig:85-110, workspace_start.zig:560-612, controller_succession.zig:460-487). Post-publication runtime reads (workspace_execution.zig:105, workspace_realization.zig:1317) fail by design.
- **First turn, work start and boot** × pump, advance, adopt, retain, copy and snapshot: publish only. Roots.start gives program origin (driver.zig:1970-1985). Drive `.requested` settles and publishes (driver.zig:2144-2152). Settle returns early at home (driver.zig:2329-2333).
- **Native root × advance**: program-origin roots never call hand (driver.zig:2148-2152). The selected-origin case is the ws controller-root cell.
- **Serve and controller root × the root's other sites**: the same Root.drive code as the native root row. Not separately run.
- FaultNotReached arms still in place:
  - s6cRootReach (native_tasks) and s6cResidualReach (workspace_programs): `.snapshot, .observe, .capsule, .take => return error.FaultNotReached`.
  - snapshot and observe are reached by the separate cells s6cL6Rehome and s6cGuardCell, not through these drivers.
  - capsule and take are unreachable for the reasons above.
  - This corrects my interim message, which said only capsule and take remained.

Pending L6 obligations (not built):
- guard × advance, pump, retain, copy and publish (workspace_guards.zig:810-816, :835, :839, :889): 25 cells. Only "refused guard cut" (InvalidInput at publish) covers any of them today.
- F6's two rows: "post-publication read failing while handed" (F6's own test covers it) and "takeRecord OOM retry" (S6V's f4105597 tests). I did not add rows for them.

## L9 "the fence matrix"
Classes: kosmos_transient, kosmos_deterministic, owner_certified, and owner_uncertified (direct realization, `fixture.launch.selection = .direct`).

| test | cells | at head | e807b |
|---|---|---|---|
| native_tasks "root cut refusal: L9 the fence matrix: root and admission cells" | 28 root (4 classes × record/teardown × cancelling × slot/fresh key, minus uncertified×slot) + 6 admission | pass (r7-tasks, 105 s) | root 8 teardown cells FaultNotReached; admission 5 TestExpectedEqual |
| native_certification "L9 the fence matrix: adaptive root cells and T-N1" | 18 (3 classes × record/teardown/none × cancelling) | pass (r7-cert, 72 s) | 12 fail (e4-run.log). The T-N1 cell passes on e807b, so its catcher has to be toggle N-1 (not run). |
| workspace "L9 the fence matrix: work, residual and boot cells" | 24 work (sliced/one_call × cancelling × 3 classes × record/teardown) + 12 residual + 6 boot | FAIL: 39 pass, 3 fail (r7-ws, 684 s) | work 7 failures (e2-run-ws.log) |

The 3 failing ws cells are work sliced × cancelling × teardown, for kosmos_transient, kosmos_deterministic and owner_uncertified. fired()==0: the cancel tore the resident down before any refusal. Fixup fd1cfe6e parks the resident before the cancel (unverified).

Unreachable or pending:
- adaptive × owner_uncertified: unreachable. pairOf returns null for executor .direct (driver.zig:1510-1512), so arm never arms (:1525).
- residual and boot × owner_uncertified: not built. The reconstruction harness realizes controllers in core; whether a direct controller executor is reachable there is not verified.
- Adaptive L9 work cells (18): unresolved. The coordinator accepted the sketch below.

Adaptive L9 work-cell sketch (not built; no time estimate here has been run):
- Fixture: Owned (native_certification.zig:4603). Call startWorkspace (:4691) once, then loop advanceListWork (:4736) + pumpWork (:3896) until `!needsPublication()` on the list-length work pair (certification.zig:172-174). N = probation = 32 work publications. Then drain(), so adaptive() sees quiescent().
- Then reuse s6cL9Adaptive's loop and s6cAdaptiveTransition (native_certification.zig:9897-9908). Advance owner.frozen by 1000*slice_charge per turn until a "certification.selection" with has_work = 1 (certification.zig:1910-1913).
- Cells: 3 classes × record/teardown/none × cancelling = 18.
- Unverified premise: each advance-turn is one certified publication of the same pair.
- Estimate, extrapolated from the L6 work block (94.5 s debug for 30 parked turns): about 1 s per advance-turn, 30-40 s per cell, about 10 min debug for the block, 1-2 min ReleaseSafe.
- warm() (native_certification.zig:731) warms only the root pair.

## L3 "a dropped capture is reported exactly once" (with T-B15)
- One test, native_tasks "root cut refusal: L3 a dropped capture is reported exactly once", with 7 cases: continuing, slot_key, slot_report, fresh, capacity, restart and pair_change (T-B15).
- At head: pass (r7-tasks, 47 s).
- e807b (e4-run.log): slot_key TestExpectedEqual, pair_change TestUnexpectedResult. The other 5 pass there; their catchers are toggles l3-arm and t-b15 (not run).

## First-turn cell
D6:377 and D6:1276 require class and reason at the request. S6V's fix is 85d064ac on closeout/p80-s6 ("Give a refused first turn's request its recorded class and reason, and split long functions for TigerStyle (WIP: unbuilt ...)"), with tests in c651e368. Both are unbuilt.

At that fix my L6 first-turn cell (native_tasks s6cL6FirstTurn, commit a7f247ed) has to assert:
- expectError(error.PublicationRefused, …);
- scheduling.cut_refusal.@"error" == the fault name;
- the class.

Use S6V's helper fair.expectFirstRefusal (native_tasks:15607 on their line). My scratch patch is patches/first-turn-request-form.py, run as `python3 patches/first-turn-request-form.py <worktree>`.

The new assertion already fails at 4b5bd177: my passing cell asserts the bare error there (r6/r7-tasks), and S6V's tog6e-tasks-{1,2}.log shows the same. The change is pending; nothing was applied. S6V reports that c651e368 already strengthens my L6 first-turn cell and work-start cell on their line. After rebasing onto it, keep their version and check that it asserts the class.

## Times
Debug, logs in succ6/s6c/logs:

| block | time | log |
|---|---|---|
| L6 root/first/serve | 325 s | r7-tasks; without rehome |
| L6 work | 105 s | r7-cert |
| L6 ws | 151 s | r7-ws |
| L9 root/admission | 105 s | r7-tasks |
| L9 adaptive | 72 s | r7-cert |
| L9 ws | 684 s | r7-ws |
| L3 | 47 s | r7-tasks |

ReleaseSafe:
- Only the native-owner-tasks build completed: 471 s wall, 8.4 GB peak (rs-tasks-build.log.wd).
- No ReleaseSafe test ran; safe.sh was killed at the stop. Not measured.

Every block is over 60 s. The owner-task and workspace suites run locally only and no CI lane runs them (CI.md:777-790).

## Toggles
Specs and applied diffs are in succ6/s6c/patches. Scripts are in succ6/s6c: tg.sh, tg.py, tg-all.sh, tg-sites.sh, zb.sh, zt.sh, safe.sh.

| toggle | status |
|---|---|
| r15-2 | build failed: the tgwt worktree lacked `.protean-native`, since fixed with a symlink. Not run. |
| r17-1 | built (tg-r17-1-build, 104 s); run killed in the queue |
| fence-decided, b4-errdefer, n-1, togl1s, l3-arm, t-b15 | not run |
| sites | built. Tasks run done: root and work runtime 10/10 caught. ws run not run. |

No toggle has a recorded failing run, so D6-design.md is unedited.

## Open items, next step and command
Set `S=/Users/tk/.claude/jobs/dcc298b9/tmp/closeout/p80/succ6` first.

1. Verify the three fixups. Run:
   `ZW=$S/x $S/s6c/zb.sh b15 build-native-owner-tasks-check build-workspace-general-check --prefix zig-out-s6c --summary failures`
   Then:
   - `$S/s6c/zt.sh r10-tasks $S/x/zig-out-s6c/verification/native-owner-tasks "L6 no refusal escapes the pump: root"`
   - `$S/s6c/zt.sh r10-ws $S/x/zig-out-s6c/verification/workspace-general "L6 no refusal escapes the pump" "L9 the fence matrix"`
   Once green, run `GIT_SEQUENCE_EDITOR=true git rebase -i --autosquash 4b5bd177` in x.
2. Rebase onto S6V's c651e368 (85d064ac): resolve the b523b149 arm conflict and apply the first-turn assertion.
3. Toggles: recreate the trees with `git -C $S/x worktree add --detach $S/s6c/tgwt <head>`, then symlink zig-pkg and .protean-native from x.
   - Run `$S/s6c/tg-all.sh` for all 8 toggles; r15-2 needs its rerun.
   - Run tg-sites.sh with tgwt2 at the final head.
4. ReleaseSafe and controls: `$S/s6c/safe.sh` at the final head. It builds both suites, times each matrix and runs the controls.
5. Pending cells: guard × advance/pump/retain/copy/publish; residual/boot × owner_uncertified; the adaptive L9 work cells (sketch above); rows for F6's two cells.
6. D6 catcher/status columns: edit only after a toggle run records a failure, and tell S6B first.

## Cleanup done
- Removed zig-out dirs in x, tgwt, tgwt2 and e807b, and s6c/cache-e807.
- Left e807b's working-tree port in place, because F6 also saved a patch of that tree (impl/patches/e807b.patch). My copy is patches/e807b-port.diff. To clean it: `git -C $S/e807b checkout -- .`.
- Removed the tgwt and tgwt2 worktrees; their trees had no diff left after the reverts.
- Killed only my own PIDs.
