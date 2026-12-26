# Protean

Formerly Agent; see the [rename notes](docs/rename.md).

All tracked Zig code follows [TigerStyle](docs/tiger-style.md), enforced in CI
alongside the existing qualification checks.

Protean builds adaptive agents as typed, resumable programs. Its supported application is
**Protean**: a native executable that investigates a read-only snapshot,
selects among approved models and reasoning settings, loads approved skills,
asks questions, and optionally constructs, retains, inspects and moves computations.

The application is authored in Zig. Horos checks and compiles its control
flow into BPI3; Kosmos's portable semantic core and restricted native base own
execution and continuation. Protean supplies
provider I/O, tools, task storage, and CLI/stdio clients. The host does not
interpret a recipe or run a second application policy loop.

## Build and run

Use Zig **0.17.1**, `tar`, and `unzip`. Approved source archives and SQLite are
acquired and authenticated by a Zig bootstrap; Node and Python are not needed.
From this checkout:

```sh
zig run tools/native/dependencies.zig -- setup \
  conformance/protean/dependencies.lock.json \
  conformance/protean/native-dependencies.lock.json \
  .protean-native/inputs "$(command -v zig)"
zig build protean -Doptimize=safe
./zig-out/bin/protean describe-build
./zig-out/bin/protean demo --offline --state-dir ./adaptive-demo
```

Setup authenticates complete source inventories, seeds Zig’s pinned Horos and
Kosmos packages, and prepares SQLite for the native build. Append
`--offline` to setup to require previously cached archives. Existing dependency
directories are rechecked and never silently replaced.

The offline demo uses recorded replies through the actual authored program.
For configured operation, see [Protean](examples/adaptive/README.md)
and the [native build and operations guide](docs/native-single-binary.md).
Operators can export qualified runtimes for their own deployment with
`protean promote export DIR --offline --state-dir PATH`, using an absolute DIR.
Inference requires explicit configuration, authorization, and a credential file;
there is no credential discovery or paid call in ordinary qualification.

Supported native targets are `aarch64-macos` and `x86_64-linux-musl`. SQLite,
the small native C bridge, libc, and OS facilities remain dependencies. The
installed agent needs no compiler, JS/WASM runtime, or adjacent source tree.

## Reusable authoring and embedding

Protean remains a library. `protean.system`, `Context`, and `compile` construct
ordinary Horos programs. Checked model responders retain request-time offers;
adaptive controls, inboxes, prompts, skills, compiled tools, interaction contracts,
and checked participant composition remain available to downstream authors.
Model calls, choices, and continuations belong to the program.
See the [authoring migration](docs/authoring-migration.md) for typed
Context construction, native shapes and explicit source-record boundaries.

The public `addNativeSystem` build function accepts caller-owned definition,
types, and environment paths, or an already emitted image/assets/types tuple.
It uses the same native source admission and asset/metadata writers as the
repository application. The [downstream recipe](test/consumers/adaptive/build.zig)
builds the adaptive application through that public API.

[Architecture](docs/architecture.md) ·
[Trust boundaries](docs/security_model.md) ·
[Adaptive model contracts](docs/model-invocation-v13.md) ·
[Native Responses](docs/native-responses.md) ·
[ChatGPT through siwc](docs/chatgpt-siwc.md) ·
[Computational workspace and placement](docs/computational-workspace.md)

## Qualification

```sh
zig build check
zig build qualify
```

Use `check` for local feedback on authoring and the bundled Clang build.
It runs source inventory, formatting, focused authoring and rejection tests, and
a real bundled-Clang build. The compiler witness changes a transitive header
and verifies the resulting object. It also checks that a failed compilation
preserves the compiler-owned object from the preceding successful build.
For native builds, unset `CPATH`, `C_INCLUDE_PATH`, and `CCC_OVERRIDE_OPTIONS`.
Select the SDK and libc with Zig’s ordinary build options. For the full authoring suite use
`zig build check-protean -Doptimize=safe`.

Use `qualify` on the committed release candidate on each supported host.
The command checks out that commit in a private directory before running its checks.
Both hosts run TigerStyle and its launcher fixtures, setup,
authoring and the bundled-Clang witness, SHA-256 for the baseline CPU against
the software oracle, the realization laws, the native product with its smoke and
placement checks, native runtime units, core crash recovery, the owner laws
and crash recovery on the `direct` and
`lockstep` realizations, and an independent downstream consumer whose build
identity must match the product. Linux also runs the complete core task-owner
suite across `owner-tasks`, `laws` and `concurrency`, and the general workspace
suite in `workspace-general`. macOS runs the AOT promotion proof and the native
power-loss model. Its storage lane needs uv and the system C compiler.
On Linux the baseline x86-64 check exercises runtime CPU dispatch; the Apple
silicon baseline always has SHA-2, so macOS selects the accelerated path at
compile time. On Linux it also builds and smokes the direct x86-64 product and
checks its SHA-256 dispatch against the software oracle. The
command reports elapsed time and identifies unfinished groups if a check fails
or the run is interrupted. Keep the usual Zig caches between runs. The source
audit runs every time. The launcher fixture suite reuses a successful ancestor
only while its scripts, auditor pin, workflow, build, and local toolchain inputs
match. Run `bash tools/test-tiger-style.sh` to exercise the launcher fixtures
directly.

Use `zig build qualify -- --list` to see the inventory, with each lane's budget
and the budget each group receives; `--list` before `--group` or `--lane` shows
that plan instead. To investigate groups with their prerequisites, run
`zig build qualify -- --group NAME[,NAME...]`.
Each lane has its own 600-second deadline, the per-lane budget the owner chose
on 2026-11-26; a lane that builds the AOT promotion proof may run 5,400 seconds
so the proof can finish. Full qualification runs the host's lanes in the order
listed in `tools/native/qualification_groups.json`. The first lane's deadline
counts from the start of `zig build`. Each later lane gets its own clock.
On a translated x86-64 Linux guest on Apple silicon, export `ZIG_DEBUG_CMD=1`
before invoking Zig.

The adaptive and projection owner suites, remaining owner support checks,
source-oracle correspondence and recurrence witnesses remain local diagnostics.
Run them directly with their build steps, for example
`zig build check-native-owner-adaptive -Doptimize=safe`.

Node is an external verification controller only. The independent native peer
uses controlled HTTPS, actual authored actions and created tools, killed/restarted
tasks, frozen inputs, malformed archives, and cancellation. The downstream witness
uses a clean source package and an OS executable boundary that excludes Node and
Python during acquisition, authoring, public-API building, installation, inspection,
and offline execution. Source and compiler caches are authenticated or reused
without deleting unrelated local data.

CI runs the Linux groups, and the `realization-direct` and `realization-lockstep`
groups, in two stages beside TigerStyle: build jobs
compile each product and test executable once, within 900 seconds of the run's
start, and run jobs check the downloaded builds within 600 seconds of the last
build. Two compiles have budgets of their own, the owner's decisions of
2026-12-05, and run in jobs of their own beside the others: the product build,
1,500 seconds, and the one-entry AOT promotion proof, 5,400 seconds to build and
600 to run. GitHub-hosted runners run it by default. When none of their jobs start, CI runs full macOS qualification on
the Mac's self-hosted runner as a separate `macOS fallback` check, in six serial
lanes that each must finish within their own 600 seconds, except the promotion
lane, which builds the proof and has 5,400. See
[CI](.github/CI.md). Exact-head results belong to
the PR; a previous run does not qualify a changed candidate.

## Retired applications

The fixed repository agent, native minimal demo, inquiry/parser/document
applications, JavaScript runners, and JavaScript mobility deployment have been
removed. See [migration notes](docs/migration_from_3.md). Native placement uses
signed bilateral transfers with separate controller and work custody. Ordinary
checkpoint import preserves data and compatibility evidence; execution requires
the original owning namespace or an authenticated placement acceptance.

Horos's independent source oracle and Kosmos's source-agreement tests remain
outside this product. Kosmos's optional JS/WASM embedding remains supported by
Kosmos and is not a native Protean prerequisite.
