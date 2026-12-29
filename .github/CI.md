# CI feedback and qualification

Hosted qualification measures elapsed time from the attempt start, including queue
time. The terminal `native` job compares the current attempt with its complete
job list. Each run job also has its own timeout.

- **Build stage, 900 seconds,** from the start of the run attempt to the
  completion of its last ordinary build. Authoring, storage and downstream
  checks finish in their build jobs. Other lanes upload their compiled outputs.
- **Run stage, 600 seconds,** from the last build's completion to the
  completion of the last `Run /` job, floored at zero. This clock starts
  at the later of the ordinary builds and the product build. Each run job
  can start as soon as its own build finishes.
- **Product build, 1,500 seconds,** from the start of the run attempt to the
  completion of `Build / native`, which compiles the LLVM product.
- **Promotion proof, 5,400 and 600 seconds,** from the start of the run attempt
  to the completion of `Proof build / promotion`, then from that completion to
  the completion of `Proof run / promotion`.

The build stage does not include the product build or the proof jobs, and the
run stage does not include the proof run.

The owner chose this split on 2026-12-01 to get to green more often. It
replaced a single limit of 600 seconds on the whole workflow. The independent
downstream build compiles the LLVM product a second time, and that compile took
330 seconds on the fastest hosted CPU and more than its 480-second limit on the
slowest, so the workflow failed whenever the slowest runner took the
downstream lane. Run jobs time out after 10 minutes, with a separate 600-second
deadline in the qualification runner. Build jobs default to a 15-minute timeout
and a 900-second runner deadline. The native and promotion builds have longer
budgets, listed below.

On 2026-12-05 the owner gave the promotion-proof build its own budget, 5,400
seconds, and, once the product compile alone proved longer than the build
stage, gave the product build its own budget too. Each compile that exceeds 900
seconds now runs in a build job of its own, beside the other lanes:

| Job | `zig build qualify` deadline | Timeout |
| --- | --- | --- |
| `Build / native`: the product | 1,500 s | 35 minutes |
| `Build / concurrency` and `Build / ahead` | 900 s | 15 minutes |
| `Proof build / promotion` | 5,400 s | 100 minutes |

A job stopped before its tests finish has not passed. When one native build
job compiled all four, in hosted run 47604508627 at b7353028 on an AMD EPYC 9V45
runner, its `zig build qualify` took 1,763 seconds: `setup` 13, `product` 753,
`concurrency-tests` 231, `ahead-tests` 331, and the proof's `promotion-fixture`
11, `promotion-export` 21 and `promotion-tests` 382. On the slower AMD EPYC 7763
runners, `product` took 1,095 seconds in hosted run 47442933649 at bf8836de and
1,102 in run 47573758538 at 62acd65b. The 1,500 seconds cover that compile, its
setup and the archive upload on the slower runner, with about a quarter to
spare, because qualification stops the build at that deadline. Split apart,
`ahead-tests` compiles Kosmos's ahead-of-time generator itself, which the
product build compiled for it before. On arm64 macOS the one-entry ReleaseSafe
LLVM build took 565 seconds and peaked at 9.16 GiB RSS with its generated table
and dependencies cached.

The terminal `native` gate requires TigerStyle and every build, run and proof
job to succeed, the two build identities described below to match, and the build
stage, the product build, the run stage and both proof jobs each to finish
within its budget. It
measures from the attempt's `run_started_at`, so a re-run of all jobs is a new
attempt that qualifies on its own. A re-run of only the failed jobs fails the
gate: the jobs it carries over started before the attempt did.

Pull requests and main pushes run on GitHub-hosted Linux x86-64 runners with
exact Zig 0.17.1 and safe optimization.

## Required inventory

The [TigerStyle gate](../docs/tiger-style.md) runs alongside the qualification
lanes. It checks the raw Git blob of every tracked Zig file at the exact
committed head, including unchanged code, with `--forbid-global-capabilities`.
It runs the pinned auditor's tests and `zig test tools/tiger_style.zig`,
tests the added-lines check,
runs `tools/check_added_lines.sh` against the base and head, then runs
`tools/check-python-types.sh` and the storage model unit tests.

Each build job runs `zig build qualify` with its lane's groups in a private
checkout of the commit. Run jobs invoke the Node qualification runner directly
on the downloaded builds. Both use the same groups as local qualification.
A group that builds an output for other groups (`product`,
`concurrency-tests`, `owner-tasks-tests`, `workspace-general-tests`, `ahead-tests`,
`promotion-tests`, `direct-product`, `laws-tests`,
`realization-direct-tests` and `realization-lockstep-tests`) installs it into a directory of its own.
`--build-only DIRECTORY` runs only those groups and their prerequisites and
installs their outputs under DIRECTORY; `--prebuilt DIRECTORY` takes the outputs
from DIRECTORY and runs only the other groups. A build job archives the
directory and uploads it, and its lane's run job downloads and unpacks it. Every
output targets the baseline x86-64 CPU (`x86_64-linux-musl`), so a build from
one runner runs on any other runner's CPU.

A job installs only the tools its groups use: `ripgrep` for `authoring`, and
`bubblewrap` and `strace` for the jobs that run the product under isolation,
the `downstream` build and the `native` and `direct` runs. It installs them
through the runner's own mirror list, the Azure mirror first and the public
Ubuntu archive after it, and gives each mirror 20 seconds, so a stalled or
unreachable mirror falls through to the next. Each test's start
and finish is appended to the file `PROTEAN_QUALIFICATION_PROGRESS` names,
which the job prints as it grows, so a job stopped by its time limit still shows
which tests ran and for how long. Storage qualification runs every test in the
native runtime and launch unit executables in order within each executable.
It reports each recovery phase from before
process launch through both reopens. Its standalone crash probe runs the same
fixture without compiling the optional recurrence evaluator.

Build jobs restore the dependency archives `setup` authenticates (the Kosmos
and Horos packages and the source archives). Their cache key carries the host
target, `linux-x86_64`, and the hash of `build.zig.zon` and both lock files; a
job without an exact match restores the newest archives for the same host
target. Qualification seeds a restored archive only when its SHA-256 matches the
lock, so a fallback only saves downloads. Only `authoring` saves the archives,
and only on a main push, so a pull request restores main's archives and never
saves its own: no pull request's dependency cache can evict main's. `authoring`
checks all three archive digests and the presence of both pinned Zig package
archives. It stages only those five files under the restore step's primary
key, so older pins from a fallback do not accumulate. An unseeded key
can stay cold across a whole PR. No compiler cache or
`zig-pkg` directory is saved: every build job compiles from source, and in an
attempt the gate accepts every run job uses the builds of that attempt.
`--prebuilt` also refuses outputs that `--build-only` did not finish for the
same commit.
The Node runner checks the commit and enforces the same test selection and
time budget. Hosted execution jobs use private scratch directories without
installing Zig. The tool-free path admits only the prebuilt test, archive,
smoke, placement and recovery commands. The test runner still checks every
executable's Zig protocol version against 0.17.1.

| Lane | Build job | Run job | Checks |
| --- | --- | --- | --- |
| `authoring` | `authoring-https` | | Source inventory, `check-protean`, `check-native-hash` and `check-native-https`: authoring, model/value contracts, construction, compile-time rejection, helper integrity, adaptive asset emission, formatting, the single SHA-256 entry point, the bundled-Clang header and failure witness, runtime SHA-256 dispatch for the baseline x86-64 CPU against the software oracle, wire checks and the independent HTTPS endpoint. It builds and runs in one job, as before the split. |
| `storage` | `storage` | | Run the native runtime and launch unit tests, including driver custody, namespace, SQLite and store recovery, and the default-core crash/reopen probe. macOS-specific tests skip on Linux. |
| `native` | `product` | `verify-product`, `native-smoke`, `native-placement`, `realization-placement` | The build job compiles the adaptive product with LLVM and Kosmos's packaged core compiled ahead of time (`-Dahead`), records its identity and packs its release archive. The run job installs the archived runtime and verifies its manifest and protocol/state rejection through the isolated native deployment and executes it through authenticated transfer, reopen, refusal and duplicate-acceptance checks, once on its default realization and once launched with `--kosmos-realization direct`. |
| `concurrency` | `concurrency-tests` | `concurrency` | The build job compiles the plan and runtime-switch tests and the job-provider tests (owner groups listed under `concurrency`) with LLVM: compiled by the self-hosted backend each takes one to five minutes on a hosted runner, which put the realization runs past their limit. The job-provider tests check that every preparation, realization and verification job starts through the job provider and runs on a thread of its own; that does not depend on the test realization, so they run once, here. The run job runs these tests in four parallel groups. |
| `owner-tasks` | `owner-tasks-tests` | `owner-tasks` | The run job executes every default-core owner test outside the required laws and concurrency lanes, including the root, admission and adaptive L6/L9 cells. |
| `workspace-general` | `workspace-general-tests` | `workspace-general` | The run job executes every general workspace test, including the work, residual, boot, controller-root and guard cells. |
| `ahead` | `ahead-tests` | `ahead` | The build job compiles the certification checks for roots compiled ahead of time with `-Dahead`, as the product is; the run job runs them. |
| `promotion` | `promotion-tests` | `promotion` | The proof jobs `Proof build / promotion` and `Proof run / promotion`, described below, with their own budget. Only this lane compiles a promoted entry. |
| `direct` | `direct-product` | `direct-smoke` | The build job compiles the product with direct Zig x86-64 code generation and Zig’s bundled Clang for SQLite and the POSIX shim and checks direct SHA-256 dispatch against the software oracle. That product is stripped: with the self-hosted backend's debug information it is 343 MB, over the 256 MiB the product reads to identify itself, while the LLVM release product keeps its debug information at 219 MB. The run job runs the same deployment smoke on the downloaded product. |
| `laws` | `laws-tests` | `laws` | The build job compiles the root-execution law tests of the owner task suite and runs `check-realization-blind`, whose controls are compile-time rejections; the run job runs the laws, described below, from the downloaded test executable. |
| `realization-direct` | `realization-direct-tests` | `realization-direct-recovery`, `realization-direct` | The build job compiles, with `-Dtest-realization=direct`, the test executable of the native task owner groups listed under `realization_owner` in `tools/native/qualification_groups.json` (including the executor transcript law, generated root workloads and certification fixtures) and the recovery probe. The run job executes the kill/reopen recovery fixture and the tests that exercise the selected realization. The default-core owner suite runs the fixed-core fixtures. |
| `realization-lockstep` | `realization-lockstep-tests` | `realization-lockstep-recovery`, `realization-lockstep` | The same with `-Dtest-realization=lockstep`, so every unpinned root turn is a core-versus-direct differential. |
| `downstream` | `downstream` | | Independently acquire, authenticate, package, build, install and execute the public `addNativeSystem` consumer on the compiled tier; its identity does not depend on `-Dahead`, so it still equals the release product's; reject altered Horos and Kosmos inputs. It builds and runs in one job: the consumer build is the check. The harness allows the consumer build the lane's budget less two minutes and itself the budget less one, 780 and 840 seconds in the build stage. |

For the AOT promotion proof, the proof build job first runs a compiled-tier
fixture. It builds a workspace program for Euclid's algorithm, derives a
child of this build's packaged core for that program, seeds the certification
counts, and exports the generation through the operator's export code. The
proof compiles **one exported entry**. Its
separate ReleaseSafe LLVM build retains debug information and points
`-Dahead` at that generation's `roots`. The packaged core is built in its own
product build. The test executable and generation go together to the run job,
which checks the manifest and artifact digests, reads the guest from the
exported artifact's construction evidence, observes Kosmos's `.ahead` executor
on the resident with that artifact identity, and checks the GCD result.
The generic Linux full selection and local container checks do not build a
promoted table. The fixture constructs fresh inputs. Captured publications never
enter these builds. With K-PROOF in the Kosmos pin, generating tables proves
each entry's name, carried lineage and approved root before compilation.

The laws that drive core, direct and lockstep side by side, and the core-only
and direct-only controls, fix their realizations themselves, so their transcripts
do not depend on `-Dtest-realization`: they run once, in `laws`. On Linux x86-64
the recovery probe, owner, laws, realization and explicit workspace group
checks use Zig's self-hosted backend. The unfiltered ReleaseSafe workspace
suite uses LLVM, as do the native promotion proof and the products of
`native` and `downstream`.

Hosted `product` and `ahead-tests` use `-Ddirect-ahead-generator=true` for
Kosmos's Linux x86-64 host tool that proves and emits the packaged core table.
Only that generator uses the direct Zig backend. The final product and ahead
tests still use LLVM for compiled guest tail calls. The promotion proof and
macOS builds keep their existing generator backend.

The `realization_owner` and `concurrency` lists in
`tools/native/qualification_groups.json` select groups from `owner`. Those
lanes compile only their selected tests. The hosted `owner-tasks` and
`workspace-general` builds compile their entire suites. Before running a
suite, the runner requires every compiled test to belong to exactly one group.
On Linux x86-64 it checks the full owner inventory against the declarations and
checks the laws and concurrency binaries against the names selected by their
lane filters. On Linux x86-64, `zig build qualify -- --group owner-tasks`
executes the remaining default-core tests on the self-hosted backend.
`zig build qualify -- --group owner-tasks,laws,concurrency` covers the full
default-core inventory, with laws on the self-hosted backend and concurrency on
LLVM. `zig build check-native-owner-tasks` runs the entire owner executable.
The hosted owner and workspace jobs each distribute one compiled executable
across parallel run jobs. Each job validates the entire test inventory, then
takes its share by rotating through the workers in group and executable order.
Both suites assign isolated tests first. Four owner jobs share the work.
The guarded reference matrix covers all five faults at seven sites, split
into execution, single-quantum and publication processes. The long work trace
refusal runs separately as well. Seven jobs share the workspace suite. The work fence
tests for record and teardown failures run on separate workers. A third
worker runs the residual and boot fence cases.
`PROTEAN_QUALIFICATION_SHARD` identifies the part and total for one prebuilt
Linux suite. Each selected L6 and L9 matrix still gets its own process.
The terminal gate checks every expected partition name and its conclusion on
the current attempt.

The `fixed_core` indices identify whole groups that the two Linux realization
jobs compile but leave to the default owner run. Their owner processes require
explicit root selection. Both an unpinned launch and opening default roots
abort such a process, including isolated matrix processes. The close-retry
fixture uses both supplied and service-owned roots. Its `native_selected`
group runs on core, direct and lockstep alongside the existing mode-sensitive
checks. Explicit local realization runs retain their whole group selection.

`zig build check` derives both inventories from `native_owner_tests.zig` and
`workspace_programs.zig` under `test/protean` and the Zig files they import.
It checks each partition and compares the derived test names with a compiled
fixture. The hosted `authoring` and macOS `native` lanes run this check.

The `native` and `downstream` build jobs each upload a small build-identity
file. The terminal gate requires the independently built downstream product's
program, application-assets, dependency, compiler, target and backend
identities to match the product. Full local qualification makes the same
comparison within one run.

The one-day build handoff contains the product and release archive.
`Run / native` checks a private copy against the downloaded archive's SHA-256.
It checks the inventory and file contents on that copy, runs its installer,
compares the installed runtime's complete manifest and retained executable,
then runs smoke and both placement checks using the installed runtime and
extracted adaptive program. It records the unchanged archive's SHA-256.
Only after every stage, job and downstream identity comparison succeeds does
the terminal job recheck those bytes and retain the Linux archive for 14 days.
For release use the successful terminal job's commit, attempt and digest.
Local qualification packages the macOS product using the same contents.
On macOS, selecting `--group native-build-and-tests` with
`PROTEAN_PRODUCT_IDENTITY` or `PROTEAN_PRODUCT_ARCHIVE` also selects the
ahead-of-time product build. In `--prebuilt` mode the archive is an input.

## Self-hosted fallback

When none of a hosted run's jobs received a runner or ran a step, the
[fallback workflow](workflows/fallback.yml) runs on the Mac's self-hosted macOS
runner. If the branch still points at that run's commit, it dispatches the
[macOS fallback workflow](workflows/macos.yml). It ignores manual dispatches and
runs from other repositories. `workflow_run` uses the workflow from the default
branch. Dispatch the macOS workflow manually to cover a hosted queue that never
starts.

The macOS workflow runs six lanes on the self-hosted runner, one job each and
one at a time (`max-parallel: 1`), then a terminal `macOS fallback` job that
requires all six. The native, storage, downstream and realization jobs must finish
within 600 seconds of each lane's start under the 2026-11-26 budget. The
`promotion` lane builds the one-entry AOT promotion proof. The 2026-12-05
budget for that job and its qualification deadline are both 5,400 seconds.
GitHub stops a runaway promotion job after 100 minutes and other lane jobs
after 20 minutes. The budget step measures elapsed time. A job that times
out before qualification finishes has an incomplete result. A lane job also spends time on the runner before its first
step, which a 10-minute timeout left too short for a lane that finished close to
its budget. The stage budgets apply to the hosted workflow. The `lanes` list in
`tools/native/qualification_groups.json` records the six fallback selections
and the Linux lanes of local full qualification.

| Lane | Groups | Checks |
| --- | --- | --- |
| `native` | `tigerstyle`, `tigerstyle-integration`, `native-build-and-tests`, `native-smoke`, `native-placement`, `realization-placement`, `concurrency`, `ahead` | TigerStyle and its runner tests; authoring, the bundled-Clang witness, baseline-CPU SHA-256, the HTTPS endpoint and the realization laws; one build of the LLVM product with the packaged core compiled ahead of time; the product smoke; placement on the default realization and launched with `--kosmos-realization direct`; the plan, runtime-switch and job-provider tests; the ahead-of-time certification checks. |
| `storage` | `storage` | Native runtime units, including Apple-specific durability tests, core process-death recovery and the default power-cut workloads. Requires uv and the system C compiler. |
| `promotion` | `promotion` | The one-entry AOT promotion proof. |
| `downstream` | `downstream-identity` | The downstream consumer built from fresh sources and its identity comparison with the product. |
| `realization-direct` | `realization-direct` | The hosted lane's build and run in one job: the owner-realization test executable and the recovery probe built with `-Dtest-realization=direct`, then the kill/reopen recovery fixture and the owner groups. |
| `realization-lockstep` | `realization-lockstep` | The same with `-Dtest-realization=lockstep`. |

The macOS fallback runs the full realization group selections, including the
certification fixtures, as well as the owner laws, crash recovery and placement
checks. Full local qualification on macOS runs the same six lanes in this order with their fallback deadlines.
The first lane's deadline counts from `zig build` start. The native lane runs two
Zig build commands with up to four jobs each. After setup and ahead-root
preparation, one branch starts the packaged-core product and ahead tests. The
other runs TigerStyle and its runner tests, then builds the authoring, hash,
HTTPS and realization-blind checks. It compiles one default-core LLVM owner
test executable for the law and concurrency groups. Each branch starts its
dependent tests when its build finishes. Both share the lane deadline and a
failure cancels the other branch.

In the fallback, the native job passes its six-field product identity directly
to the downstream job in the same run. The downstream job executes
`zig build qualify -- --group downstream`, builds and exercises the independent
consumer from fresh sources with up to four build jobs, and compares its
identity with the native result before checking its clock. Full local qualification
compares against the native lane's product in the same workspace. Running `--lane downstream` by itself
also builds the reference product. Each realization lane builds its test
executables, runs the recovery fixture and runs its owner groups on the same Mac.

The laws are the `laws` group: `laws-tests` compiles only the root-execution
law tests of the owner task suite, and `laws` runs them in five groups, each
its own process. The macOS native lane uses the same five law groups and four
concurrency groups with its shared executable. The law group that imports the
owner suites runs the common unnamed test once. The runner executes up to
four groups at a time. A failing law prints `law failed with
error.NAME` before the runner's `Failed Zig test NAME` line, so a law failure is
distinguishable from a compile, runner or environmental failure, which reports
no law. The tests and the realizations they drive:

- On core, direct and lockstep: transcript agreement with the quantum-zero
  reply under cancellation, terminal results and rejection (`root publications
  agree`); resident handoff and serialization counts (`direct root turns hand the
  resident`); drive faults and the post-drive fence (`root drive faults`); legacy
  outer capsules, parked from a root on a runtime the owner selected, finishing
  on the core under a core, direct or lockstep home (`legacy outer operations
  finish`); the launch selection (`launch realization selects the service`);
  generated executor walks over all three forms (`executor transcripts agree`);
  a root's origin decided by its image as well as its runtime (`executor origin
  follows`).
- On the realization `-Dtest-realization` selects: seeded workloads whose cuts
  depend on the quantum (`generated root workloads`).
- On a direct source with core and direct destinations: park, export and
  placement without an outer operation, import re-observation on the core and its
  allocation failures (`direct turns park`).
- On direct only: the fallback detector (`undeclared core-only`, all three tests),
  declared core episodes (`declared core episode`, `declared controller
  realization`) and a handed program turn pumping on the core under a direct
  home (`handed program turn pumps`).
- On the core only, pinned, with the task's next turn begun as the scheduler
  would begin it and handed to Kosmos as `Root.retainTurn` hands a program turn
  before it is stepped, so that it is pumped in base steps: microprogress,
  outer-capsule mobility and the eight-turn burst (`controller microprogress`,
  `controller outer capsule`, `resident computation yields`).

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

`tools/check_kosmos_calls.sh` allows `Driver.outerRevision` to read the
resident revision under a Kosmos lease. The read allocates no memory.
After a successful advance submission the driver subtracts the submission's
one revision to recover the origin. This includes any plan adoption before
submission. The driver also reads the revision before publishing a completed
advance and when measuring a refusal.
A root changing evaluators
passes the turn's checkpoint floor to its replacement driver. For a ready
driver this is the stored floor. An advancing driver reads the resident revision.

`Driver.turnRevision` measures progress from the checkpoint the turn would
restart from. Roots, work and controller residuals use it for a refusal
without a pending capsule. Before handoff the position is the checkpoint
floor, at least one. At handoff the driver records how far the live resident
is already above that starting position. Subtracting this offset on later
reads counts progress made in the turn even when the resident served earlier
turns. Once the pump reaches a cut, a zero-quantum publication can adopt
a plan before its transaction begins. Adoption adds one revision even if
publication rolls back. Each committed observation exchange adds two,
one for submission and one for execution. The driver counts complete
exchanges since the first publication attempt and excludes the single
adoption revision. It keeps this position through a scheduler refusal.
The next accepted begin or revision acknowledgment clears it.
A pending capsule supplies its own revision and provenance. Its operation
stores the resident revision at handoff. A driver restored from the capsule
keeps that origin and the absolute revision history with zero offset.
Each refusal stamp records both a revision and its origin in the same frame.
A later suspension must increase both the revision and the distance from
the origin. Raising the restart floor cannot earn progress by itself.

The other calls permitted outside the driver's refusal wrapper have specific
owners and timing.

- `Driver.startPrepared` and `Driver.restoreCapsule` construct a driver before
  it has an armed attempt. Restoration calls the host returned by
  `kosmos.recordingHost` and propagates failure before installing the resident.
- `adoptCall` runs inside `moveCall` or from `adoptSlot`, which defers failure
  to the next call's refusal. `arm` and `pairOf` run before the attempt is armed.
- `drop` and `readExecutingPair` construct the refusal. A transient pair read
  preserves the drop. During settlement, an allocation failure in `take` drops
  the capture and makes the refusal transient. For a live, owned driver mid-turn,
  `progressPair` also uses `readExecutingPair` when no saved pair applies.
- `certified` runs after publication hands off or clears the attempt.
  `tearDown` runs after `end` clears it. Retirement checks the outer revision
  of a checkpoint or capsule ticket against the resident. If plan adoption
  advanced the revision before a failed publication, retirement obtains the
  current cut from Kosmos. A current ticket still transfers without allocation.
- `realization`, `description` and `rewritten` read the leased resident without
  allocating. `Root.realize` reads the runtime artifact identity without allocating.
- `injected` supplies the refusal test hook. `observeStatistics`, `retiring`,
  `runtimeBinding` and `statistics` serve the test witness.

Scheduling, admission, lifecycle, workspace and recovery code give each turn's
`root_turns.request`, or for admission's first publication
`root_turns.admission` (no control, quantum 0), to `Root.begin`, which only
records it: it calls nothing in Kosmos and frees nothing. `Root.step` hands it
on by facts that are the same on every form: the root's origin and whether the
turn was already handed to Kosmos. One function, `originOf` in `driver.zig`,
which other code reaches as `Roots.origin`, derives the origin from the root's
image and runtime against the roots' packaged program:
the packaged image on the packaged runtime is a program root, anything else a
selected root. `Roots.start`, `Roots.startSelected`, `Roots.restore` and every
committed `Root.realize` take the origin from it, and so does lifecycle's
`programRoot`, which decides how a task's root is reopened after a park or
eviction, so a live root and its reloaded self always have the same origin. A
`Roots.startSelected` given the packaged pair starts a program root on the
packaged program, and a selected root realized to the packaged runtime becomes a
program root at once. A requested turn of a program root first returns home
from its current state if its resident left its home realization, then goes to
Kosmos as one publication on whatever resident it has, the core included; a step
runs the whole turn, bounded by the guest quantum. Every other turn, a selected
root's or one already handed to Kosmos (restored mid-turn or retained), is
handed with `beginAdvance`, pumped in base steps to its cut and published, on
the core, on every form. `Root.complete` is `Root.begin` and the whole turn in one call; it
pumps with an unbounded base-step budget. A completed turn returns only its
outcome and checkpoint. Reuse is decided inside the executor: lifecycle reuses a
root by task and revisions alone. The executor declares the core episodes its
own core-only calls open; `UndeclaredRealizationFallback` remains for a
conversion it did not declare, and `Root.step` and `Root.retainTurn` report it
before they hand a turn, and `Root.parkCapsule` and `Root.realize` before they
declare their own episode.

The executor's boundary is behavioural. For the same calls in the same order it
returns the same values, the same errors and the same pending flag on core,
direct and lockstep: `Root.step` returns null, and `Root.awaitingPublication`
reports a ready cut, only for a pumped turn, and `Root.retainTurn` retains a
pending turn with its progress, the same way on every form. The executor copies
no Kosmos state and emulates no Kosmos mechanism on any form; the rules that make
this hold depend only on facts that are identical on every form:

- A failed step returns its error and leaves the turn where Kosmos left it, on
  every form; a failure after publication discards the resident instead. A
  failed publication leaves a program root's turn requested, since Kosmos rolls
  a failed publication back. A pumped turn stays requested when `beginAdvance`
  fails, advancing when a pump fails, and at its cut, awaiting publication, when
  its publication fails. Each mechanism is the same Kosmos mechanism on every
  form. Both `Root.retainTurn` and the controller's `retainRootOperation`
  use `Root.prepareRetention` and agree on the turn after a failure.
  The controller uses `Driver.Retained.fromRoot`, which retains the capsule,
  reads the runtime and copies the certification evidence. The controller
  stores the control and quantum used to begin or restore that turn.
- `Root.retainTurn` rebases a requested turn of a program root onto a fresh core
  resident of the roots' packaged program at the root's current cut and hands it
  there, so its capsule is the same bytes in every form, whichever resident the
  root had; a selected root's requested turn is handed where it is.
  `Root.realize` rebases a program root the same way before it switches the
  runtime, takes the expected binding itself and gives its publisher only the
  source and target capsules; a committed switch sets the origin from the target
  runtime. `Root.runtimeBytes` returns the same bytes in every form.
- `Roots.restore` takes no origin: a capsule of the packaged program restores as
  a program root, any other onto the core as a selected root, on every form.
- `Roots.close` refuses with `UnfinishedSession` while any root it started,
  restored or realized is not yet destroyed, on every form, so no root outlives
  the storage it points to; the roots count their roots themselves and do not
  infer them from the residents of any program.
- A turn's work is bounded by its quantum, which Kosmos applies on every form: no
  turn does more guest work than its quantum allows. The executor adds no
  base-step or work cap of its own.
- A terminal root, whose last outcome was completed, failed or cancelled,
  answers a turn by the mechanism of its kind, with no executor rule,
  identically on every form. A program root's requested turn is published: with
  no control Kosmos republishes the terminal outcome and checkpoint and ends the
  turn, and any other control fails with `InvalidState`, leaving the turn
  requested. A pumped turn with no control and zero quantum runs the Kosmos
  observer again. A short pump may leave the observation pending. It does zero
  guest work and republishes the same terminal outcome and checkpoint with the
  same guest revision and a fresh generation. Any control or positive quantum
  on a pumped turn fails with `InvalidState` at `beginAdvance` and leaves the
  turn requested.
- A root returns home at the first step of its next requested turn. A turn that
  was retained before it was stepped finishes on the core, and its root returns
  home when the following turn is first stepped.
- A `Turned` stays valid until the root's next `step`, `complete`, `retainTurn`,
  `parkCapsule`, `realize`, `retire`, `close` or `destroy`, on every form.

The boundary does not hide the form from every observer. These residuals are
accepted:

- Allocation. A program root's publication runs on its own realization, so the
  service allocator sees different allocation counts in each form, and a failure
  injected by allocation count can hit a different call, and return a different
  error, in each form. A selected root and a handed turn run on the core in every
  form and see the same counts. Statistics attached through the witness do not
  follow a resident the executor replaces.
- Puns. `@ptrCast` of a `*Root` onto a native struct that mirrors the root's
  storage reaches its driver, and through the driver's storage its resident and
  that resident's realization; a pun of the roots onto a public type with a
  realization field, such as `Status`, reads unrelated bytes, since the roots'
  storage holds no realization.
- Pacing. A program root's turn on the core is no longer sliced into base steps:
  each step runs the whole turn, bounded by the guest quantum of at most 256
  guest transitions, as on every other form.
- The launcher. `run` in `runtime/native/host.zig` takes the launch module as its
  comptime `Launcher` parameter, so native code there can read
  `Launcher.product_realization`; it reads it only for `describe-build`.
- Handles. The outward table checks the results of `Root` and `Roots`, and
  forbids returning `*Driver` outside `core_only`: `Root` no longer exposes
  `driverOf`, while `Roots.reference` is marked `core_only` for the separate
  reference driver used by import validation (whose public calls include
  `Driver.drive` returning `Driver.Publication`).
- Coverage. PAREDROS's R2 drives only the core in its qualification.

`runtime/native/executor.zig` checks the result types at compile time: every
public function of `Root` and `Roots` must appear in its table with exactly the
declared result; optional and boolean results are restricted to the declared
`pending` entries (`step`, `stepped`, `awaitingPublication`, `attemptOpen`,
`hasActiveAttempt`, `needsReopen`, `live`, `rejected`, `settling`, `progressPair`,
`custodyKey`, `slotKey`); and
no non-`core_only` declared result may contain a realization, `Driver`,
`Driver.Segment`, `Driver.Publication`, a runtime binding, a capsule receipt or
statistics (`Roots.prepare`, `Roots.deriveProgram`, and `Roots.reference` are
marked `core_only` because their realization is the core by construction). On
certified executions, `Turned.certified` (including `Certified.executor`) is
the certification-boundary observation populated for eligible rewritten core
execution and absent on direct execution, while application outcomes,
checkpoints, capsules, errors and turn-pending progression agree across forms.
The law `executor outward values agree` drives core, direct and lockstep roots
through the same calls and compares every value they return: the admission cut,
the retained capsule, control and quantum, the cut of the root restored from
that capsule, the runtime bytes, the preparation's realization, the realization
decision with its source and target capsules, the next two cuts and the outer
revision after publication, retention, restoration and refusal. The
certified-transcript test in `test/protean/executor_transcripts.zig` verifies
that certified executions agree on application outcomes, checkpoints and
capsules across core, direct and lockstep while emitting `Turned.certified`
only for eligible rewritten core execution.

The law `executor transcripts agree` (`test/protean/executor_transcripts.zig`)
generates walks over one root at a time and runs each walk on core, direct and
lockstep roots launched on the same image. Its operations: start a program root,
or a selected root on a runtime compiled with storage hooks rather than the
packaged one; restore the latest capsule retained earlier in the walk, the
origin of which `Roots.restore` derives; begin with no control, `resume_yield`,
a reply or a cancellation at quantum 0, 1 or 256; step or complete with the
output allocator failing from index 0, 1, 2 or 3, or the root's own allocator
failing from such an index when the root is selected or its turn was handed to
Kosmos, or nothing failing; retain the turn; read the runtime bytes; realize the
packaged or the foreign runtime with a publisher that commits or rejects; ask
whether a cut awaits publication; reload the root as a park and a later reopen
do (a begun turn is retained and the root restored from that capsule, any other
root started again with `Roots.startSelected` on its current runtime from its
last published checkpoint, or from its arguments before its first publication);
close the roots, which the walk then launches again; and retire. A step pumps
512 base steps, so an admission takes two steps and a turn about four, and a
failure lands while the turn is requested, advancing or at its cut; a walk
continues past completion and cancellation. The law keeps its own model of a
root's kind, independent of the executor: a root on the packaged runtime is a
program root and any other a selected root. For each walk it requires:

- every value, error and pending flag, in order, including each retained capsule
  and each realization's source and target capsules, to agree on core, direct
  and lockstep;
- on each form, a retry of each failed step (the step again) or completion (the
  turn begun if it was not and finished with an unbounded base-step budget) to
  reproduce the transcript of the same walk without failures;
- on each form, with every step finishing its turn, the cut view of the
  transcript at 512 base steps per pump to equal the one at 65,536. The cut view
  keeps every outcome, checkpoint, error and pending flag, every realization
  decision and each retained turn's control, quantum and readiness, and drops the
  bytes of every capsule, retained or a realization's source or target, so this
  law does not see a capsule field other than the progress meter that came to
  depend on the pace; the first law compares those bytes across forms;
- on each form, with every step finishing its turn, the cut view of the walk to
  be the same whether each reload evicts and reopens the root or only retains
  its begun turn and keeps the root, apart from the reload's own entries. A live
  root and its reloaded self therefore answer every later call alike; capsule
  bytes are left out because a reopened root records a new initial input and
  revision history;
- a terminal root to answer by the mechanism of its kind, as stated above;
- on each form, the roots never to close while a root they started, restored or
  reopened is not destroyed. This law is checked on each form alone, since every
  form could agree on such a close.

Each lane runs a fixed share of the law, sized from the lane's 600-second budget
and the measured cost of a walk. Every lane first runs the pinned walks at both
base quanta: the shortest failing prefixes found on 1a7f3d6, on 2b8d980 and by
re-injection, 15 walks. The `realization-direct` lane then runs every walk of up to three
operations whose first starts a root, over an alphabet of 38 operations (every
kind, six representative requests, every step fault and four completion
faults), 2,966 walks at 512 base steps. The `realization-lockstep` lane and the
core `laws` group instead run 768 walks of up to twelve operations drawn from
every request and fault, seeded by the lane's test realization and alternating
between 512 and 65,536 base steps. These counts hold for LLVM builds. A test
binary built by Zig's self-hosted backend, as the hosted Linux x86-64 lanes
build theirs, runs the exhaustive walks of up to two operations (78 walks) in
the direct lane and 64 seeded walks in the others (see the self-hosted
measurements below). `-Dexecutor-walks=N`
replaces a lane's seeded count; `-Dexecutor-walks=10000` is the 10^4 diagnostic,
which no lane runs. The law is a test group of its own, so its time overlaps the
other groups'. A failure prints the seed, the base quantum, the law, the
shortest failing prefix and both transcripts of that prefix, once per kind of
divergence, and every failing pinned walk.

The plan was sized from measurements at `-Doptimize=safe` on the 12-core Mac
(LLVM). A full `zig build qualify` of candidate 9e0be58, an earlier revision of
the Kosmos 9.4.0 port built against Kosmos 225b8b3, started with an empty local
cache so that every lane compiled all of its binaries, measured: the
`realization-direct` lane ran the law in 66 seconds (15 pinned walks 1.9 s, the
2,966 exhaustive walks 63.9 s, 22 ms each) and the whole lane in 430 s, 170 s
inside its 600-second budget, at one-minute loads of 3.7 to 5.7; the
`realization-lockstep` lane ran it in 68 s (768 seeded walks in 66.1 s, 86 ms
each) and the lane in 443 s, 157 s inside the budget, at loads of 3.5 to 7.4;
the `native` lane, whose `native-build-and-tests` group includes the core `laws`
group, ran it in 74 s (768 seeded walks in 71.3 s) and the lane in 433 s, 167 s
inside the budget, at loads of 2.0 to 15.7 while another build ran. On the
candidate before the port, the lane figures of 455 and 443 s were taken with
the adaptive and recovery-crash binaries already cached; its fully cold runs
took 453 s (direct) and 466 s (lockstep). Load moves these figures: on
the previous candidate, while other builds raised the load to 23 and to 57, the
lockstep lane took 466 s with its law at 77 s and the `laws` group 354 s with its
law at 122 s. Each lane's test step
took about a minute: the law's group overlaps the owner groups, whose longest
tests (`legacy outer operations finish`, `direct root turns hand the resident`)
take 61 to 63 s. In an Apple container running Linux aarch64 on four virtual
CPUs (LLVM), the owner task binary compiled cold in 485 s and its 72 tests passed
in 123 s, with the law, then still in a shared group, running the direct lane's
walks and 256 seeded walks: pinned walks 1.5 s, exhaustive walks 24 ms each
(70.9 s for 2,966) and seeded walks 93 ms each. There the direct lane's share is
72 s and the lockstep lane's about 73 s, computed from the per-walk cost rather
than measured, near the 68 s of its longest other group.

Self-hosted x86-64 test binaries run in an Apple container (linux/amd64 under
Rosetta, four CPUs). Built for baseline x86-64 and measured there on the shared
Mac at load 20 to 100, the self-hosted law share took 77 s with
`-Dtest-realization=direct` and 171 s with lockstep. The rest of the owner suite
ran 7 to 94 times slower than its LLVM build on the Mac: large-buffer
comparison, software SHA-256 and `@memset` compiled by the self-hosted backend
are 40, 21 and 15 times slower than LLVM's in the same container, and the tests
that move large results are the slowest. `legacy outer operations finish` took
740 s and `direct root turns hand the resident` 685 s there, against 63 to 77 s
under LLVM; both spend most of their time replaying recorded turns through the
core, whose encoded collections are indexed by scanning from the start.

The two paragraphs and the table below were measured with the previous version
of the law (37 operations, 2,814 exhaustive walks, no reload or close, and a
restore check that `Roots.restore` no longer needs) and are kept as its record.
On 1a7f3d6, a scratch copy with the law and a base-quantum setter added fails
it: 234 walks fail among the 4 walks pinned from it (each run at both base
quanta), the 2,814 exhaustive walks and 10^4 seeded walks. The kinds of
divergence, each with its shortest prefix: a program root's step on the core
returns pending where direct and lockstep publish (`start(program) begin(none,0)
step(none)`, expected pending, got progressed); the core refuses a published
terminal turn with no control (`start(program) complete(cancel,256)
complete(none,0)`, the terminal law) and answers `InvalidState` where direct
republishes the completed outcome (`start(program) complete(none,256) retain
complete(resume_yield,1,root3) complete(none,256,out1)`); a failed step after a
committed foreign realization reverts the core to the packaged runtime
(`start(program) complete(none,256,out0) realize(foreign,committed) step(out0)
awaiting`, not awaiting on the core, awaiting on direct and lockstep); and the
core's revert makes a selected root's retry progress where the failure-free walk
is pending (seed 5274, a retry law failure on the core).

Re-injected alone on scratch copies of 169dde1, each change below fails the
law; the counts are the failing walks among the 2,814 exhaustive and 10^4
seeded (core lane seeds), the first failure is the exhaustive walk or the seed
and base quantum that found it, and the prefix is the shortest found:

| Change | Exhaustive | Seeded | First failure | Shortest failing prefix |
| --- | --- | --- | --- | --- |
| a committed foreign realization leaves the root a program root (round 8's state that outlives a realization) | 0 | 37 | seed 674, 512 | `start(program) realize(foreign,committed) complete(none,256,root1) runtime` |
| a program root's requested turn goes two-phase when its resident is on the core (1a7f3d6's dispatch, behind rounds 5 to 8 and the terminal finding) | 42 | 197 | exhaustive | `start(program) begin(none,0) step(none)` |
| `Root.begin` hands a program turn to a core resident (68d4541's B4) | 386 | 1,472 | exhaustive | `start(program) begin(none,0)` |
| `Roots.restore` admits a foreign capsule as `Origin.program` (68d4541's B2) | 0 | 28 | seed 323, 65,536 | `start(selected) realize(foreign,committed) begin(none,256) begin(reply,256) retain restore(program)` |
| `Root.retainTurn` skips the rebase on a core resident (round 7's form-invariant retention) | 0 | 17 | seed 111, 65,536 | `start(selected) begin(cancel,1) start(program) complete(none,1) retain begin(none,0) awaiting retain` |
| publication with quantum 256 off the core (round 5's `inpub`) | 135 | 733 | exhaustive | `start(program) complete(none,0)` |
| admission with quantum 1 off the core (round 5's `adm`) | 135 | 516 | exhaustive | `start(program) complete(none,0)` |

The foreign capsule restored as the program diverged across forms only after its
root returned home, and no exhaustive or seeded walk reached that: the previous
law's restore check caught it; `Roots.restore` now derives the origin, so the
change can no longer be written. 68d4541's B1 (a failed step left advanced on
the core) and B3 (the core-only pump bound) have no meaning here: no program
turn is pumped and no bound remains. The shortest prefixes are the pinned walks.

On 2b8d980, the previous head, a scratch copy with this law, whose restore passes
the origin that head still took, fails 8 of its 28 pinned runs (four walks at
both base quanta) and 76 of the 2,966 exhaustive walks, in three kinds. The
roots close under a selected root they never counted (`start(selected) close`).
On the core only, they close under a restored program root that has finished its
turn and the next (`start(program) begin(none,0) retain restore step(none)
step(none) complete(none,256) close`), where direct and lockstep refuse because
the root rehomed onto their program; the law stops there, before the core's
next `Root.retire` would read the freed storage. And a selected root realized to
the packaged runtime stays selected and refuses a terminal turn with no control
(`start(selected) realize(packaged,committed) complete(cancel,256)
complete(none,0)`, and the same walk with a reload after the realization).

Re-injected alone on scratch copies of this branch, each change below fails the
law. The counts are failing runs among the 28 pinned runs of the 14 walks pinned
before the third change's prefix was, the 2,966 exhaustive
walks and 2,000 seeded walks with the direct lane's seeds, and the prefix is
the shortest found:

| Change | Pinned | Exhaustive | Seeded | Shortest failing prefix |
| --- | --- | --- | --- | --- |
| `Root.realize` leaves a selected root selected when it commits the packaged runtime (round 9's live and reloaded origins) | 4 | 0 | 1 | `start(selected) realize(packaged,committed) complete(cancel,256) complete(none,0)` |
| `Roots.close` decides from the packaged program's residents (round 9's close under a live root) | 4 | 75 | 176 | `start(selected) close` |
| a program root rebases onto its resident's own program, as before this round | 0 | 0 | 10 | `start(selected) realize(packaged,committed) complete(reply,256) complete(none,0,root0) step(none) step(root0) complete(resume_yield,0) realize(packaged,committed)` |

The third change is how this round's first version failed: once a root realized
to the packaged runtime is a program root, a rebase onto the program its
resident came from restarts it on the foreign runtime on the core, while direct
has already rehomed it. Its prefix is now pinned, so every lane catches it.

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
step, which happens only for a pumped turn longer than one pump and the same way
on every form; it could open other roots, on the build's default or a chosen
realization, and observe the same on them. Nothing it receives carries a
realization or a default.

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
cancellation is pending and the occurrence is ready, awaiting, unsent, refused
outside cleanup, or absent, and `resume_yield` after a yield, otherwise `none`)
and whether a cancellation is pending. A refused request during cleanup still
needs its answer, so the committed exit in the checkpoint rules out a turn.
For every turn the law requires that the control and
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

An ARM64 Darwin cross-build on Linux can check compilation and linking.
The native tests select host modules when the target OS or architecture
differs from the host. A Darwin target flag on the Linux owner job would
therefore still exercise Linux. The macOS lane runs the executable to read
its own identity, verifies the Mach-O signature and linkage, exercises
placement under the sandbox, and tests Apple-specific SQLite and full-sync
behavior on the native host.

The fallback is a separate workflow and check, so it never replaces or hides a
hosted result. Only Linux x86-64 defines the `owner-tasks` and `workspace-general`
qualification groups. The macOS fallback omits those full suites and the direct
backend. The standalone `zig build check-workspace-runtime` runs outside both
qualification workflows. The runner keeps a persistent cache directory, advertised as
`PROTEAN_CI_CACHE`, for Zig's global and local caches. It executes the
dispatched commit directly on the Mac as its owner. A run with an empty cache can
exceed its budget. Its checkout sets `set-safe-directory: false`: the
runner user owns the work tree, so git needs no `safe.directory` entry, and
writing one would go through the copied global git configuration, which on this
runner is a symlink into the owner's dotfiles.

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

`tools/native/qualification_groups.json` records the macOS lane times under
`measured`, and `zig build qualify` prints the record when it starts a lane or
group. The cold figures were measured with `zig build qualify -- --lane NAME` at
7ae8d0b on a 12-core Apple silicon Mac shared with other builds, at load
averages of 8 to 18; `downstream` found the product the `native` lane had just
built and built the consumer from fresh sources. Cold means the lane compiled
the candidate's binaries and warm that they were cached. The warm figures come
from earlier candidates and were not measured again.

| Lane | Cold | Warm |
| --- | --- | --- |
| `native` (its `native-build-and-tests` group) | 551 s (447 s) | 98 s (72 s) |
| `downstream` | 338 s | 206 s |
| `realization-direct` | 298 s | 80 s |
| `realization-lockstep` | 334 s | 87 s |

Under heavier load a cold lane does not fit: at load averages of 30 to 72 from
other builds, `native`, `realization-direct` and `realization-lockstep` each
reached their 600-second deadline while still compiling.

Hosted runs 46686563512 and 46688726227 measured the split at 03698ef1. Each
job is timed from its start on the runner to its end; the longest work is the
qualification group that dominates it.

| Job | Run 46686563512 | Run 46688726227 |
| --- | --- | --- |
| `Build / native` | 343 s, `product` 286 s, EPYC 9V45 | 465 s, `product` 379 s, EPYC 9V74 |
| `Build / downstream` | 364 s, `downstream` 293 s, EPYC 9V45 | 644 s, `downstream` 553 s, EPYC 7763 |
| `Build / direct` | 168 s, `direct-product` 93 s, EPYC 9V74 | 163 s, `direct-product` 92 s, EPYC 9V74 |
| `Build / laws` | 121 s, `laws-tests` 63 s, EPYC 9V45 | 167 s, `laws-tests` 87 s, EPYC 9V74 |
| `Build / realization-direct` | 173 s, tests 91 s, EPYC 9V74 | 208 s, tests 114 s, EPYC 7763 |
| `Build / realization-lockstep` | 211 s, tests 114 s, EPYC 7763 | 185 s, tests 103 s, Xeon 8370C |
| `Build / authoring` | 159 s, `authoring-https` 80 s, EPYC 9V45 | 159 s, `authoring-https` 78 s, EPYC 9V45 |
| `Run / native` | 88 s, smoke and placement 7 s, Xeon 8573C | 82 s, smoke and placement 6 s, Xeon 8370C |
| `Run / direct` | 80 s, `direct-smoke` 10 s, EPYC 7763 | failed after 129 s, Xeon 8573C |
| `Run / laws` | 285 s, `laws` 220 s, Xeon 8370C | 318 s, `laws` 245 s, EPYC 7763 |
| `Run / realization-direct` | 239 s, recovery 25 s, owner groups 149 s, Xeon 8573C | 290 s, recovery 31 s, owner groups 192 s, EPYC 7763 |
| `Run / realization-lockstep` | 349 s, recovery 39 s, owner groups 241 s, EPYC 7763 | 316 s, recovery 35 s, owner groups 217 s, EPYC 9V74 |
| Build stage | 367 s of 900 | 648 s of 900 |
| Run stage | 200 s of 600 | 0 s of 600: every run ended before the last build |
| Whole run, gate included | 575 s | 657 s |

The second run's downstream build on an EPYC 7763 took 553 s, more than the
480 seconds the consumer build had before the split. Its `direct-smoke` failed
the same way it has failed before the split, on main at 31db122f and on #80 at
337e6f7f: about 38 seconds into the smoke, the direct product's `validate`
exits 74 with nothing on stderr, where a passing smoke takes 7 to 11 seconds.
Every job now prints whether its CPU reports `sha_ni` and `avx2`, which the
product's SHA-256 dispatch requires, and the smoke prints the signal, error and
output of a failing `validate`.

Before the split, hosted run 46521774410 at 7ae8d0b, a single 600-second stage,
took 554 seconds: `native` 522 s with the LLVM product 435 s, `downstream` 541 s
with its group 463 s, `laws` 470 s, `realization-direct` 317 s,
`realization-lockstep` 425 s, `direct` 244 s and `authoring` 214 s, on AMD EPYC
7763, AMD EPYC 9V74 and Intel Xeon Platinum 8573C runners.

## Coverage deliberately reduced

Required verification is the essential set above. The realization lanes run the
owner laws and certification that depend on the test realization, and crash
recovery, on direct and lockstep; the laws that compare the three forms run once,
in `laws`. The ordinary native task owner tests and the adaptive owner suite no
longer run on direct or lockstep in CI or `zig build qualify`. Compiled by the
self-hosted backend, measured as above, the ordinary owner tests needed about
500 s of test time on direct, and the adaptive suite 1,482 s on direct and
3,417 s on lockstep with single tests up to 580 s, which no 600-second hosted
lane holds. They remain diagnostics: `zig build check-native-owner-tasks` or
`check-native-owner-adaptive` with `-Dtest-realization=direct` or `lockstep`.
Self-hosted test builds also drive `legacy outer operations finish` and `direct
root turns hand the resident` over 1,024-operation images instead of 4,096; LLVM
builds, as on macOS, keep 4,096. Measured as above, the two laws took 114 s and
88 s instead of 740 s and 685 s.

The hosted core lanes run the complete native task-owner and general workspace
suites. Storage qualification also takes the native runtime units and core
crash probe from owner support. The remaining owner support checks, adaptive
and projection suites, source-oracle correspondence and the recurrence
driver's capture/SIGKILL/reopen witnesses remain local diagnostics. Their build
steps include `check-native-owner-adaptive`, `check-native-owner-support`,
`check-workspace-semantics` and `check-recurrence-driver`.

The historical retention diagnostic is local: run
`test/protean/workspace_runtime_retention.mjs` with a baseline and a candidate
executable, such as the retained `native` product. CI restores no compiler
caches; every build job compiles from source, and every run job uses only the
builds of its own run attempt. Across runs CI restores only the authenticated
dependency archives described above.

Earlier reductions remain in force. The required native smoke does not run the
extended controlled-provider, captured-record/archive, held-inbox or
signal-cancellation suite, or the complete offline authored demo; explicit
extended diagnostics still include them.

## Local feedback

### Replaying lifecycle histories

The native tests run fixed histories on every invocation. To add a local
history, set `PROTEAN_HISTORY` to `family,steps,plan` for the suite containing
that family. These examples add a peer schedule and two cleanup walks.

```sh
PROTEAN_HISTORY=queue,4,x000400 zig build check-native-owner-tasks -Dnative=true
PROTEAN_HISTORY=workspace,12,1270 zig build check-workspace-general -Dnative=true
PROTEAN_HISTORY=guest,12,8 zig build check-workspace-general -Dnative=true -Dworkspace-group=execution
```

The owner suite covers `owner` (admission and deferred work), `accounting`
(publication credit), `queue` (two services), `placement` (controller moves),
`joint` (remote child and delayed reports), `realization` (interrupted turns),
`root_cancel` (cancellation before or after denial, including a profile change),
`held_cancel` (cancellation before or after a certification hold),
`restart_cancel` (fencing, restart and loss of the resident) and
`shutdown_cancel` (repeated shutdown during child cleanup with a parent reply due).
For the first three cancellation walks, depth bounds the reopen count
from one to seven. A cancellation received while the original root
operation is pending counts as one reopen. For `shutdown_cancel`, depth
bounds the number of pumps between shutdown requests to less than the
depth, with zero pumps at depth zero.

The workspace suite covers `workspace` (sibling cleanup), `guest`
(controller succession), `preview` (cleanup during replacement), `cuts`
(guest progress under operator-approved runtimes), `ordinary` (adoption
before cleanup), `resumption` (resume during adoption) and `membership`
(workspace reads during cleanup).
Leave the variable unset for qualification.

The `cuts` walk installs a controller that can make another request in
cleanup. At depth two, seed 6 limits execution to one guest step and seed 1
returns after accepting each reply. Both exercise a gap between the reply
and the next request. Seeds 2 and 0 exercise a runtime that ignores or
declines cancellation. The predecessor must keep and answer the request.
For example, run `PROTEAN_HISTORY=cuts,2,1` with the workspace command above.

At depth one, `ordinary` varies a refused cancellation, a ready or unsent
request and a restart before resuming the predecessor. Seed 2 exercises
ignored cancellation with an unsent request. The `membership` walk at depth
one covers a rejected lookup (seed 112) and a wait that handles the missing
view (seed 111). Both acquire the view after the request and replay the
earlier observation. Use `all` to include the corresponding ordinary reads.

The `resumption` walk resumes a ready or unsent request during preparation
or after the successor finishes booting. At depth two it varies restart and
repeated resume. Seed 113 resumes an unsent request immediately. Seed 28
restarts after boot and resumes twice. The original admission must survive
both activation and refusal. Run `PROTEAN_HISTORY=resumption,2,all` for
all combinations.

The preview walk fills the prepared registry at a ready handoff, retires an
authored controller, or replaces one during a protected cleanup. Steps
select restarts and the handling of an older guest request. Seed 3 at
depth two reopens before and after a refused replacement. Seed 1 reopens
between the two preview turns during a third succession.

The guest walk starts with one of four setups. A handoff can commit or
stay with its predecessor when another identical request follows. For
these two cases, steps choose whether to restart before and after the
decision. The other two cases leave a model request with a retiring
controller across one or two successions. Steps choose controls, delivery
outcomes, recovery, receipt replay and restarts from the expected state
of that request. The walk then completes service and checks the answer
and cleanup status again after reopening. Seed 8 exercises a consumed
permission, a fresh attempt and recovery of an uncertain delivery.

Steps count generated operations or transfer legs, up to 255. Each walk also
has setup and a completion check under restored resources and continued
service. A decimal plan seeds the generator. Use `all` at depth 0, 1 or 2 to
enumerate choices, including setup choices, within that walk. A choice can
change the next menu. The emitted `choices` and `widths` give the index and
menu size as one hex byte each. Replay on the same revision with `x` followed
by the choices. Missing suffix choices default to zero. Unused or invalid
choices fail the run.

Use `PROTEAN_HISTORY=owner,32,cover` to exercise each reachable owner
model transition within 32 generated steps of setup. The search uses task
admission, child phase, deferral and execution revision to distinguish
states. It extends a walk to the nearest untested action and starts from
setup again when necessary. Replay one emitted path with its actual length
in steps, one per choice byte. This covers the model's transitions. Two
paths to the same state can still leave different durable records or
resources, so seeded walks and short exhaustive histories remain useful.

To reduce a failure, shorten the walk and delete choices, keeping the same
first failed assertion and checking the preceding observations. Replay a
neighbor that omits the triggering action. Compare the observed histories
before counting a new behavior. Equal seeds alone cannot establish that
two builds exercised the same transitions.

### Native storage recovery

Both hosts run `zig build qualify -- --lane storage`. The macOS arm64 lane
includes `zig build check-storage-power -Dnative=true`, which exercises effect
dispatch and capture, fresh namespace creation, interrupted sealing, and a
second power cut while SQLite replays a hot rollback journal. For a failed
ready-marker or submission-seal sync it keeps the bytes readable in the same
process, removes their writeback obligation in the disk model, and cuts power
at the first successful reply after warm reopen. Cold recovery checks the
acknowledged head, task and saved operation. The check requires
`uv`, the system C compiler and the native dependencies used by owner tests.
To include one W1 check, one W4 ask and the W1d daemon kill matrix, supply a
PAREDROS scale executable built with the candidate Protean sources. The check
and ask workloads need its `bench` mode, which only the measurement fixture
provides; the kill matrix needs only its `empty` mode.

```sh
zig build check-storage-power -Dnative=true -- --scale /absolute/path/to/paredros-scale
uv run --no-project python -B test/protean/storage/test_power_loss.py
```

Before the controller runs, `check-python-types` runs `tools/check-python-types.sh`,
which type-checks every Python file in the repository that git does not ignore
with ty 1.0.0 (`uv tool run ty@1.0.0`, every rule an error, warnings fatal,
Python 3.14, once for Linux and once for macOS, configured by the root
`ty.toml`); any diagnostic fails `check-storage-power` and the hosted TigerStyle
gate.

The test shim records the bundled SQLite Unix VFS and namespace system calls.
The controller replays each sync boundary with omitted writes, torn prefixes
and suffixes, non-prefix subsets, and directory changes including pending
unlinks. It tracks file data and dirty directory entries separately. Full sync
persists the selected file and operations already flushed to the device. The
simulated device confines a torn write to the bytes issued by that write.
Each distinct image reopens through a new Protean process. The oracle checks
the logical SQLite contents against the uninterrupted commit, the head and
seal relation, and every acknowledgement and dispatched attempt observed in
the trace. The replay samples pending-write combinations when more than three
operations remain. It models namespace storage only; promotion generations,
archives and staged placement transfers written outside the namespace use the
namespace's full sync but are not replayed.

The scale matrix seeds 100 tasks per namespace, sends three SIGKILLs at
seeded times for each of ten seeds, and allows 20 seconds for each reopen.
The command exits unsuccessfully if a requested kill was missed, a storage
error or failure was reported, or the reopened daemon never attached. The
matrix records completed checks separately because an unknown effect may
block progress. `check-native-recovery-crash` also checks paused owners at
specific effect, capture, controller and submission boundaries and verifies
the recovered records in two new processes.

Local verification uses a **600-second wall-clock deadline per lane**,
including setup and compilation, the per-lane budget the owner chose on
2026-11-26; a lane that builds the AOT promotion proof has 5,400 seconds so the
compile and its tests can finish. `--budget-seconds SECONDS` sets another
deadline of at most 900 seconds, or 1,500 seconds for a selection that builds
the product and 5,400 for one that builds the promotion proof, as CI's build
jobs do. Each group receives its lane's budget in
`PROTEAN_QUALIFICATION_BUDGET_SECONDS`, at most 900 seconds for every group but
the product build (1,500) and the promotion build; `tools/native/qualification_budget.mjs` holds these bounds
for `qualify` and the downstream witness. Full qualification runs the lanes that
`tools/native/qualification_groups.json` records for the host, in order: on
macOS the six fallback lanes, on Linux `native`, `storage`, `owner-tasks`,
`workspace-general`, `laws`, `direct`, `downstream`, `realization-direct`
and `realization-lockstep`. `--lane NAME` runs
one of them. Each group of a host's inventory is either run by one of its lanes,
directly or as a prerequisite, or listed under `omitted` for that host, and
`zig build qualify` refuses a table that breaks this for either host. macOS
omits `authoring-https`, `laws` and `downstream`, whose checks its
`native-build-and-tests`, `concurrency` and `downstream-identity` groups run; Linux omits the
promotion proof and its fixture, as above, and `downstream`.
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
