# CI feedback and qualification

The required workflow must complete in **one attempt within 600 seconds of its
trigger**. The budget includes runner queueing, setup, acquisition, compilation,
every selected test, TigerStyle, and the terminal gate. The terminal `native`
gate measures from the run's `created_at`, rejects `run_attempt != 1`, and
requires TigerStyle and all six qualification lanes to succeed.

Pull requests and main pushes run on GitHub-hosted Linux x86-64 runners with
exact Zig 0.17.1 and safe optimization.

## Required inventory

The [TigerStyle gate](../docs/tiger-style.md) runs alongside the qualification
lanes. It checks every tracked Zig file at the exact committed PR head, main
push head, or manual-run head, including unchanged code. It runs the pinned
auditor's tests and launcher integration probes.

Each lane runs `zig build qualify -- --group GROUPS`, the same command and
groups as local qualification, against a private checkout of the commit.

| Lane | Groups | Checks |
| --- | --- | --- |
| `authoring` | `authoring-https` | Source inventory, `check-protean` and `check-native-https`: authoring, model/value contracts, construction, compile-time rejection, helper integrity, adaptive asset emission, formatting, the bundled-Clang header and failure witness, wire checks and the independent HTTPS endpoint. |
| `native` | `native-smoke`, `native-placement`, `realization-placement` | Build the adaptive product with LLVM; verify its manifest and protocol/state rejection through the isolated native deployment; execute the same binary through authenticated transfer, reopen, refusal and duplicate-acceptance checks, once on its default realization and once launched with `--kosmos-realization direct`. |
| `direct` | `direct-smoke` | Build the product with direct Zig x86-64 code generation and Zig’s bundled Clang for SQLite and the POSIX shim, run the split SHA-256 vectors against the direct fallback, and run the same deployment smoke. |
| `realization-direct` | `realization-direct` | Build and run the native owner task suite, the adaptive owner suite and the kill/reopen recovery fixture with `-Dtest-realization=direct`. Tests that pin the core keep running on it. |
| `realization-lockstep` | `realization-lockstep` | The same suites with `-Dtest-realization=lockstep`, so every unpinned root turn is a core-versus-direct differential. |
| `downstream` | `downstream` | Independently acquire, authenticate, package, build, install and execute the public `addNativeSystem` consumer; reject altered Horos and Kosmos inputs. |

The `native` and `downstream` lanes each upload a small build-identity file. The
terminal gate requires the independently built downstream product's program,
application-assets, dependency, compiler, target and backend identities to match
the product. Full local qualification makes the same comparison within one run.

The `native` lane also retains, for 14 days, the Linux x86-64 product it
qualified: `zig build qualify` with `PROTEAN_PRODUCT_ARCHIVE` packages that
executable, its `describe-build` manifest, the adaptive program, the installer,
the runbook and the adaptive example. Releases attach this archive as the Linux
platform asset. Local qualification packages the macOS product the same way.

## Self-hosted fallback

When none of a hosted run's jobs received a runner or ran a step, the
[fallback workflow](workflows/fallback.yml) runs on the Mac's self-hosted macOS
runner. If the branch still points at that run's commit, it dispatches the
[macOS fallback workflow](workflows/macos.yml). It ignores manual dispatches and
runs from other repositories. `workflow_run` uses the workflow from the default
branch. Dispatch the macOS workflow manually to cover a hosted queue that never
starts.

The macOS workflow runs four lanes on the self-hosted runner, one job each and
one at a time (`max-parallel: 1`), then a terminal `macOS fallback` job that
requires all four. Each lane runs `zig build qualify -- --lane NAME` with its own
600-second deadline, and its job fails unless it finishes within 600 seconds of
the lane's own start. The 600 seconds bound each lane, not the fallback run: the
owner chose this per-lane budget on 2026-11-26, so the four serial lanes may
together take up to 2,400 seconds plus queueing, and the 600-second limit on the
whole run applies only to the hosted workflow. The lanes are recorded under
`lanes` in `tools/native/qualification_groups.json`:

| Lane | Groups | Checks |
| --- | --- | --- |
| `native` | `tigerstyle`, `tigerstyle-integration`, `native-build-and-tests`, `native-smoke`, `native-placement`, `realization-placement` | TigerStyle and its launcher fixtures; one build of the LLVM product, authoring, the bundled-Clang witness, the HTTPS endpoint and the realization laws; the product smoke; placement on the default realization and launched with `--kosmos-realization direct`. |
| `downstream` | `downstream-identity` | The downstream consumer built from fresh sources and its identity comparison with the product. |
| `realization-direct` | `realization-direct` | The native task owner suite, the adaptive owner suite and the kill/reopen recovery fixture with `-Dtest-realization=direct`, as in the hosted lane. |
| `realization-lockstep` | `realization-lockstep` | The same suites with `-Dtest-realization=lockstep`, as in the hosted lane. |

So the fallback runs the owner, adaptive, recovery-crash and placement groups on
direct and lockstep, the same groups as the hosted `native`,
`realization-direct` and `realization-lockstep` lanes. Full local qualification
on macOS runs the same four lanes in this order, each against its own 600-second
deadline; the first lane's deadline counts from `zig build` start.

The laws are the `laws` group: `check-native-laws` compiles only the
root-execution law tests of the owner task suite, in the same build as the
product, and runs them as four processes. A failing law prints `law failed with
error.NAME` before the runner's `Failed Zig test NAME` line, so a law failure is
distinguishable from a compile, runner or environmental failure, which reports
no law. The tests and the realizations they drive:

- On core, direct and lockstep: transcript agreement with the quantum-zero
  reply under cancellation, terminal results and rejection (`root publications
  agree`); resident handoff and serialization counts (`direct root turns hand the
  resident`); drive faults and the post-drive fence (`root drive faults`); legacy
  outer capsules finishing on the core under a core, direct or lockstep home
  (`legacy outer operations finish`); the launch selection (`launch
  realization selects the service`).
- On the realization `-Dtest-realization` selects: seeded workloads whose cuts
  depend on the quantum (`generated root workloads`).
- On a direct source with core and direct destinations: park, export and
  placement without an outer operation, import re-observation on the core and its
  allocation failures (`direct turns park`).
- On direct only: the fallback detector (`undeclared core-only`, both tests),
  declared core episodes (`declared core episode`, `declared controller
  realization`) and the live-realization branch (`root branch follows`).
- On the core only, pinned: microprogress, outer-capsule mobility and the
  eight-turn burst (`controller microprogress`, `controller outer capsule`,
  `resident computation yields`).

Two modules separate choosing the driving form from using it. The launch module
(`protean_launch`, `runtime/native/driver.zig`) holds the realization defaults,
`launch`, `Launched` and the `Witness`. The native module imports only the
executor surface (`protean_evaluator`, `runtime/native/executor.zig`), which
re-exports `Program`, `Driver`, `Roots`, `Root` and the turn types and has no
default, launch or witness; no native-module file can import the launch module.
A launch passes its selection, or none for the build's default, to `launch` and
receives the roots the task service drives and a witness, a separate object the
launch keeps; `Launched.close` releases both. The product entry hands the launch
module to `run`, which launches through it and reports in `describe-build` the
product default it reads there. A service opened without launched roots gets the
build's default through `Roots.openDefault`, which returns no witness. Host
status, the tests and PAREDROS read the realization, the fallback count and the
observer through the witness their launch returned.

Scheduling, admission, lifecycle, workspace and recovery code give each turn's
`root_turns.request`, or for admission's first publication `root_turns.admission`
(no control, quantum 0), to `Root.begin`, which only records it: it calls nothing
in Kosmos and frees nothing. `Root.step` hands it on. A root whose resident left
its home for the core first returns home from its current state; the turn then
goes as one publication when the root's live realization is not the core, and on
the core as an advance pumped to the cut and published. `Root.complete` is
`Root.begin` and the whole turn in one call; on the core it pumps the cut with an
unbounded base-step budget. A completed turn returns only its outcome and
checkpoint. Reuse is decided inside the executor: lifecycle reuses a root by task
and revisions alone. The executor declares the core episodes its own core-only
calls open; `UndeclaredRealizationFallback` remains for a conversion it did not
declare, and `Root.step` and `Root.retainTurn` report it before they hand a turn.

The executor's boundary is behavioural. For the same calls in the same order it
returns the same values and the same errors on core, direct and lockstep, with one
exception: a two-phase turn can remain pending across steps, which `Root.step`
reports by returning null and `Root.awaitingPublication` by its cut being ready,
and `Root.retainTurn` retains a pending turn with its progress. These rules make
the rest hold:

- A failed step leaves its turn requested at the state it started from, on every
  form. The publication form has this from Kosmos, which rolls back a failed
  publication. Before the executor hands a requested turn to the core two-phase,
  it records the state the turn starts from (the last publication's checkpoint,
  the bytes the resident started from, or a snapshot); when a later step of that
  turn fails, it starts a fresh core resident from that state, releases the
  advanced one and returns the turn to requested. So `awaitingPublication` is
  false after a failure, and `Root.retainTurn`, and through it
  `retainRootOperation`, retain the same bytes on every form. A turn restored
  from an outer capsule, and a turn on a runtime realized away from its root's
  program, stay where Kosmos left them; every form drives both on the core.
- `Root.retainTurn` rebases a turn not yet handed to Kosmos onto a fresh core
  resident at the root's current cut and advances it there, so its capsule is the
  same bytes in every form. `Root.realize` rebases the same way before it switches
  the runtime, takes the expected binding itself and gives its publisher only the
  source and target capsules. `Root.runtimeBytes` returns the same bytes in every
  form.
- `Roots.restore` refuses `Origin.program` with `ForeignProgram`, before it
  allocates, unless its image and runtime are the roots' packaged program;
  `Origin.selected` restores onto the core and stays there on every form.
- A turn's work is bounded by its quantum, which Kosmos applies on every form: no
  turn does more guest work than its quantum allows. `Root.begin`, and so
  `Root.complete` and admission, and `Roots.restore` refuse a quantum above
  `turn_work_max` (`turn_pumps_max` times `root_base_quantum`) with
  `UnfinishedTurn` before Kosmos sees it. No form caps the base steps of a turn
  within that bound.
- A `Turned` stays valid until the root's next `step`, `complete`, `retainTurn`,
  `realize`, `retire`, `close` or `destroy`, on every form.

The boundary does not hide the form from every observer. These residuals are
accepted:

- Allocation. The service allocator sees different allocation counts in each
  form, so a failure injected by allocation count can hit a different call, and
  return a different error, in each form. A fresh core resident started after a
  failed step can itself fail to allocate; the step then returns that error and
  leaves the turn where Kosmos left it. Statistics attached through the witness
  do not follow a resident the executor replaces.
- Puns. `@ptrCast` of a `*Root` onto a native struct that mirrors the root's
  storage reads its home realization; a pun of the roots onto a public type with
  a realization field, such as `Status`, reads unrelated bytes, since the roots'
  storage holds no realization.
- The launcher. `run` in `runtime/native/host.zig` takes the launch module as its
  comptime `Launcher` parameter, so native code there can read
  `Launcher.product_realization`; it reads it only for `describe-build`.
- Handles. The outward table checks the results of `Root` and `Roots`, not the
  handles they return: `Roots.reference` returns a `*Driver`, whose public calls
  include what the table forbids on a root, such as `Driver.drive` returning a
  `Driver.Publication`.
- Coverage. PAREDROS's R2 drives only the core in its qualification.

`runtime/native/executor.zig` checks the result types at compile time: every
public function of `Root` and `Roots` must appear in its table with exactly the
declared result, only `Root.step` and `Root.awaitingPublication` may return an
optional or a flag, and no declared result may contain a realization,
`Driver.Segment`, `Driver.Publication`, a runtime binding, a capsule receipt or
statistics (`Roots.prepare` returns a guest preparation whose realization is the
core by construction). The law `executor outward values agree` drives core,
direct and lockstep roots through the same calls and compares every value they
return except the pending flag: the admission cut, the retained capsule, control
and quantum, the cut of the root restored from that capsule, the runtime bytes,
the preparation's realization, the realization decision with its source and
target capsules, and the next two cuts.

The law `executor sequences agree` drives core, direct and lockstep roots through
four scripted sequences and compares, in order, every value and error each call
returns, except the pending flag while a turn is pending; it also requires the
documented results on the core. The sequences: a failed admission and two failed
publications (the output allocator fails at its first allocation), each followed
by `awaitingPublication`, a retention or a retry and the next turn; a capsule of
another program restored as `Origin.program` and as `Origin.selected`, each
followed by retention, two turns and the runtime bytes; a turn and a `begin` whose
quantum exceeds `turn_work_max`, retention after each, bounded turns and a
restore with such a quantum; and a turn, `Root.runtimeBytes` (a core episode off
the core), `begin`, whether the turn's checkpoint is still allocated (a free
recorded by the root's allocator), retention and completion. On `68d4541` it fails
on direct and lockstep at `awaiting after failed admission`, `restored as program
begin` and `turn checkpoint survives begin`. The work bound diverges there only
when it can be reached: with `root_base_quantum` and `turn_pumps_max` set to 1 on
a scratch copy, every sequence diverges at its admission (`UnfinishedTurn` on the
core only); this head passes under the same setting.

`check-realization-blind`, which `check-native-laws` depends on, compiles sixteen
controls that read the realization or the form the way scheduling code could and
requires each to fail with its stated error: through the service's roots, the
active root, a program field, the profile, a witness field, `native.tasks`,
`native_options`, a driver, the product default in a test build and, compiled as
a product object, in a product build, the evaluator's test selection, an import
of the launch module, a cast of the roots to a witness, a retained turn compared
with null, a completed turn's segment and root reuse. The launch-module control
is compiled as an object with the native module's own imports, so it compiles,
and the check fails, once the native module can import `protean_launch`; with
that import added on a scratch copy it fails, where the earlier control, which
had only its own two imports, still passed. A native-module file that imports
`driver.zig` by path does not build, because that file already belongs to the
launch module. Scheduling can still observe that a turn remains pending after a
step, which happens only in two-phase driving of a turn longer than one pump; it
could open other roots, on the build's default or a chosen realization, and
observe the same on them. Nothing it receives carries a realization or a default.

Every transcript those tests collect also checks each root turn against an
oracle that takes nothing from the code that chooses the driving form. In test
builds the evaluator reports to the launch's observer what it hands every root it
starts or restores: the arguments a root starts from, the control and quantum of
`beginAdvance`, and the control, quantum, checkpoint and outcome of each
publication, with whether it closes an advance. When a turn starts (an advance,
or a publication that closes none), the test observer derives its input. A
root's first turn after it started from arguments is its admission: the rule
gives no control and quantum 0, and the input is those arguments. Otherwise the
observer reads the task's committed record, its current occurrence and any
settled reply from the store, and derives the turn's input from them alone: the
input checkpoint, the control (the settled reply; the cancellation reason when a
cancellation is pending and the occurrence is ready, awaiting or unsent, or there
is none; `resume_yield` after a yield; otherwise `none`) and whether a
cancellation is pending. For every turn the law requires that the control and
quantum the evaluator's `Driver` was given before its resident call are those the
admission rule or `root_turns.request` gives for that input, and that core
two-phase driving (`beginAdvance`, base-step pumps to the cut, then publication)
and one direct publication, each replayed in isolation from the derived input
through the same `Driver` wrapper, reach the live checkpoint and outcome
(`DrivingFormsDiverged`). The observer sits in that wrapper, ahead of the
resident call, and the replay drives through it too, so a change inside the
wrapper applied equally to both forms leaves the law silent; only archive
validation, when it restores a two-phase capsule, can catch such a change. A turn handed while a store transaction is open, one
whose records call for no turn, a two-phase close without an observed start, a
committed step of a task's execution revision without a recorded turn, and a
task whose first stored cut is not the one its observed admission published fail
the law (`UnderivedRootTurn`).

So a control or quantum applied in one form fails the law wherever the code
applies it, before or after the branch or inside a helper, as long as a test
drives such a turn: the handoff no longer matches the input the records derive,
or the cut no longer matches the replay. Lockstep cannot make this comparison,
since both lockstep engines receive the publication control. The law does not
compare a pump's base-step budget, which does not choose the cut. Its
derivation restates the scheduler's rule over the stored records, so a change
to that rule on both forms also fails it until the oracle is changed with it.
A two-phase turn resumed by an owner whose observer did not see it start is
underived; the tests that reopen or move a pending outer operation carry the
observer to the new owner. The settled-cancellation scenario checks the law as
each turn publishes, before its own expectations about that turn.

Re-injected on scratch copies, the changes the earlier rounds placed in
scheduling and admission no longer compile there, and each with the error of the
route it reads: the round five changes, admission handing quantum 1 off the core,
and a cancellation reason committed off the core before the turn and then handed
all stop at `no field or member function named 'realization' in 'driver.Root'`,
and the same condition read through the roots, a program field, the active root's
home, the profile, `task_types`, `native_options`, the evaluator's selection or a
path import of `driver.zig` stops at the matching error that
`check-realization-blind` pins. The executor has no store, so it cannot commit
the cancellation; importing `store.zig` there fails as a file in two modules. On
the previous head the admission quantum and the committed cancellation failed only
the transcript comparison of `root publications agree` (`TestExpectedEqual`),
not a root turn law. Inside the executor, where the form is chosen, each of these
failed the law with `DrivingFormsDiverged` and no other error on ed80794, before
`Root.begin` stopped handing a turn to Kosmos and before `executor outward values agree`
existed, in the given number of law tests on direct, core and lockstep; these
counts were not measured again on the current head: admission handing quantum 1 (4, 3, 4),
a rewritten cancellation reason (2, 1, 2), a pending cancellation's quantum 0
reply handed at 256 (2, 1, 2), quantum 256 for every publication (4, 3, 4) and a
reason halved inside a helper (2, 1, 2), all on the publication form; and in
two-phase driving a quantum of at most 128 (3, 4, 3) or a rewritten
control (1, 2, 1). On direct and lockstep the publication-form changes
fail `generated root workloads` and, except the partial drop below, `root
publications agree`; on the core they fail `root publications agree`, which also
drives direct and lockstep. A quantum 0 reply handed at 256 only for roots
whose input checkpoint digest starts with an even byte fails only `generated root
workloads`, on direct and lockstep, and only because some of its five quantum-0
turns have such an input: a workload whose k such turns all have odd inputs would
let it through, with probability about 2^-k; `root publications agree` has one
such turn and misses it when that input is odd. Before the root kept the request
it handed, a two-phase quantum changed inside the executor failed five tests as
`InvalidArchive`, since the scheduler persisted the outer operation with its own
quantum; the suspension now persists the handed request.

The routes found after that round fail to compile when re-injected into the task
modules, each with the error the executor surface or the table gives:
`Root.retainTurn` after `Root.begin` unwrapped as an optional (`expected optional
type, found 'driver.Suspension'`), a completed turn's segment read in admission
or after `Root.step` (`no field named 'segment' in struct 'driver.Turned'`),
`Root.reusable`, `Root.runtimeBinding`, `Root.publishCapsule` and
`Root.declareCoreEpisode` in lifecycle or the controller realization (`no field or
member function named ...`), the roots cast to a witness (`root source file struct
'executor' has no member named 'Witness'`), the launch module's witness
(`no module named 'protean_launch' available within module 'protean_native'`),
the product default (`... has no member named 'product_realization'`) and a read
through `@import("root")` (`root source file struct 'test_runner' has no member
named 'evaluator'`). Added to the executor itself, an accessor returning the
realization, a segment on `Turned` and an optional `retainTurn` stop at the
table in `executor.zig`. A pun of the roots handle onto a public type that has
a realization field, such as `Status`, compiles; the roots' storage holds no
realization, so it reads unrelated bytes.

`generated root workloads` drives, on the realization `-Dtest-realization`
selects, two seeded sets of six tasks; each spins 0 to 320 iterations, asks for
one reply, and spins 0 to 320 more, and about half are cancelled while their
reply is settled but unconsumed. After the law it replays every turn once more
at another quantum (128 for a turn at 256, 256 for a turn at 0) and fails with
`QuantumInsensitiveWorkload` unless some turn at each quantum changes its cut.
On each of core, direct and lockstep it publishes 87 turns after its 12
admissions, which the law replays but the quantum count leaves out: 65 of the 82
at quantum 256 change their cut at 128, and all 5 at quantum 0 change theirs at
256. The `laws` group runs it on the core; the direct and lockstep owner
groups run it on theirs.

The fallback is a separate workflow and check, so it never replaces or hides a
hosted result. It does not exercise Linux x86-64 or the direct backend; the next
hosted run does. The runner keeps a persistent cache directory, advertised as
`PROTEAN_CI_CACHE`, for Zig's global and local caches. It executes the
dispatched commit directly on the Mac as its owner. A run with an empty cache can
exceed ten minutes per lane.

`max-parallel: 1` serializes only this workflow's lanes. The Mac hosts two
self-hosted runners, registered separately with GitHub (`actions/runners`):
`mac-backup-protean-macos` for this repository and `mac-backup-paredros-macos`
for PAREDROS, both online with the labels `self-hosted`, `macOS`, `ARM64` and
`mac-backup`. Locally each is its own launchd service
(`actions.runner.tkersey-protean.mac-backup-protean-macos` and
`actions.runner.tkersey-paredros.mac-backup-paredros-macos`) with its own work
folder under `~/actions-runners` and its own cache (`PROTEAN_CI_CACHE`,
`PAREDROS_CI_CACHE`). Each runner takes one job at a time, but nothing orders the
two: a Protean fallback lane can run at the same time as a PAREDROS job on the
Mac, such as its macOS fallback or its `simulation` build and run, and both share
the 12 cores with any local builds. Their histories have not yet shown the two
together, which is not evidence that they cannot run together: in the last 100
runs of each repository, through 26 November, the Protean runner ran 16 jobs on
22 November, all before the PAREDROS runner's first job, and one 6-second
dispatch on 26 November, after its last. The lane times below are for the load
averages given with them; a concurrent PAREDROS job raises that load like any
other build.

A Linux container under Rosetta could not fit the Linux lanes in 600 seconds:
its emulated compiler took 422 seconds to build the product alone.

## Measured lane times

`tools/native/qualification_groups.json` records these times under `measured`,
and `zig build qualify` prints the record when it starts a lane or group. They
were measured with `zig build qualify` on a 12-core Apple silicon Mac shared with
other builds. Cold means the lane compiled a new candidate's binaries; warm
means they were cached. The `realization-direct` and `realization-lockstep` cold
figures come from the full run that qualified `350367e`, at one-minute load
averages of 4 to 8; the same lanes took 434 and 417 seconds on `ccf17f7` and 411
and 414 seconds on `4c859f4`, so they vary by about 20 seconds between
candidates. The full run of the root turn executor's candidate passed every lane
without replacing those figures: its `native` (120 seconds) and
`realization-direct` (217 seconds) lanes followed a run that had compiled their
tests, `downstream` took 199 seconds, and `realization-lockstep` took 468 seconds
while other builds raised the one-minute load to 28. The `350367e` run's `native` lane took 314 seconds, but a
separate `check-native-laws` run had already compiled its law tests, so the
`native` cold figure is still the one from a full run of an earlier candidate
that differed from its measured head only by one unused constant, at load
averages of 3 to 12. The warm figures come from that earlier candidate, at load
averages of 10 to 27. In both full runs the `downstream` lane found the product
the `native` lane had just built and took 192 and 208 seconds. A CI job does not
rely on that: the `downstream` cold figure below was measured as
a separate `zig build qualify -- --lane downstream` on a candidate whose product
no lane had built, so it built the product (192 seconds) and then the consumer
from fresh sources with the identity comparison (204 seconds), at load averages
of 4.7 to 6.2. The consumer is always built from fresh sources.

| Lane | Cold | Warm |
| --- | --- | --- |
| `native` (its `native-build-and-tests` group) | 366 s (309 s) | 98 s (72 s) |
| `downstream` | 400 s | 206 s |
| `realization-direct` | 427 s | 80 s |
| `realization-lockstep` | 433 s | 87 s |

Each lane fits 600 seconds cold at those loads, with at least 167 seconds to
spare. Under heavier load it does not: with load averages of 14 to 60 from other
builds, `realization-direct` and `realization-lockstep` each exceeded their
deadline cold, still compiling or just starting their tests, and passed warm in
the same conditions. A single job for all four lanes would need about 1,380
seconds cold; before the lanes, full macOS qualification already exceeded 600
seconds cold.

The hosted lanes have not been timed: this branch has not run on hosted
runners. On Linux x86-64 the owner and adaptive test binaries use Zig's
self-hosted backend, so their compile time differs from the Mac's. Check the
`realization-direct` and `realization-lockstep` lanes against the budget on
their first hosted run.

## Coverage deliberately reduced

Required verification is the essential set above. The realization lanes run the
native task and adaptive owner suites and crash recovery only on the non-core
realizations, which full macOS qualification also runs; full Linux qualification
runs only their realization laws. The core default keeps the reduction below. The native task, adaptive and
projection owner suites, owner support and crash recovery, the workspace
execution, retention and history tests, source-oracle correspondence, and the
recurrence driver's capture/SIGKILL/reopen witnesses on both backends are no
longer required by CI or `zig build qualify`. They remain build steps for
diagnosis, for example `zig build check-native-owner`, `check-native-owner-support`,
`check-workspace-general`, `check-workspace-semantics` and `check-recurrence-driver`.
They do not gate a candidate, and their absence from a result is not a pass.

The historical retention diagnostic is local: run
`test/protean/workspace_runtime_retention.mjs` with a baseline and a candidate
executable, such as the retained `native` product. CI also no longer restores compiled
artifacts or compiler caches; every lane builds from source.

Earlier reductions remain in force. The required native smoke does not run the
extended controlled-provider, captured-record/archive, held-inbox or
signal-cancellation suite, or the complete offline authored demo; explicit
extended diagnostics still include them.

## Local feedback

Local verification uses a **600-second wall-clock deadline per lane**,
including setup and compilation, the per-lane budget the owner chose on
2026-11-26. On Linux full qualification is one lane; on macOS it is the four
fallback lanes in order, and `--lane NAME` runs one of them.
The first lane's deadline counts from `zig build` start. `zig build qualify`
terminates commands and descendants at the deadline and reports unfinished
groups as incomplete.

The supported product platforms remain macOS arm64 and Linux x86-64 musl.
Native macOS verification supplements the required Linux workflow; emulation or
cross-compilation does not replace the native platform checks.

```sh
zig build qualify
zig build qualify -- --list
zig build qualify -- --group downstream
zig build qualify -- --group laws
zig build qualify -- --lane realization-direct
```

Transport archives remain untrusted until native acquisition authenticates
them. The downstream witness uses fresh sources and metadata even when matching
compiler work is available. No paid provider calls are made.
