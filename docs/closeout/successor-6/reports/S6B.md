Estimate: root commit due 20:45 PST (revised at 16:15; earlier due 21:45), rebase 21:30, S6B.md 22:30. Stopped on coordinator order at 16:28 PST (owner: "How can we come to a stop sooner without losing work?"). Actual end: see the last line.

# S6B handoff: root, residual and work cut order (T-m6 root piece), state at stop

Everything below is in succ6/w, branch closeout/p80-s6b (repository /Users/tk/workspace/tk/protean/.git). Nothing is pushed. Logs are in succ6/s6b/logs unless a path is given; "[x]" means s6b/logs/x.log. Anything I did not run is labelled "not verified".

## Head and commits (all signed: `git cat-file -p <c> | grep -c gpgsig` = 1 each)
| commit | subject | shortstat |
|---|---|---|
| 51b4635c (HEAD) | WIP: T-m6 root, residual and work floor cells with temporary S6BDIAG prints (5 of 15 tasks cells pass at d3; fixes since d3 unbuilt; ws cells not run) | 3 files, +645/-1 |
| de365e2b | WIP: order cuts by capsule revision, stamp refusals forward only, floor restarted lifetimes and publish root cut changes (compiles at d3; T-m6 cells not passing yet; gates not run) | 16 files, +589/-105 |
| 198035e4 | Pin Kosmos edf21cdb for the restore revision floor and the resident revision | 2 files, +14/-14 |
| 364e26d4 | Publish each succession cut change in a cut event and refuse a succession row whose cut the walk did not see published (earlier; verified, see "Earlier pieces") | |
Base of my branch: b1546a24. The working tree is clean after 51b4635c, apart from the untracked .protean-native and zig-pkg, which must never be committed.

## What is verified at the stop
- Build: d3-build (tasks + ws, debug) exit 0, wall 98 s [status line "2026-12-08T16:15:04 w d3-build exit 0"; d3-build.log]. This is de365e2b's product code plus the test state at 16:13 (before the post-d3 test edits).
  - d2-build failed first with "driver.Roots.startFloored is not a declared outward executor call" [d2-build.log]. Fixed by the two roots_outward entries (executor.zig:114, :116).
- T-m6 tasks cells on the d3 binary, run one at a time with ZT_LIGHT=1 (each 2-21 s) [t3l.out, t3l-1..15.log]:

| # | cell | d3 result | cause (log) | fixed after d3 (unbuilt) |
|---|---|---|---|---|
| 1 | root a root bare lift with unchanged premises and an unfenced pair is rejected | PASS | | |
| 2 | root a forged clear with the refused turn still present is rejected | PASS | | |
| 3 | root a forged reopen reset with no progress is rejected | PASS | | |
| 4 | root a fenced restart keeps the lifted cut and its at | FAIL at native_tasks.zig:15437 (restarted.cut != lifted) [t3l-4] | unknown | S6BDIAG4 print added |
| 5, 6, 7 | deny keeps the cut / Cancel abandons after a deny / premise change after a deny lifts | FAIL: s6bDeniedRoot UndeniedRoot [t3l-5..7] | the fixture's program is pure (Result u32, no request), so gateRoot's `inspect` (root_execution.zig:117-120) is never true and no hold or deny happens | fixture now stages a request (certification.request_stage.save, as native_certification "a rolled back stage deletion keeps another owner's root held") |
| 8, 9, 10, 11, 13 | seq 2, (c), seq 1, (a), (F,R] | FAIL: OperationConflict in resumeTask [t3l-8..11, 13] | the shared resumeParked reuses the op id "resume-realization" | s6bResume with op id "t-m6-resume-{revision}"; deadlines zeroed before each pump |
| 12 | (a′) deny floors the next lifetime | FAIL: UndeniedRoot [t3l-12] | as 5-7 | as 5-7 |
| 14 | sizes: an unset at or floor costs one byte | PASS | | added `expectEqual(206, base)` (CutRecord with at, pair and class null), not built |
| 15 | native_certification. T-m6 a fenced work's restart floors its first new capsule | FAIL: TurnNotSettled at native_certification.zig:9654 [t3l-15] | 64 pumps without the turn ending | loop now stops at the first new capsule; S6BDIAGW print per round |

- Not run at all: the ws cells (T-m6 residual export/import with progress, T-m6 held residual floors, the succession T-m6 regression); toggles A and B; the fc2 falsification at 364e26d4; controls; tiger-style; check_added_lines. Their chains were queued and I killed them at the stop.

## Post-d3 test edits (in 51b4635c, unbuilt)
- s6bResume (unique op id), s6bSuspended zeroes runnable deadlines, s6bOwner uses an 8x law image (`initImageWithLength(8 * law_image_length)`). The 1024-step program reaches its publication within about one pump from a mid-turn capsule, as settleRefusal's publish refusals show, so three suspends in a row would end the turn.
- (F, R] uses 2 pumps before its refused park instead of 4.
- s6bDeniedRoot rebuilt on a staged request: the refusal (Busy at publish, once), then `request_stage.save(.., .{ .revision = 0, .control = @splat(23), .control_revision = 1 }, roots.source(), .{ .checkpoint = "held checkpoint", .outcome = "held request", .certified = .{ .pair = zeroes, .attempt = null } }, null)`, then pump until blocker == .denied. s6b_inherited_pair and the exposure/fence setup are gone. Unverified that this denies a mid-turn legacy root: if it does not, the coordinator allowed the residual hold for the deny-shaped cells (say so here when used).
- TEMPORARY prints, to be removed before the final commit: `grep -n S6BDIAG test/protean/native_tasks.zig test/protean/native_certification.zig` (S6BDIAG4, S6BDIAGD, S6BDIAGS, S6BDIAGB, S6BDIAGA, S6BDIAGW). They print rows and steps for the cells that failed with no detail. Several lines are over 100 columns.

## Exact next steps (in order; commands from succ6/s6b)
1. Build the tasks binary: `./zb.sh w d4-build build-native-owner-tasks-check --prefix $PWD/out-w6 --summary failures`.
2. Run the cells one at a time: `sh ./t4l-chain.sh` (reads t4l-names.txt and writes logs/t4l.out). Read the S6BDIAG lines in logs/t4l-<n>.log and fix the remaining failures.
   - Cell 4: if S6BDIAG4 shows exec+1 or cut null, the restarted turn ended or the restart came through restartRoot (root_execution.zig:484, retryRoot→release can progress the lifted cut to null). Then build the cell on s6bOwner (the longer program) so the restart is the open-time restartFenced (lifecycle.zig:327).
3. Build ws and run `./zt.sh w t5-ws $PWD/out-w6/verification/workspace-general "T-m6"` (needs a ws build: add build-workspace-general-check to step 1).
4. Falsify: `sh ./fc2-chain.sh` (s6b/f = 364e26d4 plus the first 7 root cells and the residual export/import cell; patch saved as patches/f-364e26d4-falsification-tests.patch). Expected: root cells 1-3 and 4 fail at 364e26d4 (restartRetained writes cut = null); the residual export/import cell answers reachability question 1.
5. Toggles: `sh ./togab-chain.sh`. It applies tog-rules.py (A1 unconditional stamp, A2 lift checked against the latest pending capsule, A3 revision_now = 0), then tog-floor.py (B1 `floor * 0` in startPrepared, B2 the residual reject writes no floor, B3 `follows` = any different outer revision). It builds out-tA and out-tB in w and restores the three files after each build (backups in s6b/bak-tog). Expected failures: A: seq 2 (A1), seq 1 (A2), (F,R] (A3). B: (a), (a′), (F,R], seq 1, the work cell (B1); the residual hold cell (B2); (c) and seq 2 (B3). Do not edit w while it runs.
6. Remove the S6BDIAG prints. Run zig fmt, `bash tools/tiger-style.sh b1546a24 HEAD`, `bash tools/check_added_lines.sh b1546a24 HEAD`. Then the controls: `sh ./fin4-chain.sh` (fin3's filters plus T-m6, residual, succession and the root restart/fence families).
7. deleted-tests.md (succ6/impl/logs/deleted-tests.md): one entry per root test whose pinned revision or event count changes in fin4. The only reason allowed is the added root `cut` publication event (root refusals now persist the task: turn_verdict.zig `commit`, `persists = turn != .work`). Candidates by reading, not verified: native_tasks.zig:13821 (`parked.value.revision + 1 == blocked.value.revision`) and :14347 (`blocked.revision + 1 == task.revision`).
8. Squash the two WIP commits into the root commit(s), then rebase (plan below).

## Rebase plan
- Rebase closeout/p80-s6b (198035e4..HEAD, plus 364e26d4 and my earlier commits) onto 44f3ccb9 (the coordinator's integration base). Then tell S6C (x, closeout/p80-s6c, at 1b310e31 when last read; its HEAD was 59a0dde5 at 16:13) and F6/S6V (ada1b18f5fff905b2) the new base. F6 waits for my "go".
- Expected conflicts:
  - driver.zig with F6's `call` routing. My hunk applied cleanly to x 59a0dde5: s6b/driver-hunk-on-x.diff (+56/-7; new-file lines 732-741, 748, 752, 836-840, 1131-1139, 1141, 1153, 1161, 1177, 2003-2012, 2016, 2032-2043, 2050-2051, 2058).
  - tools/check_kosmos_calls.sh needs the outerRevision entry: s6b/kc-exemption.patch. Evidence on x 59a0dde5 [kc-demo2.log]: rc=1 without the entry, rc=0 with it, rc=1 with a scratch raw Driver.scratchRevision.
  - turn_verdict.zig `abandon`: F6 adds runtime_capsule/runtime_dependencies clears in .work next to my `row.floor = null;`. Keep both. Don't touch workspace_control_validation.zig:264-276 (F6 owns abandonKeeps).
  - F6 also adds refusalJson / refuseRequest in turn_verdict.zig (no overlap with applyRefusal).

## Design changes (ruled by the coordinator; design changes, not deviations)
- (a) A deny and a fenced restart keep the cut. A cut becomes null only at turn end or abandon, through a lift, or when a lifted class-null cut is dropped by progress. Code: lifecycle.zig:434-470 restartRetained writes `.cut = row.cut`; root_execution.zig:514-531 rejectRoot keeps the cut and writes the floor.
- (b) `CutRecord.at: ?CutAt`, `CutAt{capsule: ?Reference, revision: u64}` (state.zig:255-257). Order `follows`/`later` (turn_verdict.zig:112, :662): same provenance and artifact, outer strictly greater, guest greater or equal; with a null capsule on the earlier stamp, compare revisions only. Progress (reopens reset, a lifted cut dropped) needs `active.advanced` and a strictly later capsule, and sets `at` to it (progressedAt :703, progressTurn :863).
- Forward-only stamp, one shared `stamp` (:678) and `stampTurn` (:690). A refusal stamps {pending capsule, outer} or {null, driver outerRevision()} (:1038, through Kosmos Host.residentRevision, not runtimeBinding). A reopen with nothing pending leaves `at`. `at := now` only when now is later than or equal to `at`. A null `at` appears only on succession cuts.
- Walk checks: stampAdmitted (:763), progressAdmitted (:779), cutAdmitted (:794: bases last, progressed(last) when after.at is later, and null for a lifted class-null last), cutCarried (:827) for final rows, residualCarried (:849). anchored (:743): the capsule's outer equals at.revision; root needs the same execution and custody, residual and work the exact provenance.
- Floors: `floor: ?u64 = null` on RootOperation (state.zig:264), ControllerResidual (:351) and Work (workspace_state.zig:334). Written where pending is dropped mid-turn: the dropped capsule's outer + 1 (floorOf, turn_verdict.zig:722). Write sites: lifecycle.zig:442 (restartRetained), root_execution.zig:529 (deny), controller_residuals.zig:1044 (reject/hold), workspace_execution.zig:291, :1487, :1717, :1774. The outer suspend and turn end write null. Every checkpoint start passes it to Kosmos (lifecycle.zig:404, :462; controller_residuals.zig:662-663, :738; workspace_execution.zig:292, :390). The walk never reads it.
- Kosmos re-pin to edf21cdb (198035e4). The lock values were computed by the method that reproduces the old pin's values: gitTree 9628aa02791eb0955b38df4120c1ec8e07ff44ab; zigHash kosmos-10.0.0-vcJNB8aNdgD4wcl_auZw5eq2ZaUJru4CMrEkmUIIRYv-; archive sha256 3e1d7586…5b9e11, 2063141 bytes.
- Floored variants (coordinator: list as a cleanup candidate; after final integration they could collapse into one signature with the floor parameter once every caller is known; do not do it now): Driver.openFloored (driver.zig:729), Driver.startFloored (:1098), Roots.startFloored (:1956), Roots.startSelectedFloored (:1985). The old names delegate with 0. Driver.outerRevision is at :825. executor.zig roots_outward has the two new entries.
- cancelRoot abandons whenever the plan says `.abandons` (turn_verdict.zig:1320; owner: "Cancel abandons a refused turn").
- Root publication: every root cut change goes through putRoot (:558) → publishCut (:589), a `cut` event with SubjectPublication.root; lifts go through liftTask (:534). Root refusals persist the task.
- Residual change: suspend progress through progressTurn; the final residual check is residualCarried (workspace_replay.zig:575). Root final rows use cutCarried (:553); the root walk is rootCut (:363).
- Unreachable cells and their substitutes (accepted): "a blocked root stays blocked through a fenced restart" cannot occur, because the fence voids the cut first and every fenced restart is preceded by a published lift. The substitute is cell 4 (a fenced restart keeps the lifted cut and its `at`; falsifier 364e26d4). Honest sequence 2 is built through an unpublished drop (restart). The coordinator allowed the residual hold for the deny-shaped cells if a root deny fixture takes too long.
- Size pin (cell 14, passes at d3 without the 206 pin): an unset `at` or floor is 1 byte; `at` = {capsule, revision} costs +49 over null; {null, revision} costs +9; a set floor costs +8. By reading the codec (src/contracts.zig:215-275: fixed-width ints, u32 enums, 1-byte optional tags), CutRecord with at, pair and class null is 206 bytes, so 255 with a full `at` and 215 with {null, revision}. The 206 pin is in 51b4635c, not built.

## Residual reachability answers
1. Export after a residual suspend's progress, then import. At 364e26d4 the residual suspend changes the cut without publishing it when the turn advanced (controller_residuals.zig:630 @364e26d4: `if (active.advanced) turn_verdict.progress(&saved.value.cut);`). finalRecords requires the final ControllerResidual row to equal its last residual publication exactly (workspace_replay.zig:505-513 @364e26d4). Export validates the archive (checkpoint.zig:82, `.inspect`), so by reading, an export after that progress fails with InvalidArchive. Not verified by a run: the fc2 falsification of "T-m6 a residual's refusal, unpublished progress and publication export and import" at 364e26d4 was killed before it built.
2. Local validateWorkspace never runs in product code. The service method (tasks.zig:860) has callers only in test/protean. The product runs the same record-body validation only at export (checkpoint.zig:82), import (checkpoint.zig:268) and placement capture (placement_custody.zig:424), all through validateWorkspaceArchive (workspace_snapshots.zig:209-239). Namespace open/recover (namespace.zig:670) and work recovery (work_recovery.zig:593) never call it. So the false rejection could refuse an export, a placement or an import, but it cannot block the namespace's own recovery.

## Pending D6 §6 edits (not applied; D6-design.md last changed 13:36)
- Run `D6=succ6/D6-design.md ROOTHASH=<root commit> uv run --no-project --isolated python s6b/d6-patch.py` after replacing ROOTSTATUS in it with the root toggle result. It rewrites the m-6 succession row, adds the "succession lift without snapshot" row, the root bare-lift row and the T-B7 correction (T-B7 does not catch the M-1 drop half: logs/togm1d-run.log).
- Add these toggle rows after the root bare-lift row. Statuses come from togab-chain. File:line are at 51b4635c; recompute at the root commit.
  - | refusal stamps move backward (A1: unconditional stamp, the rule before "forward-only") | runtime/native/tasks/turn_verdict.zig | :678 `stamp`: `const held = at orelse return now; if (contracts.eql(held, now) or try later(self, a, now, record, at)) return now; return at;` → `return now;` | `T-m6 root a refusal after dropped progress keeps the progressed at and passes the walk` | STATUS |
  - | a lift checked against the latest pending capsule (A2: the ">= latest published" rule) | turn_verdict.zig | `liftAdmitted`, after `if (!contracts.eql(after, fresh)) return error.InvalidArchive;`: reject when `after.at.revision < position(turn.pending().capsule).revision` | `T-m6 root a lift after a later-lifetime capsule above the stamp passes the walk` | STATUS |
  - | a refusal with nothing pending stamped {null, 0} (A3: option 2) | turn_verdict.zig | :1038 `const revision_now = try driver.outerRevision();` → `const revision_now: u64 = 0;` | `T-m6 root a stamp with nothing pending holds until a capsule passes its revision` | STATUS |
  - | no floor reaches Kosmos (B1) | runtime/native/driver.zig | :1142 `restoreFloored(prepared, a, state, producer, floor)` → `floor * 0` | `T-m6 root a fenced restart floors the next lifetime across a discarded driver`; `... a deny floors ...`; the (F, R] cell; `native_certification. T-m6 a fenced work's restart floors its first new capsule` | STATUS |
  - | the residual hold writes no floor (B2) | runtime/native/tasks/controller_residuals.zig | :1044 line removed | `T-m6 a held residual request floors above the turn it drops` | STATUS |
  - | any different capsule counts as later (B3: the order before ruling (b)) | turn_verdict.zig | :112 `follows`: `after.outer_revision > before.outer_revision and after.guest_revision >= before.guest_revision` → `after.outer_revision != before.outer_revision` | `T-m6 root a forged reset that names an unpublished earlier capsule is rejected`; seq 2 | STATUS |
- Add the design-change subsection drafted in s6b/draft/d6-design-changes.md. Fill ROOTHASH, RESIDUALREACH (answer 1 above), RESIDUALFALSIFY (the fc2 result) and SIZELOG.
- Coordinate the D6 turn with S6E/F6 and S6C, one agent at a time.

## Patches and scripts (all in succ6/s6b)
- patches/f-364e26d4-falsification-tests.patch: s6b/f's diff (364e26d4 plus the first 7 root cells and the residual export/import cell, made by f-tests.py). s6b/e807 is clean.
- Toggles: tog-rules.py (build A), tog-floor.py (build B, includes B3), togab-chain.sh.
- Chains: t4-chain.sh / t4l-chain.sh / t4l-names.txt (build plus single-cell runs), fc2-chain.sh (falsification), fin4-chain.sh (controls), t3-chain.sh / t3l-chain.sh (the d3 runs).
- driver-hunk.diff (w, -U0), driver-hunk-on-x.diff, kc-exemption.patch, kc-scratch/driver-only.py (applies the hunk to x's driver.zig), logs/kc-demo2.log.
- d6-patch.py, draft/d6-design-changes.md, draft/residual-reach.md, draft/d6-m6-rows.md.
- floor-wire.py (the applied floor wiring), f-tests.py, repin/ (inventory tool and downloads).
- Cleanup still to do: out-w3, out-w4, out-w5, out-f, cache-w, cache-s6b, s6b/f (after the falsification), kc-scratch, repin downloads, bak-tog.

## Queue actions today (coordinator-approved)
- 16:13: I killed my fc2 build (PIDs 34494/34497/34505 and their children) and set d3's wait-file time so it took that slot. fc2 was requeued.
- 16:24: I moved d4's wait file into fc2's position (logs/notes-queue.txt).
- 16:27: on the stop order I killed t4-chain, t3-chain and fc2-chain and their slot waiters (16213, 90348, 92968). No other PIDs.

## Earlier pieces (record drafted during the day; the heads named there are superseded by the commits above)

### from draft/S6B-body.md
## P1: step 11, the two pre-existing failures
- Commit 9f59c2a9 "Expect the adapter's allocation failure to propagate and decode the archive's added fields": +24/-24 in test/protean/adaptive_recovery.zig, test/protean/native_archive.mjs, tools/evaluation/interface_repair_trace.mjs and tools/evaluation/workspace.mjs.
- adaptive_recovery "adaptive cancellation retries the same capture after output allocation fails": FAIL before the change [logs/p1-adaptive-run.log], PASS after [logs/p1-adaptive-run2.log]. The expectation change is recorded in impl/logs/deleted-tests.md:11.
- check-recurrence-driver (native_archive.mjs certification fields): exit 1 before [logs/p1-recurrence-before.log], exit 0 after [status line p1-recurrence-after4, 308 s].
- These are existing tests repaired, not new falsifiers, so the e807 rule does not apply.
- Lane coverage: no CI lane runs either check.
  - check-native-owner-adaptive builds from build_protean.zig:1429-1466 (nativeOwner) and is reached only through native_checks (:785-786).
  - check-recurrence-driver is build_protean.zig:1226-1237.
  - tools/native/qualify.mjs:150 and :192-193 select other steps.
  - I added no lane, per the brief.

## P3: step 10
- Commit 70f9e3b8 "Read only diff headers as file headers and describe refusals at any call of an open attempt": +54/-33. It covers tools/check_added_lines.sh (R1-7: `+++ `/`--- ` lines are headers only after `diff --git`) and docs/native-single-binary.md:754-782 rewritten to D6 §3.
- The R1-7 case in tools/test-check-added-lines.sh (pinned failing by F6 in fe351b94): PASS on head [logs/p3-checker-test.log]; FAIL on e807, "check_added_lines.sh read an added line as a file header" [logs/p3-checker-test-e807.log].

## P2: step 4 remainder (F-2, F-3, R23/R24)
- Commits:
  - f1b706c8 "Take a producer's family from its root, bound the family cache and acquire a selected controller runtime once": +135/-23 in types.zig, workspace_realization.zig and workspace_programs.zig.
  - f4ac57f7 "Wrap two test lines longer than 100 columns": +6/-3.
- T-F3 "root family checks stay within the runtime bound and still classify a new root": FAIL on e807 [logs/p2-ws-run-e807.log, p2-ws-run2-e807.log]; PASS on head [logs/p2-ws-run3.log, s8d-ws.log].
- T-F3 "a root classified again after the family cache clears keeps its family":
  - FAIL on the head before the product change [logs/p2-ws-run.log, p2-ws-run2.log]; PASS after [logs/p2-ws-run3.log, s8d-ws.log].
  - It cannot compile on e807: RuntimeCaches.rememberFamily is missing.
- T-B13 "a realization whose discard fails twice still decides and leaves no host behind":
  - FAIL before the fixes [logs/p2-ws-run.log, p2-ws-run2.log]; PASS on head [logs/p5b-ws-run.log, s8d-ws.log].
  - It cannot compile on e807: evaluator.teardownFaults and Roots.reaper are missing.
- Control "workspace commands reuse worker runtime validation across realization, start and rollback": PASS [logs/p2-ws-run3.log, s8d-ws.log].
- workspace-runtime "runtime selection preserves guest cuts and retained artifacts across archive import": FAIL on e807 as well [logs/base-rt-run.log], so it was pre-existing and not mine. F6 fixed it in 997505b2. The other 20 tests in that file PASS [logs/p2-rt-all.log].

## P5 and step 8: tests and validators
Each test has its head result and its e807 result.
- "seam": F6's 916ee7e8 Kosmos call counter, hand-applied to e807 as an uncommitted scratch change (git apply --3way conflicted). The patch is s6b/e807-seam-scratch.patch.
- "sites": scratch .retain/.copy refusal sites I added to e807's driver (retainCapsule; openAttempt between take and adopt).
- Every e807 change is reverted at the end.

### 4230d773: root refusal batch A and T-B13 (+230)
- "root cut refusal: a fence after a failed settle records no refusal and parks the key" (T-B1): head PASS [p5b-run, s8d-tasks]; e807 FAIL, panic "attempt to use null value" at s6bExpectParked [p5b-run-e807-1].
- "...a requested root's transient publication refusal parks without advancing" (T-B2a): head PASS. e807 without the seam PASS [p5b-run-e807-2]; e807 with the seam FAIL, "Field retain_capsule incorrect. expected 0, found 1" [e8c-tb2a]. The N-2 toggle (copyAttempt before endActive in applyRefusal) FAIL, copy_record 0→1 [tog-n2-root].
- "...a requested root's transient refusal retries from checkpoint on restart" (T-B2b): head PASS. e807 without the seam PASS [p5b-run-e807-3]; with the seam FAIL [e8c-tb2b].
- "...seventeen subjects refused transiently each back off" (L11): head PASS; e807 FAIL [p5b-run-e807-4].
- "...transient waits are 100 then 200 ms, block at the third, reset on reopen" (T-B22): head PASS; e807 PASS [p5b-run-e807-5]. A regression guard; L11 is the B-22 falsifier (accepted by the coordinator).
- "...a resumed root's slot-key drop then transient refusal keeps its evidence" (T-N2 (a)): head PASS; e807 FAIL [p5b-run-e807-6].
- T-B13 realization half: see P2.

### from draft/S6B-rest2.md
### 0a1c1746: validators recompute with the record's executable (L14/B-6 option (a)), residual cut checks (+268/-36)
- "B-6 a first refusal under a premise digest the validator does not recompute is rejected": head PASS [s8j-ws, s8l-ws]; e807 FAIL [e8c-b6]; validator toggle (refusal() trusts after.premises) FAIL [tog-b6].
- "T-B19 a bare lift is admitted only when its pair is fenced or its premises changed": head PASS [s8i-ws, s8l-ws, s8o-ws]; cannot compile on e807 (CutRecord.executable missing).
- "L14 a lift written before an import validates on the importing binary": e807 PASS [e8c-l14], so on e807 it is a regression guard; head FAIL before 24b8ee2a [s8d-ws], PASS after [s8i-ws, s8l-ws, s8o-ws]; toggle (liftAdmitted recomputes with parent.runtime_identity) FAIL [tog-l14].

### 9d514d7c: exact abandon shapes (+155/-10)
- "root cut refusal: an abandon whose final row keeps the refused cut fails validation": head PASS [s8j-tasks, s8l-tasks]; e807 FAIL [e8c-root]; toggle (workspace_replay's validateAbandonedRoot call disabled) FAIL [tog-root].
- "T-N3 an outer-and-cut-cleared cancel on a row the verdict blocks is rejected": head PASS [s8j-ws, s8l-ws]; e807 FAIL [e8c-tn3].
- Root abandon check: RootHistory.abandoned gates a final-row check (controller_state.zig validateAbandonedRoot, called from workspace_replay.zig); see "Decisions".

### fe930a55: succession cut check (+17)
- validateSuccessionCut checks class, counts and the reopen limit of the final succession row only. No new test: T-m6 (a per-transition succession check) needs the succession's intermediate rows, which the archive does not carry (a format change; see "Not done").

### 54a2b563: a cut-less cancel abandon (+15/-6)
- When the before row has no cut, `abandoned()` (workspace_control_validation.zig:209-210 at edabbcf1) accepts, through `cancelAbandoned`, the cancel command's abandon of a turn that was refused inside that same command. Covered by "workspace commands abandon a refused work's turn at resume while its cancel is pending"; the WORK-C07 cancel and abandon controls pass [s8j-ws, s8l-ws]. Its P4 toggle is not built.

### 9b58419e: tests at a suspend's retain and copy, L1, L4, T-B7, T-B9b, T-N2 (+434)
Head results for every native_certification test: the final control run (see "Final head").
- L4 "a failed end resumes at a failed teardown without a second surrender", "... at a failed program release", "... at its private host's release": cannot compile on e807 (Driver.ending and teardown_faults are missing).
- "T-B7 a sliced work's transient refusal retries from its parked state": e807 FAIL [e8c-tb7].
- "T-B9b a failed suspend commit after a pump fences and keeps its slot": e807 PASS [e8d-tb9b], so it is a regression guard. The earlier e807 failure [e8c-tb9b] came from my e807 mirror of the test, not from e807's product code.
- "L1 a rebase moves a handed key with the root's driver": cannot compile on e807 (Driver.custodyKey and Reaper.holdsKey are missing); toggle (moveAttempt refuses a handed attempt) FAIL [tog-l1].
- "T-B9a a work suspend's retainCapsule OutOfMemory twice is a refusal": e807 with the scratch .retain site FAIL, a host error at the injected site [e8e-tb9a].
- "T-B16 a work suspend's copyRecord RegistryFull is a refusal": e807 with the scratch .copy site FAIL [e8e-tb16].
- "T-B16b a work suspend's copyRecord OutOfMemory drops the attempt": e807 FAIL [e8e-tb16b]. Under `call`, an OutOfMemory at the copy drops the attempt and the retry copies nothing, so there is no refusal; the D6 T-B16 text is corrected to say so (RegistryFull for the refusal; OutOfMemory for the drop).
- "T-N2 a sliced work's transient plan makes no Kosmos call": e807 with the seam FAIL [e8f-tn2], at a host error from the pump before the counter assertion; the counter assertion itself is shown by the N-2 toggles (copyAttempt before endActive in applyRefusal) FAIL, copy_record 0 → 1 [tog-n2-work, tog-n2-root].
- native_tasks "root cut refusal: retainCapsule OutOfMemory twice at a suspend is a refusal value" and "... copyRecord RegistryFull at a suspend keeps the slot and retries": e807 with the scratch sites FAIL [e8e-root-retain, e8e-root-copy]; head PASS [s8h-root, s8l-tasks].

### 24b8ee2a: an imported lift validated against the fences its archive carries (+23/-5; tasks.zig +4/-4)
- Cause: import validated the archive (checkpoint.zig validateImportedArchive → validateWorkspaceArchive) before the archive's fences were admitted (restoreCertification), and owner.fenced() reads the Kosmos host's committed fence set, which changes only at Namespace.stage. Reordering cannot fix it.
- Fix: Service.carried_fences holds manifest.certification.fences for the duration of validateWorkspaceArchive in validateImportedArchive; liftAdmitted (turn_verdict.zig:576-578 at edabbcf1) also accepts a lift whose stored or pending pair is among them. Validation only; no hot-path work.
- import_validation_probe's type moved to a file-level `ImportProbe` so Service stays at 70 owned lines (TigerStyle).
- Evidence: L14 FAIL before [s8d-ws], PASS after [s8i-ws, s8l-ws, s8o-ws]; "workspace commands validate an abandoned work imported onto another binary" PASS [s8i-ws, s8l-ws, s8o-ws].

### 40335859: F6's two tiger fixes (+18/-16)
- workspace_residual_validation.zig: a cut check wrapped to 100 columns; workspace_replay.zig validateCommand: the interaction-reply check moved into interactionReply (function length).

### f379df36: the residual T-B9a cell (+41)
- "T-B9a a residual suspend's retainCapsule OutOfMemory twice is a refusal" (scenario residual_retain_refused): at the residual's cancel turn, two OutOfMemory at retainCapsule must record a transient refusal with cancel = true, leave storage unfenced, keep cancellation unapplied and the blocker null, and validate. The test fails if the cell never fires.
- head PASS [s8n-ws, s8o-ws]; e807 with the scratch .retain site FAIL, a host error [e8g-ws]; toggle reverting 43d23910's cancel (`false and cancel` in retainActive) FAIL, residual.cut null after the park [tog-retain-ws].

### from draft/S6B-decisions2.md
## Decisions and departures
- What binds record.executable at write time (L14/B-6 option (a)); line numbers at edabbcf1.
  - `current()` is the only writer: `record.executable = parent.runtime_identity` (turn_verdict.zig:423).
  - Every refusal, reopen and lift writes a record built from a Scoped that `current()` returns. `scope()` calls it at :438, and `refuse` calls it at :773. So the stored executable is the runtime identity of the service that wrote the record.
  - Validators recompute premises with the record's own executable, because import rewrites the task's runtime_identity to the importer's (checkpoint.zig:465). The places are `baseOf` :148-150, used by `refusalOf` :140 and `reopenOf` :152; `liftAdmitted` :572-573; and the residual validator's `premises(..., after.executable)`.
  - There is no live transition validator. The validators run at export (checkpoint.zig:82), import (:268), placement (placement_custody.zig:424) and `validateWorkspace` (tasks.zig:860).
- Residual risk.
  - (i) Nothing ties record.executable to a binary that actually ran the archive. A forged record whose executable and premises agree with each other validates.
  - (ii) On the importer, `current()` recomputes premises with the importer's identity. A refusal written by the exporter then no longer matches, and it is lifted at the importer's next decision (a forced lift through `under`, turn_verdict.zig:102-106). That is the designed cross-binary behaviour; L14 checks that the lift validates, including against the fences the archive carries (24b8ee2a).
  - I found nothing worse.
- Root abandon check: a final-row check gated by RootHistory.abandoned (controller_state.zig:478 `validateAbandonedRoot`, called from workspace_replay.zig:501). It is not a per-transition check, because the archive keeps only the root's final row.
- Succession: `validateSuccessionCut` (succession_validation.zig:63) checks the final row only. T-m6 needs per-transition succession rows, which would be an archive format change.
- No archive format bump: no persisted type changed in my commits. `CutRecord.executable` came from F6's d81b22f5.
- Held arm in abandonedTurn: deleted (c15ebe79), with the row shape rejected at admission (144c364d); see above.
- F-3 clears the family cache at its bound instead of failing (P2).
- T-B7, T-B9b, L1, L4, T-N2 and the work T-B9a/T-B16 cells live in native_certification, which has the work fixtures, not native_tasks.
- The D6 T-B3 and T-B16 texts are corrected. T-B3: waits of 100 ms and 200 ms, then a block at the 3rd refusal. T-B16: RegistryFull is the refusal; an OutOfMemory at the copy drops the attempt (T-B16b).
- e807 falsification used scratch changes:
  - F6's 916ee7e8 counter (s6b/e807-seam-scratch.patch);
  - .retain/.copy refusal sites in e807's driver;
  - my test mirrors.
  The full scratch diff is saved as s6b/e807-scratch-final.patch, and e807 is reverted to clean eed50807.
- T-B8 was left to F6, as F6 asked. F6 landed it as "WORK-C07 a blocked automatic residual cancel records one transition and idles".
- Branch handling in succ6/w was local only: c15ebe79 and 144c364d were rebased onto F6's integrated branch (closeout/p80-s6), and closeout/p80-s6b was then fast-forwarded to edabbcf1 for the final controls.

### from draft/S6B-held.md
## Held arm (c15ebe79) and the kept-cancel row check (144c364d)
- Held arm. `abandonedTurn` and `continuePending` in workspace_guest_validation.zig validated a pump-time abandon against the stored work cut. That accepted an abandon of a pending non-cancel turn that was not in flight, if the cut held a refusal while the work's cancellation was pending.
- No product path writes that row. The four writer facts, with line numbers at f379df36, are in impl/logs/deleted-tests.md (the "(S6B, c15ebe79)" entry).
- With the arm disabled, the 29 abandon, WORK-C07, L10, T-N3, SIM and cancel workspace tests passed [tog-held-ws]. After the deletion, 33 of 33 passed [s8p-ws]. The native-tasks run on that build was stopped at 197 PASS / 0 FAIL, because the final-head run supersedes it [s8p-tasks].
- Kept-cancel archive. The validators' input is not only product writes, so a forged archive can carry the row shape. I built one at c15ebe79: a cancel command that keeps a refused turn and its cut. It was accepted: "expected error.InvalidArchive, found void" [kc1-ws].
- Fix (144c364d): `refusedUnderCancel` (workspace_guest_validation.zig) runs as the first check of the control validator's `run` (workspace_control_validation.zig:118). It rejects a work row whose cut holds a refusal while its cancellation is pending and its pending turn is not a cancel.
  - Net lines +162: +24 workspace_guest_validation.zig, +2 workspace_control_validation.zig, +136 test/protean/workspace_programs.zig.
  - Test: "workspace commands validation refuses a refused turn's cut kept under a pending cancel". PASS with the fix [kc2-new].
  - The row check is the last row of the P4 table.
- The deleted-tests entry records the arm, the reachability argument, the row check, the kc1/kc2 evidence and the test name.

### from draft/S6B-p4.md
## P4: D6 §6 re-injection table
- D6-design.md §6 (lines 1293-1365) is now a toggle table anchored at edabbcf1: 49 rows and the notes, replacing the old two-column table. Backups: s6b/D6-design.before-s6b.md (before any S6B edit) and s6b/D6-design.before-p4.md. Source: s6b/p4-final.md, built by s6b/p4-final.py.
- How it was anchored. The 44 f7f284fa rows were carried forward by s6b/reanchor2.py, matching each line by text, then by enclosing function, then by ordinal (cut_refusals.zig is turn_verdict.zig since 7f8186f3). Three rows whose code moved in d033ba90 were re-derived by hand:
  - N-2 omission: the multi-line `staged` literal, turn_verdict.zig:687.
  - N-3: the work arm of `abandon`, :333.
  - B-1: `commit` :798 and `put` :837.
- Every cited line was printed with its enclosing function at edabbcf1, and every test filter was matched against the test names at edabbcf1. Three filters are deliberate multi-test prefixes: the two T-B2 cells and the L4 cells.
- New rows (5): L14 import order, L1 handed-key move, 43d23910 residual retain cancel, 54a2b563 cut-less cancel abandon, and the 144c364d kept-cancel row check.
- Status counts. Caught rows have a run named in the row:
  - the three validator toggles at f7f284fa [tog-root, tog-b6, tog-l14];
  - N-2 park at 18195d91 [tog-n2-root, tog-n2-work];
  - L1 [tog-l1];
  - 43d23910 [tog-retain-ws];
  - L14 import order, by the head before 24b8ee2a [s8d-ws];
  - the row check, by c15ebe79 [kc1-ws].
- The remaining rows are "ready" (read only, not run). R6-1 and R17-2/B-12 still need owner input. "Not built" covers r3 m-6 (no succession transitions in the archive) and the 54a2b563 toggle.
- Planned names updated where a landed test now carries the code:
  - T-B8 is "WORK-C07 a blocked automatic residual cancel records one transition and idles".
  - T-N2 has a work cell.
  - T-B9a has work and residual cells.
  - The landed L10 covers a work, not a residual.

### from draft/S6B-gates.md
## Gates
- On 25cc48f7..144c364d (my last commit), checked by me:
  - `bash tools/tiger-style.sh` reports 0 diagnostics, both on the c15ebe79..144c364d range and on the whole range.
  - `bash tools/check_added_lines.sh` rc=0.
  - zig fmt is clean.
- On eed50807..edabbcf1, per F6's report: TigerStyle 0 diagnostics, check_added_lines rc=0, fmt clean.
- Every one of my commits went through the same three gates before it was committed. Earlier tiger diagnostics on F6's lines in files I touched were fixed by F6 (40335859, c5932765).

### from draft/S6B-tail.md
## Regressions found outside the split.md controls (not mine; F6 fixed them)
- "controller microprogress preserves park import and cancellation without a guest cut" (native_tasks):
  - PASS at e807 [mp-e807] and at 5ee8b0df [bi-5ee8b0df].
  - FAIL at 0ce507a0 [mp-0ce507a0], at 916ee7e8 [mp-916ee7e8] and on F6's head of 12:34 [mp-f6].
  - It was introduced by d033ba90 or 2af9dbd0, the two commits between those heads. 2af9dbd0 only swaps four comparisons to contracts.eql, so by reading it is d033ba90.
  - Cause: d033ba90 routes publication through `call`. A sticky allocator failure becomes a transient refusal, so pump returns .progressed instead of error.OutOfMemory.
- "executor transcripts agree across core direct and lockstep":
  - PASS at e807 [tr-e807] and at 5ee8b0df [bi-5ee8b0df].
  - Panic at 0ce507a0 [tr-0ce507a0] and at 25cc48f7 [tr-25cc48f7]: "walk root neither retires nor closes: GuestCutUnavailable".
  - It was introduced in d033ba90..0ce507a0 (four commits). I did not narrow it further; F6 found it independently.
- F6 fixed both in 18b3bef2 and 5fcfc4be (F6's report). The microprogress test is in my final controls; the transcripts test is not.
- F6 later found two more with a full owner-tasks run and fixed them in 1fbae459 and edabbcf1 (F6's report; impl/logs/s40-e807-two.log). I did not rerun those two tests.
- No split.md control covers these tests. A full native-owner-tasks and workspace-general run on the final head is F6's (s40/s41).

## P1 lane coverage and measurements (no lane added)
- check-native-owner-adaptive and check-recurrence-driver run in no CI lane (P1 above).
- Timings in the s6b/meas worktree at 5ee8b0df, run through slot.sh:

  | check | cold | warm |
  |---|---|---|
  | check-native-owner-adaptive | 300 s [meas-adapt-cold] | 309 s [meas-adapt-warm] |
  | check-recurrence-driver | 717 s [meas-rec-cold] | 303 s [meas-rec-warm] |

- Load was recorded in [meas-load]. The recurrence cold run ended at a 1-minute load of 13.96, with 2 other zig processes running, so 717 s is an upper bound.
- Test execution, not compilation, dominates the warm times. Recommendation: a separate parallel hosted job or the macOS owner lane, not an addition to an existing lane. The coordinator has taken the lane question to the owner.

## Not done
- P5 tests from split.md that were not written; no test with these names exists at edabbcf1:
  - native_certification:
    - L4's surrender cell. F6's in-file driver test "a driver whose surrender fails is lost and owning until its end surrenders again" may cover it; not checked.
    - L5.
    - T-B23.
    - T-B14.
    - The T-B13 finish half.
    - The B-21 product-path variant.
  - native_tasks:
    - The T-B7 adaptive variant and fresh-K cell. F6's "root cut refusal: a fresh program turn restarts from its checkpoint under a new key" may be the fresh-K cell; not checked.
    - T-B15, T-N1, T-M1 and its cells.
    - The L12 guard-reference cell and the PrivateStageUnavailable import cell.
    - L3, L6, the L9 matrix and the L1 count.
    - The residual and boot cells of T-N2.
  - workspace_programs: the T-B1 residual variant, and the residual cells of L6 and L9.
  - The P4 rows that name these tests as "planned" have no catcher and remain "ready" by reading only.
  - My 12:43 interim did not list these gaps; I reported them to the coordinator at about 13:45.
- T-m6 is blocked by the archive format: the archive keeps only the succession's final row.
- The P4 toggles marked ready were not built or run at edabbcf1.
- No CI lane was added for the P1 checks, as the brief says.

### from draft/interim-m6.md
S6B interim: format change and T-m6 (succession).

Commit 364e26d4 on b1546a24 (closeout/p80-s6b): "Publish each succession cut change in a cut event and refuse a succession row whose cut the walk did not see published". Gates: zig fmt clean; tiger-style 0; check_added_lines clean.

Format (as accepted): Event.residual_publications becomes subject_publications: Vector(SubjectPublication) with SubjectPublication = union{residual: ResidualPublication, succession: CutPublication{id, observation}}; EventType gains `cut`; archive version 4. Work publications untouched.

Sizes, measured on the encoded Event (new vs the old struct with residual_publications), logs s6b/logs/m6b-ws.log and m6t-a-sizes.log:
- ordinary events: 0 bytes (accepted 46/46, workspace 167/167 and 346/346, execution 176/176, preparation 249/249, blocked 92/92 and 111/111, resumed 46/46, message_queued 162/162).
- residual publication events: +1 byte (controller 704 vs 703; workspace_progress 854 vs 853), the union tag.
- succession cut events: 141 bytes (181 with the lift command reference); the publication item is 73 bytes. The old form could not carry it.

T-m6 "T-m6 a succession lift is admitted only under L14" (workspace_programs.zig, reconstruction case boot_refused_lift):
- negative cell: a row-only bare lift (unchanged premises, unfenced pair) is InvalidArchive. Before the change the same cell was accepted, locally and after export/import (probe on the pre-change product code of 86e0a876 = b1546a24, s6b/logs/m6-probe4.log: "expected error.InvalidArchive, found void"). T-m6 itself cannot compile on e807: it needs SubjectPublication, EventType.cut and Event.subject_publications.
- positive cell: a successor-runtime change justifies the lift: the walk accepts the published lift (class null, executable = moved runtime, premises changed).
- L14 forged-digest variant: the published lift's snapshot rewritten to unchanged premises, and to a forged premises digest (@splat(9)), are each InvalidArchive.
- export + import of the lifted task validates.
- Caveat on the positive cell: a live succession's successor, converter and policy are fixed at admission and task.runtime_identity changes only through import/transfer (validateImportedProfile). An imported offline copy has no local custody (resumeTask gives CustodyNotLocal), so the cell moves the binary in place: it rewrites task.runtime_identity (revision+1) the way import does and restarts the service with the moved profile.

Toggles (D6 §6 rows; I will add them in my D6 turn):
- tog-m6b, the succession lift's snapshot/publication write removed (scope arm writes the row only): T-m6 fails at the validate after the positive cell, finalRecords InvalidArchive [s6b/logs/m6t-b-run.log].
- tog-m6c, the finalRecords succession check disabled: T-m6 fails [s6b/logs/m6t-c-run.log].
Verification on the committed tree is still running (build queued for a slot). Filters: ws = the fin2 set + T-m6; tasks = root cut refusal, archive, T-B12, native_certification., transient refusal fails to record, controller microprogress preserves park import. Earlier runs on the same product code passed: m6a-tasks 54/54 (archive, root cut refusal, T-B12) and m6b-ws T-m6. I will send the hash to S6E only after this run passes.

Root: the negative cell "T-m6 root a root bare lift with unchanged premises and an unfenced pair is rejected" (native_tasks.zig) was run at b1546a24 + the format change (root validation unchanged by it): it FAILS, the bare lift is accepted ("expected error.InvalidArchive, found void") [s6b/logs/m6c-root.log]. It goes into the root commit.

Root design (deciding within "One rule for all subjects", reporting the trade-off):
- Every root cut change the turn verdict writes (refusal, reopen, block, abandon via commit/putRow; lift via scope; cancelRoot) goes through one helper putRoot(task, row, command), the root twin of putSuccession: row write, snapshot, `cut` event with SubjectPublication.root. Root commits then persist the task, as residual and succession commits already do, under the same transaction names. Two callers held a stale task across a root lift and are changed: cancellation.zig takes `previous` after gateCancel, and scheduling.zig pumpTask hands its own task to scope. A root refusal at retire now bumps the task revision too, as a residual refusal there already does; the root test families will show whether any retire caller trips on it.
- Walk: the same arm as the succession; premises recomputed at the event with controllerRuntimeAt(parent, seq), executable from the cut.
- Two root cut changes happen with no task write, inside retire/open paths: progress at outer-suspend (reopens reset, a lifted cut dropped) and the clear when pending is dropped (fenced restart; turn end and denial also clear). The residual subject has the same unpublished progress at its suspend. Publishing those would bump the task revision inside retire(), which ~25 callers reach while holding a task value (StaleRevision risk). So the walk accepts, as the base of the next publication and as the final row, last, progressed(last) or null. Neither can turn a refused cut into a lifted one, so L14 holds and the bare-lift cell is caught. What stays accepted: a forged clear or progress (count reset), which re-meets the same refusal; it is recorded as a residual gap in S6B.md.
Estimate: root due 17:15. The patch is written and its syntax checked (ast-check, fmt, line lengths), and it is waiting for this build slot. T-M1 is due 18:45 and S6B.md 19:15, inside 23:30.

T-M1 needs S6C's s6cL9Adaptive, which is in 44f3ccb9 on closeout/p80-s6c (1a770b0b and 44f3ccb9, both on b1546a24), so our branches diverge. My recommendation: after the root commit, I rebase my two commits onto 44f3ccb9 locally, before anyone takes my hash. The only conflicts I expect are test-file insertion points. Then T-M1 goes on top, and S6E rebases on the result. If you would rather S6C rebased onto mine, say so.

Actual end: 16:29 PST, started 09:18 PST.
