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

The macOS workflow has one job, `macOS fallback`, which runs the complete local
macOS `zig build qualify` on the self-hosted runner: TigerStyle and its launcher
fixtures, authoring and the bundled-Clang witness, the LLVM product with its smoke
and placement checks on both realizations, the realization laws, and the
downstream consumer with its identity comparison. The laws are the `laws` group:
`check-native-laws` compiles only the root-execution law tests of the owner task
suite, in the same build as the product, and runs them as four processes. Each
law test drives its fixtures on the core, direct and lockstep realizations
itself: transcript agreement and the quantum-zero reply under cancellation,
drive faults and the post-drive fence, resident handoff and serialization
counts, park, export and placement without an outer operation, import
re-observation on the core and its allocation failures, legacy outer capsules,
the fallback detector, and the core-pinned microprogress, outer-capsule and
eight-turn tests. The fallback does not run the complete realization owner,
adaptive and recovery groups, which the hosted realization lanes run: on the
self-hosted Mac each of them alone needs about 390 to 600 seconds from a cold
compiler cache.
It must finish within 600 seconds of its trigger. It is a separate workflow and
check, so it never replaces or hides a hosted result. It does not exercise Linux
x86-64, runtime SHA-256 dispatch or the direct backend; the next hosted run does.
The Apple silicon baseline CPU always has SHA-2, so macOS selects the accelerated
path at compile time. The runner keeps a
persistent cache directory, advertised as `PROTEAN_CI_CACHE`, for Zig's global
and local caches. It executes the dispatched commit directly on the Mac as its
owner. Its first run with an empty cache can exceed ten minutes.

A Linux container under Rosetta could not fit the Linux lanes in 600 seconds:
its emulated compiler took 422 seconds to build the product alone.

## Measured group times

`tools/native/qualification_groups.json` records these times under `measured`,
and `zig build qualify` prints the record when it starts a group. They were
measured with `zig build qualify` on a 12-core Apple silicon Mac shared with
other builds (load average about 4 to 20). Cold means the candidate's test
binaries and product were compiled in the run; warm means they were cached.

| Group | Cold | Warm |
| --- | --- | --- |
| `laws` | 226 s | 30 s |
| `native-build-and-tests` (macOS, includes the laws) | 411 s | 27 s |
| `realization-direct` | 396 s | 47 s |
| `realization-lockstep` | 397 s | 69 s |
| full `zig build qualify` | over 600 s | 245 s |

The laws compile beside the product. Before they were added,
`native-build-and-tests` took 307 s cold and 16 s warm, and a full warm run
258 s. A full run that compiles a new candidate already exceeded 600 s here
before the laws were added: `downstream-identity`, which builds the consumer
from fresh sources, did not finish within the deadline in either case. The
warm full run fits.

The hosted lanes have not been timed: this branch has not run on hosted
runners. On Linux x86-64 the owner and adaptive test binaries use Zig's
self-hosted backend, so their compile time differs from the Mac's. Check the
`realization-direct` and `realization-lockstep` lanes against the budget on
their first hosted run.

## Coverage deliberately reduced

Required verification is the essential set above. The realization lanes run the
native task and adaptive owner suites and crash recovery only on the non-core
realizations, and full qualification runs only their realization laws; the core
default keeps the reduction below. The native task, adaptive and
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

Local verification uses a **600-second shared wall-clock deadline** on macOS
and Linux, including setup and compilation. `zig build qualify` terminates
commands and descendants at that deadline and reports unfinished groups as
incomplete.

The supported product platforms remain macOS arm64 and Linux x86-64 musl.
Native macOS verification supplements the required Linux workflow; emulation or
cross-compilation does not replace the native platform checks.

```sh
zig build qualify
zig build qualify -- --list
zig build qualify -- --group downstream
zig build qualify -- --group laws
```

Transport archives remain untrusted until native acquisition authenticates
them. The downstream witness uses fresh sources and metadata even when matching
compiler work is available. No paid provider calls are made.
