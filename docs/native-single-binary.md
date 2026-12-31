# Native Protean

`protean` is the supported application. Its human CLI and `agent-host/2.2`
stdio interface use one native task owner and one authored Horos program.
Kosmos evaluates the program and its saved continuation. Read-only snapshot work,
Responses I/O, and generated pure tools are native environmental capabilities.

## Native acquisition and construction

Use Zig 0.17.1. `tools/native/dependencies.zig` imports only the standard library,
so it can authenticate sources before any dependency code is executed:

```sh
zig run tools/native/dependencies.zig -- setup \
  conformance/protean/dependencies.lock.json \
  conformance/protean/native-dependencies.lock.json \
  .protean-native/inputs "$(command -v zig)"
zig build protean -Doptimize=safe \
  -Dsqlite-source=.protean-native/inputs/sqlite
```

This command runs the packaged core on the compiled tier. To build with the
same ahead-of-time core selection as the CI product, generate the roots from
the pinned Kosmos source in a fresh directory. The build uses every root in
that directory, including any left by previous versions.

```sh
roots=$(mktemp -d .protean-native/ahead-roots.XXXXXXXX) &&
ahead=$(node tools/native/ahead_roots.mjs .protean-native/inputs/kosmos "$roots") &&
zig build protean -Doptimize=safe -Dahead="$ahead" \
  -Dsqlite-source=.protean-native/inputs/sqlite
```

The build uses the Horos and Kosmos candidates selected in the source lock and SQLite 3.53.4.
The [source lock](../conformance/protean/dependencies.lock.json) records the
exact commits, authenticated archives, and complete
source/package inventories under `agent-native-source-lock/v2`. Kosmos owns
its separate optional JS/WASM release descriptor.

Setup accepts the pinned archives and authenticates their
transport bytes and source contents. Protean checks the selected Kosmos package
against the lock and imports its Kosmos, Horos and Horos data modules.

Setup performs bounded HTTPS acquisition, authenticates before invoking `tar`
or `unzip`, rejects links/special source entries, verifies complete source
inventories, checks SQLite's SHA-256/SHA3 identities and license, and seeds Zig's
normal package cache from verified Horos and Kosmos sources. Append `--offline` to use
cached transport bytes only. A mismatched existing input rejects; choose a new
output directory rather than overwriting a previous pinned build's inputs.

The default SQLite input is `.protean-native/inputs/sqlite`. An explicit
`-Dsqlite-source` receives the same admission checks. Pure authoring consumers
can select `-Dnative=false` and supply an authenticated `-Dhoros-source`.

For an x86-64 Linux musl product, a downstream dependency can set
`.@"native-direct" = true` to select Zig’s direct x86-64 backend. The embedding
build selects `.use_llvm = false` for its own Linux Zig tests and compile steps.
Zig’s bundled Clang compiles the authenticated SQLite amalgamation and the
POSIX shim for the product target. On Apple Silicon, Zig uses LLVM for the
multithreaded macOS product and the same bundled Clang for C.
The `describe-build` manifest identifies the Zig executable that supplied
Clang and gives the SHA-256 digest of each compiled C object under
`dependencies.sqlite.compiler`.

`addNativeSystem(b, dependency, options)` is exported by `build.zig`. A caller
supplies an executable name, an environment source, and either:

- `.application.source`: a definition exposing `System`, capabilities and
  resources, plus its input/output/failure/message type mapping;
- `.application.emitted`: an exact image, application metadata, and type mapping.

The optional `.entry` source replaces the default stdio entry. It receives
`protean_native`, `environment`, `application_types`, `protean_contracts`, `protean_launch`
and the embedded `native_image`, `native_application` and `native_manifest` modules.
To use the standard runner, pass the generated launch module as the third argument
to `native.run(types, environment, @import("protean_launch"), init, assets)`.
The default entry and its protocol remain available when `.entry` is omitted.

A custom host creates `native.Session(Types)` over a stable `tasks.Service(Types)`
address. The session owns the worker pool and publishes captured results
through that same service. Call `collect` and `advance`, or `tick`, from the
serialized owner that admits client operations. After a completed `collect`,
call `advance` or `idleWait(duration)` before blocking. A non-progress result
from `advance` or `tick` seals staged transitions. `idleWait` seals them, then
returns when a worker or a preparation, realization or certification job
signals completion, or when the supplied awake-clock timeout passes. The timeout
is clamped to between zero and `maxInt(c_int)` milliseconds, so a negative
duration does not block. A completion signalled since the last `collect` ends
the wait at once. A queued realization switch also ends the wait, even if
`collect` drained its signal. Call `advance` to answer the switch.
Custom hosts call `session.barrier()` before reading state
for a reply, notification, publication or export. In-process scheduling views
can read the staged state. Discard derived views when the owning Store fences
or its `validation_epoch` changes on rollback. One session may attach at a time.
Each `collect` publishes at most one ready result in round-robin order. If a
retryable failure leaves a result pending, another worker can publish first.
While a publication still needs a retry, `advance` returns `.waiting` without
dispatching new work. Continue collecting or calling `tick`. Collect all outstanding
worker results before `park` or `deinit` and release the session before
closing the service. Before reporting idle, the session starts any newly
queued preparations that fit the preparation worker limit. Detaching
releases preparation waiters. A subsequent direct `Service.pump` can finish the
request on the owner and answer pending realization switches. A committed
switch still delivers its original receipt once.

`park` does not wait for
certification replays; `verifying()` reports one still running. `deinit` waits
for running replays and settles them. `stop()` kills and reaps running replays
first and drops every unsettled verifier result: a probation or adaptive job is
charged for the lost run and runs again, and a request hold is issued again when
its task next reaches the gate. Transport threads may queue inputs
but must not call owner operations concurrently.

After the service closes, call `namespace.close()`. Its `close_status` tag
records ownership. While `.owned`, the caller retains the namespace and can
retry close after releasing any live SQLite statements. Once `.released`, all
resources have been freed. Repeating close returns the recorded result,
including any barrier failure from an earlier close attempt.

Worker callbacks borrow `Context.tools` for serial use during the callback.
The first tool run creates the worker's Kosmos Host. Each run releases its preparation
and resident before returning, including on cancellation or failure. Later runs
reuse the Host's admitted builtin core until the session releases the worker.

Discovery checks the guest's Horos identity and controller imports. Launch then
prepares the same image on its Kosmos Host. A service can borrow those roots
while the launch is live. When controller residual validation or workspace
inspection requests the launch image under the packaged runtime, the service
verifies the stored bytes and derives an independent core preparation on that
Host. Other images and explicitly selected runtimes receive fresh preparations.

`zig build bench-native-startup -Doptimize=safe` measures discovery and service
construction on a fresh namespace with the adaptive application.

The service's `dispatch_gate` defaults to unrestricted for existing hosts. A
host with application control policy installs `held` or a `selected` callback
before driving restored tasks. The callback receives the task and effect
identity immediately before external acquisition, recovery lookup or placement
dispatch. It derives current permission from admitted facts under the owner;
its inputs, including a staged occurrence identity, are private until dispatch
commits. The callback must not publish these inputs, mutate the service or
recursively drive it. Refusal preserves
pending work. Capture interpretation and pure recovery rederivation do not
require a new external-dispatch grant. Work dispatched before a restrictive
admission may still complete and retains its outcome.

Owner views include stable operation lookup, schema-labelled admitted input and
terminal result bytes, scoped task pages, and task-wide notification history.
`taskPage` uses task-ID order, not admission order. Its limit bounds scanned
rows; a page can be empty with a non-null cursor because another principal or
application owns the scanned rows. Continue until the cursor is null.
Returned pages, values and receipt owners must be deinitialized by the caller.
`notificationHistory` counts all attempts of the selected registered
`agent.notification.*` capability. Transmission is excluded only when local
custody covers the task and all workspace children, and either no attempts exist
or every attempt has explicit non-transmission evidence. Authoritative retained
`not_sent` reconciliations count alongside captures; incomplete custody history
cannot exclude transmission. A capture alone does not assert that
the provider accepted the write; the application must interpret its outcome.
Older attempts without retained non-transmission evidence remain unresolved.

`attemptPage` enumerates retained attempts for one authorized task, including
inference identities and capture/projection references. Its cursor orders attempt
IDs, not execution time. Every page requires the expected task revision; a changed
revision fails rather than combining cuts. `attemptValue` reads only the response
or projected reply actually linked to a selected attempt's retained capture.
These reads do not require an executable continuation or reinterpret a capture.
Task pages seek directly from their cursor. Attempt pages use a task-local,
derived SQLite index, installed during successful writable Service initialization
after retention validation and recovery. Index installation preserves the state format,
authoritative rows, task revisions, namespace identity and the sealed logical
head. Read-only namespace audits do not install it. Its initial construction reads
retained records; subsequent page queries avoid traversing unrelated tasks' attempts.
The caller owns and deinitializes each page or value. Missing capture or usage
remains missing evidence: request bytes are not input tokens, and an admitted
inference attempt does not prove a billed call.

`Namespace.audit` holds the owner lock and reads the WAL through an exclusive
SQLite connection with query-only mode and checkpoint-on-close disabled. With a
fully checkpointed database and no WAL, it opens an immutable snapshot through a
read-only SQLite connection under the same owner lock. Its own checks open the lock,
identity, seal and database files read-only, so a write-protected checkpointed
namespace remains auditable. It validates native retention and optionally calls historical
application decoders on immutable input/result views. It creates no files,
performs no startup recovery and does not repair a seal gap or hot journal;
those require recovery by a compatible ordinary owner. Application readability
is only verified when a decoder is supplied. The report does not assess
continuation compatibility: readable history and executable continuations are
separate questions. An optional decoder `task` callback receives
`Namespace.AuditTaskView` after retention and that task's application values have
validated. Its borrowed view exposes the original application, principal, tenant,
image, profile, resources, runtime identity and controller presence, allowing the
application to classify compatibility without executing or rewriting old tasks.
Callback errors propagate without modifying the namespace.

For an input-bound write, `protean.notification.Dispatcher(Input, Result)`
constructs the delivery branch of a tagged application entry. Its `delivery`
input has destination, key and payload fields and its matching result carries
the typed reply. The checked branch performs one registered notification write;
other input variants delegate to the ordinary authored function. Installed
native handlers still own resource binding checks and provider semantics.
Non-transmission evidence uses the existing Capture representation, and the
session and gate are process-local.

`tools/native/emit.zig` runs on the build host and emits the image and ordinary
contracts together. The shared metadata helper checks their correspondence and
records the selected target, optimization, compiler/library identity, source
locks, storage profile, SQLite flags, and license notices. Cross-compiled target
artifacts are never executed to produce build metadata. The public API and the
in-repository build share this implementation and the target's static C library.

See `test/consumers/adaptive/build.zig` for a complete downstream recipe:

```sh
protean_root="$PWD"
cd test/consumers/adaptive
zig build -Doptimize=safe \
  -Dsqlite-source="$protean_root/.protean-native/inputs/sqlite"
```

The product targets are macOS arm64 and Linux x86-64 musl. The Linux executable
is statically linked; macOS uses system libSystem. Native manifests contain no
build paths and do not claim to authenticate their enclosing binary. At runtime,
`describe-build` hashes the executing artifact and reports its compiler-provided backend
in `artifact_zig_backend`. Custom entries can obtain the same JSON from
`discovery.Application.describeBuild`. `licenses` exposes
the required Protean, Horos, Kosmos, Zig, SQLite, and applicable musl notices.

`describe-build` also reports `kosmos_realization`, the Kosmos realization that
task services select for the packaged semantic core. It is `core` unless the
product is built with `-Dkosmos-realization=direct`. One launch can override it
with `--kosmos-realization core|direct`. The `initialize` result reports the
realization the launched task service actually selected as `kosmos_realization`,
or `null` when the launch has no state directory. The selection is not durable
task identity: relaunching the same executable with another realization keeps
saved tasks compatible. Programs that run any other interpreter artifact, including a
rewritten one, always use the semantic core. Only test builds accept `lockstep`,
through `-Dtest-realization` or an explicit test launch. The selection belongs to
the launch, not the profile: the launch module's `launch` (module
`protean_launch`) takes it, resolves the build's default, and returns the roots
the task service drives with a separate witness that the launcher keeps to
report the realization and fallbacks. The native module imports only the
executor, which has no default, launch or witness. Every root turn, including
admission's first publication, goes through a root handle that chooses
publication or two-phase driving from facts that are the same on every
realization: the root's origin and whether the turn was already handed to
Kosmos. What it returns to the task service, including whether a turn remains
pending after a step, is the same on every realization.

A program root, one whose image and runtime are the packaged program's, advances
by publication on every realization, the core included: each owner turn applies the accepted
control and publishes one cut of at most 256 guest transitions, with its outcome
and checkpoint, in one Kosmos publication, so a step runs the whole turn. There
is no base-step preemption inside a guest transition, so no unfinished operation
outlives the turn. A root's origin follows its image and runtime wherever it is
started, restored or switched, so a root whose runtime switch committed the
packaged runtime is a program root at once, as it is after a reload. A selected
root, whose program or runtime the owner chose otherwise, and a turn already
handed to Kosmos (an outer capsule restored,
or a turn retained before it was stepped) are pumped on the core on every
realization: in base steps to the cut, then published. Base-step slicing,
outer-capsule suspension of an unfinished operation and the eight-turn resident
burst apply only to such pumped turns. An outer capsule saved earlier (park,
eviction, export or placement of an unfinished operation) finishes on the core;
the root returns home at the first step of its next fresh turn. A retry with
a certification attempt already in progress or a dropped report still to
account for continues the original turn. The root keeps that obligation
until it is resolved, including across abort and recovery.
Archive import and placement re-observe every application root on the reference engine,
the packaged semantic core, whatever realization the importing service selected.
Allocation failure there remains `OutOfMemory`. Every root resident is checked
when it retires, whether it is replaced by another task, parked, closed or
finished, and when a reused root first steps or retains its next turn away from
home. The root declares the core episodes its own core-only calls open
(retaining an unpublished turn, parking its capsule, switching its runtime),
and each declaration first checks for a conversion no episode declared; a root
that has left its realization for the core outside such an episode fails test
builds with `UndeclaredRealizationFallback`, and product services count it in
`realization_fallbacks`. Either way the root returns home
from its current state at the first step of its next fresh turn. The count
is product-observable: `initialize` reports it when the connection starts and
`ping` reports its current value, both as a decimal string, or `null` when the
launch has no state directory. A declared episode ends as soon as the root first
steps a turn still at home, so a declaration whose core-only call failed before
converting the resident exempts nothing later.

## Operate a task

```sh
./zig-out/bin/protean describe-build
./zig-out/bin/protean demo --offline --state-dir ./adaptive-demo
./zig-out/bin/protean validate --config ./approved-adaptive.json
./zig-out/bin/protean serve --transport stdio \
  --config ./approved-adaptive.json --state-dir ./adaptive-tasks
```

Configured inference additionally requires `--authorize-inference` and
`--credential-file FILE`. Credentials are not embedded in prompts, snapshots,
checkpoints or archives. No environment-variable discovery, proxy discovery,
redirect or automatic provider retry occurs. `--trust-root DER_FILE` selects
an explicit trust root; ordinary production uses OS trust roots.

Use `--help` for `run`, `status`, `result`, `respond`, `resume`, `cancel`, and
checkpoint commands. `status` and `result` read retained facts without loading
execution configuration. A task ID is required when selection is ambiguous.
Stable operation IDs and their original parameters support lost-ack retries;
a changed request cannot reuse the receipt. Questions bind identity, revision,
request digest, and answer schema. Follow-ups remain queued input, not answers.

The stdio API uses newline-delimited JSON-RPC 2.0. Discovery exposes the actual
application schemas, capabilities, limits, and current profile. Schema and
artifact reads are bounded. The small client in `test/support/stdio-client.mts`
is an external verification caller; it is not installed with the product.

A state directory admits one native owner. On writable reopen the owner checks
the namespace identity and accepts a seal matching the database head or its
immediate parent. Under exclusive locking it checkpoints the committed WAL
frames into the database with FULL synchronous mode, truncates the WAL and
syncs it and the directory. On macOS SQLite requests full syncs for the WAL
and the checkpoint. The owner rewrites and syncs the matching seal and syncs
its directory entry on creation. It rewrites and syncs the ready marker, removes
any creation marker and syncs the directory before publishing the head. The
read-only audit leaves recovery to a writer.

Outputs written outside the namespace, namely promotion generations, checkpoint
and placement archives and staged placement transfers, use one durability
primitive for their files and the directories that name them: `F_FULLFSYNC` on
macOS and `fsync` elsewhere. It runs before the operation that wrote them
returns and before the namespace records them. A refused `F_FULLFSYNC` follows
the namespace's rule below; a failed sync fails the operation.

One durable SQLite commit advances the generation by one. The head is the SHA-256 of the domain
`agent.native.store.batch.v1` followed by a zero byte, the parent head digest,
the new generation, and the ordered transition labels. The generation and each
label's byte length are little-endian u64s. Each length precedes its label.
Placement reports identify the sealed generation at which work was observed.
Task revisions and event sequences still advance with their logical transitions.
A sealed capture is interpreted from its original bytes after restart.
On reopen, a child dispatch recorded as a frozen capture recovers the snapshot
answer from valid prepared bytes and records a malformed preparation as definitely
not sent.
For an unknown child delivery, an operator can send `task.cancel` with an
`unknown_child` object containing `work_id`, `occurrence_id`, `attempt_id`,
`execution_revision`, and `control_revision`. To obtain this object, call
`task.status` with `task_id` and `work_id`. The result includes `unknown_child`
while the selected delivery is unknown, even for a call without a preparation
event. Pass that object unchanged to `task.cancel` with the task ID and a
client operation ID.
This cancels the child at that occurrence and retains the attempt's unknown
delivery status. If the cancellation suspends, a new operation with a fresh
selection for the same attempt continues the saved cancellation with its
original reason. Repeating the original operation returns its receipt.
If the child is already waiting for an answer inside cleanup, cancellation
cannot supply that answer. The owner records the cancellation and parks the
child with the same unknown attempt. This also applies when cleanup began
after a normal return. The selection grants no permission to repeat the call.
A capture adapter returns CaptureVerdict.accepted with its projection or
CaptureVerdict.refused for a semantic refusal of the frozen bytes. On refusal
the owner records the refused attempt. A pending cancellation can then dispose
that attempt and the raw bytes remain retained. For a refused request inside
cleanup, cancellation leaves the request parked with the same attempt.
This holds whether cleanup began after a normal return or cancellation.
It does not authorize another dispatch. Shutdown reports the outstanding
cleanup as incomplete.
Unavailable context, stale
consumers, invalid projected reply schemas and adapter errors normally park
the original capture for retry. If the adapter returns `Busy`, `Capacity`,
`Closed`, `Constraint`, `AlreadyOpen` or `RecoveryRequired`, the error propagates
only when the owner's store reported the same error during that projection.
For example, a local `Busy` parks the capture even if the store reported
`Capacity`. If the store also reported `Busy`, the returned `Busy` propagates.
`OutOfMemory`, `StorageUnavailable`, `CorruptState`, `MissingArtifact`,
`IncompatibleProfile` and `InvalidState` always propagate from either the owner
or the adapter. Propagated failures leave the capture for the next pump.
A refused cleanup remains with its controller residual.
The operator can issue task.dispose with the task, residual, current execution
and control revisions, occurrence, attempt, client operation ID and an encoded
reply in the leaf's resume schema. For a refused cleanup, `task.status` with
`task_id` and `residual_id` returns a `disposition` object with the residual ID,
both revisions and both occurrence and attempt IDs. Copy those fields into
`task.dispose` and supply `task_id`, `client_operation_id` and `reply`.
Select at most one of `work_id` and `residual_id`. The owner rechecks the
selected attempt and revisions when it receives the command. Refresh status
after a stale revision. The owner records this operator-supplied
answer and resumes the original guest cleanup at its pending request. Repeating
the operation ID returns its receipt. An ordinary advance preserves the refusal.
Task status and owner-backed ping expose `degraded_durability` if a macOS
full sync was refused. The `promote export` and `export-checkpoint` results
declare it too. A full-sync
writeback error fails the operation. When all opening probes accept full syncs,
a refused SQLite full sync fails the operation. When an opening probe falls back,
SQLite uses the namespace fallback, which attempts a device flush after the
plain sync. If both full syncs are refused, the write fails on a device that
previously accepted a full sync and otherwise proceeds with declared degraded
durability. Owner-backed ping also
reports `certification`: the rewritten-execution counters as decimal strings,
up to 64 fenced pairs with their mismatch witness, and up to 64 suspect
subjects with the pair, unchecked revision range and witness that an operator
needs before disposing of a held request. Unknown
external delivery cannot be automatically retried or declared cancelled. Cleanup failure and incomplete
shutdown remain distinct from application failure.

When a guard detects a mismatch by running the reference on the base evaluator
without a replay record, the witness has zeroes in all four fields. This
identifies a guard comparison. There is no attempt key, replay step or field
to inspect. Issued attempts always have a positive sequence. A later mismatch
does not replace the first witness.

A fence marks every unchecked exposure whose pair Kosmos then reports fenced,
not only the fenced pair's own: a fence on a root's compiled pair also covers
that root's ahead-of-time pair. Each exposure keeps its own pair, use and
unchecked counts under its own key and records the witness of the fence that
covered it. Once Kosmos lists 65 fences it reports every pair fenced, so every
unchecked exposure becomes suspect. Fences that arrive with a transferred task,
an admitted checkpoint or a fence notice follow the same rule: the import writes
the fence rows, then decides coverage on a fresh Kosmos host that takes the
namespace's stored fences in store order, so every unchecked exposure those
fences cover, imported or local, becomes suspect with the witness of the first
fence that covers it, whether or not its own pair's row is fenced. An import
writes only the store. A service's live Kosmos host takes fences only from
committed rows. An import that rolls back leaves every live
host's fence decisions unchanged, and services that share a namespace decide
from the same stored set. The CI product includes Kosmos's packaged core
in its `-Dahead` roots. Selecting `-Doptimize=safe` alone leaves the core on
the compiled tier.

### Publication coverage

The exposure key includes the task, a work presence bit, the work digest and
the execution pair. The root and a work with an all-zero digest are distinct.
Each unchecked publication awaiting comparison carries its attempt key and
revision. Activation copies those links. A credited agreement removes exactly
that publication from every copy, even when other publications share its
revision. An incomplete comparison leaves permanent unchecked coverage.

The native attempt key records a 32-byte origin alongside the Kosmos issuer
and sequence. Independent owners can issue the same numeric pair. Placement
preserves the original key across every hop, including a return to the
issuing site. A local publication and a transferred replay with matching
numbers retain separate evidence, reservations and coverage.

For permanent coverage, recovery needs the count and revision bounds, plus
the number of publications each work shares with the root. Activation copies
only from root to residual or from boot to root, using the state before
either copy. The receiving subject keeps the union of unchecked publications.
The counts add after subtracting their intersection, and the bounds span
both ranges. Counts saturate at the 64-bit limit. At that limit, equal
counts no longer imply that the ranges coincide. A shared publication
can reach two different works only through
the root, which retains it. Thus a copy cannot change the intersection of
the root with an uninvolved work. The two directions can also use the same
work digest. In that case both subjects receive the union when both contribute.
A comparison still in flight contributes to the fixed intersection only if
it ends unchecked on both subjects. Exposure uses record each contribution.
A runtime earns promotion credit only for the original settlement.

### Export promoted runtimes

An operator can export the busiest eligible runtimes from a deployment's namespace:

```sh
protean promote export /absolute/path/to/promotions --offline --state-dir PATH
```

The destination must lie outside the state directory. Before it creates a
directory or reserves a generation, the command resolves the destination's
existing ancestors, following symbolic links and `..` components, and refuses
with invalid arguments a destination that is the state directory or lies
beneath it. The command opens the state directory's namespace without creating
it: when the directory is missing or holds no namespace whose creation finished,
it exits with status 74 and creates neither the state directory nor the
destination.

Each settled rewritten publication counts once for its runtime, including a
publication released after a hold. Eligibility takes at least 1,000 such
publications across at least two certification owner sessions.
At least one compiled pair must have finished 32 probation comparisons. That
pair is evidence that Kosmos ran a compiled plan. The owner records a pair's
executor when Kosmos reports the resident running it, and only a pair recorded
on the compiled tier counts: probation comparisons of an ahead-of-time pair, or
of a pair whose executor was never reported, do not qualify a runtime. A fence
under any compiler or a suspect exposure disqualifies the runtime. A pending
publication comparison keeps the runtime out of new reservations until
settlement, even after controller replacement or transfer.
At 65 fences Kosmos fences every pair. The packaged core is excluded
because the CI product already compiles it ahead of time. For the pinned
Kosmos `-Dahead` build, the stored
runtime must be available, smaller than 256 MiB and rooted in that exact
packaged core. A runtime approved under a different root still earns
publication counts. It takes no place in the ranking. Selection takes up to
four eligible entries by publications since the preceding export, with ties
broken by ascending SHA-256.

The command prints one JSON line. An empty selection prints `{"entries":[]}`,
with `"degraded_durability":true` added when a full sync was refused, and
leaves the destination and watermark untouched. Otherwise `generation`
is the SHA-256 of the canonical `manifest.json`, `entries` lists artifact
digests in rank order, and `roots` names the build input. `roots` is an
absolute path built from the components the command resolved: it drops `.`,
drops each missing directory together with the `..` that follows it, and keeps
the spelling of existing components, so it opens the directory the command
wrote even when the destination names a missing directory and then leaves it,
as `/srv/absent/../promotions` does. Each generation holds
`manifest.json` beside `roots/<sha256>.kar`. The manifest names the preceding
generation and approved root and records the three counts for each entry.
Only the operator command writes generations.

Selection saves a pending manifest and opens the next counting interval in
one transaction. That manifest fixes the eligibility and order for the pending
generation. The command full-syncs the runtime files, the manifest and the
partial directory, renames it to the generation id, and full-syncs the
destination and every directory it passed through to reach it from `/`,
existing or created, before it commits the watermark. Every run syncs that
whole path, so a rerun also syncs a directory that an interrupted run created
but stopped before syncing. After interruption, rerun the same command against the same directory.
It rebuilds an unfinished directory or verifies the existing manifest, file
set and hashes before committing. Publications settled during recovery count
toward the next export. Two exporters sharing a destination take turns writing
it. An operator receiving `Busy` can retry the pending export after the other
writer finishes. Earlier generations remain available for builds.

A promoted build points `-Dahead` at one generation's `roots`. That directory
replaces the set of ahead-of-time roots. It omits the packaged core, which
stays on the compiled tier in this build. The CI product selects the packaged
core separately. Each derived runtime carries the task program used for its
own-program proof. Captured turns stay in the deployment. A promoted build
is for that operator's own deployment, whose 32 clean comparisons provide
the probation evidence.

A held request belongs to the turn that produced it. A root or controller boot
uses the task revision. A workspace work or controller residual uses its own
control revision. A boot, work and residual with the same identifier keep
separate stages. Archive version 11 records the exact child and role for each
non-root stage and the attempt key, when present. An imported marker carries
no private request body. A sibling stage cannot retain a selection solely
because it has the same work digest.

A resume, message, park or other revision advance before release makes a stage
stale. A park can commit the same revision an interrupted pump proposed. It
still supersedes that pump. A certification decision ends the attempt's
eligibility for retry. A deferred release keeps its attempt and allowance,
even if an observer joins or stops before the retry. When a task finishes,
the same commit retires local stages of unfinished work that has neither a
certification hold nor a pending cancellation.

A refusal that blocks a root, boot, work or residual deletes its local stage.
A refused cut request that leaves a work's certification hold in place keeps
the stage with it. A retry can reuse a staged attempt only for the same turn.
For example, cancelling with a saved reply uses a zero allowance and cannot
reuse a pump that used that reply with a positive allowance. A start refused
before its first publication deletes the stage it saved. A refusal preserves
an imported marker for an unavailable stage. A turn without a reusable stage
must stage its own attempt and wait for agreement before sending.

An attached session can compare a root request asynchronously. Direct comparisons and asynchronous
runs share the staged attempt's history. While a queued root is comparing or
has a verdict to apply, automatic turns for its children wait across services
in the namespace. Other tasks can run and explicit controls can still supersede
the request. A deferred release rechecks the stage
and current revision and reuses its completed verdict. A turn that stages no
attempt of its own deletes the stale stage without a comparison.
A cancelling turn that sends no request deletes any stage of its subject in its
own commit before its gate, so a fenced gate restarts that turn and a failed
publication leaves no stage behind.
A turn retried under the same control revision, after a deferred comparison or
a crash, compares the original attempt. A fence prevents reinstating a
retained attempt. The turn restarts from its durable state. After a traced
publication, held work begins its next turn at the committed checkpoint.
The stage keeps the original trace and outer capsule in private storage.
If pumping or adopting a compiled plan changes the revision counters on
retry, the owner checks each trace against its own guest revision and
compares the entire decoded capsules apart from their guest and outer
revisions. The original capsule and trace are the ones released on agreement.
A suspended turn continues from its recorded operation. Retiring the
attempt inside that turn's transaction returns any selection it holds and
leaves its key to no later turn. A guarded workspace turn may publish despite
a fence when its segment agrees with the reference and the turn sends no
request. This exception cannot release a held request. A workspace
turn or start deferred before it saved a stage stays parked only until its next
advance, which runs it through the gate again, including on the destination of
a placement move.

Each rewritten pair stays in probation until it fills 32 comparison slots.
A pending mandatory publication reserves a slot. Agreement or mismatch fills
it, and an incomplete comparison reopens it. A matching hold comparison fills
an open slot only. It cannot displace a reservation or count retroactively if
the pending comparison later proves incomplete.
A service skips a mandatory comparison that another service of the
namespace is replaying; a comparison found started with no replay running in
the namespace is charged and run again. Publications continue
when all prepared program slots are pinned. The next available capture resumes
probation immediately, even while earlier jobs await comparison. Certification
buffers at most 64 arrival records per namespace. Larger batches spill
attempt keys and subject identifiers to private temporary files. The transaction
that writes each refusal also settles its capture. During probation up to 64
queued refusals per pair retain evidence. Completing a refusal job frees its
slot. Outside probation a matching adaptive selection queues the capture.
Refusals take pair ordinals and have a separate retention allowance.

Attempt keys come from a block of 2^32 sequence numbers that the namespace
claims durably in its seal file each time it opens, outside the task journal
and the database. At open it also draws a fresh 32-byte origin for the
lifetime of that issuer. All owners in the open namespace share the origin
and the sequence counter. Only the issuer and sequence cross into Kosmos.
A selection takes its key without waiting for storage, even inside a
transaction. A flushing barrier claims the next block once fewer than 2^31
keys remain. A restart abandons the unissued remainder. Within a replay
class, jobs sort by issuer, sequence and then origin. Enqueue inserts a
new job and cannot replace a pending job.

The namespace records a missed probationary capture or a dropped refusal with
the pair and its settlement ordinal in the same transaction. The row identifies the task, optional work, revision, outcome,
obligation, reason and replay estimate. A refused turn's row, like its job, carries
the revision its publication would have carried. When capture bytes existed, the
row also retains the attempt key and original byte count. If the evidence row
alone exceeds SQLite's length limit, the owner records an omission and releases
any matching adaptive reservation. The publication or refusal can still commit.
The operator report keeps the chronological first-32 counters and reports
publications and refusals across the entire probation window, including
separate compared and omitted counts.
Later comparisons can complete the 32 captures while the chronological first-32
coverage still shows its original shortfall. Omitted evidence earns no verdict.

Adaptive certification earns 100 ms of replay CPU per second of eligible task
wall time. Each task has one account shared by its local services. A stream is
one task and rewritten pair. Its opportunity gap sets its sampling window and
idle horizon. Consecutive opportunities within twice the smoothed gap add
eligible time. A longer pause starts a new cadence. The namespace persists
eligible time and service at the reserved estimate with stream settlements
and selections. A funded stream keeps its target and yields to a funded live peer
that can reach its target at its next opportunity and has received less service
per observed eligible nanosecond. Each stream uses at least one nanosecond as
its denominator. Equal ratios favor the lexicographically smaller pair identity.
When a stream expires, its observation is persisted and removed from the live
arbiter. Its next observation can recover its cadence within the same account
lifetime. A new account excludes intervening downtime.

The stream seed and selection count determine prospective sample positions
before execution. Available credit must cover the greater of the estimate and
the minimum first slice. Selection seals the attempt key and reserves the
estimate in the same writer transaction. The task holds that right until surrender, completion,
or close with an unfunded residual. A target-ready live stream may replace a
different stream's queued job before its first slice. Arbitration first refunds
the holder's service estimate. A previously served challenger must still outrank
the holder after adding its own estimate. An unserved challenger bids at zero.
The selection transaction records the surrendered job by key, releases its
evidence and reservation, and debits the new stream. Selection counts retain
both prospective positions. Once any slice has been issued the job keeps the
right through retries. Probation jobs keep their existing service priority.

Before running one recorded step, the owner
seals the worker epoch, slice number, fuel, and full nanosecond charge. The worker
executes in a fresh instance of the native executable. Its soft process CPU
limit rounds the CPU grant up to whole seconds. Its hard limit is at most one
second higher. Neither limit exceeds the corresponding inherited limit.
The first grant reserves 1.5 seconds. The owner keeps one
second for kernel accounting granularity, deducts measured setup CPU, and arms
the worker's profiling timer with the remaining execution allowance rounded down
to microseconds.
Exhaustion retains the preceding cursor
and doubles the grant required for the same step. A kill at a CPU limit the
worker inherited below its grant closes the job as incomplete with reason
`capture`, since a doubled grant cannot raise that limit.

The host must be able to wait for replay workers and account for their CPU
time. When the host ignores `SIGCHLD` or sets `SA_NOCLDWAIT`, the runtime
leaves that choice intact and reports an operational failure before launching a
worker. Replays cannot run until the host can reap its children.

A background mandatory comparison, for a probation or a request hold, replays
the whole capture under a 600-second CPU limit and a wall-clock watchdog of four
limits. One rule decides what follows each replay, from its outcome and the
run history the namespace keeps for its key. A verdict settles the comparison.
Exhaustion doubles the CPU limit for the next run and a watchdog kill doubles
the next watchdog, while that limit can still grow; otherwise the comparison
closes as incomplete. A kill at a CPU limit the replay inherited below its grant
closes the comparison as incomplete at once, since a wider grant cannot raise
it. An operational failure runs the replay again, and the third consecutive
operational failure for one key closes the comparison as incomplete with reason
`capture`; any other outcome resets that count. A probation's next run waits
for the fairness floor's next due turn, so an idle session does not start it
again at once, and later probations are served meanwhile. A request hold's
verdict or final incomplete stays with the staged request until the request
is consumed or superseded. All services in the namespace share that decision.
After any other outcome the task retries the hold when it next reaches the
gate, using the updated limits. A released hold reports the sum of the CPU
and wall times of its runs, excluding the waits between runs. The run history
lives in memory, so it starts again when the namespace reopens. A stopped
replay leaves the history unchanged.

The owner reconciles the child's user and system CPU from `wait4` together with
the parent thread CPU used to load the replay inputs, exchange the result and
store the cursor. An operational failure keeps the evidence and last settled
cursor for another slice. When an adaptive replay returns an operational
failure, the session gives foreground work its turn and can park if idle.
It can retry the slice on the next advance. Losing settlement burns the
entire grant. Probation and request holds draw on separate mandatory
allocations.

The worker starts with the launching thread's signal mask and with default
actions for the signals the daemon catches, so an interrupt, hang-up or
termination signal sent to the daemon's process group also ends the worker
unless the environment ignores that signal. Its channel is close-on-exec before
any other launch can fork: Linux creates it close-on-exec, and macOS creates
launch descriptors and forks under one process-wide launch lock that replay,
placement and helper launches share. No replay worker, placement peer or
helper process inherits another launch's channel. The worker's standard output
is `/dev/null`; it keeps the daemon's standard error.

At startup the executable records the device and inode of its running image.
Linux checks the bound file's device and inode before launch. For the running
product it executes `/proc/self/exe`, which identifies the forked child's own
image across package upgrades. An explicitly bound ordinary path executes through
the verified file descriptor.
On macOS the owner obtains the running Mach-O image's identity from its memory
mapping. Each launch checks the resolved path, starts the new image suspended,
and compares its kernel-reported executable mappings with the bound file before
resuming the worker or sending replay inputs. When the bound path already names
another file, the child exits with status 125. A replaced image settles as
incomplete with reason `origin`.

A queued controller move waits for the current replay slice and takes
priority over the next slice. While another transfer occupies the service's
placement slot, the local controller can still take turns.

Freezing controller placement escrows the task ledger and selected replay
in the source transaction. Its signed offer binds the budget, evidence and
saved cursor. Acceptance restores that right at the destination. Aborting an
unsent offer or accepting a signed refusal restores it at the source. Work-only moves and
offline copies carry no spending authority. Disconnected time earns
no credit. The controller owner can continue its selected comparison while
workspace execution runs on a different site. Controller freeze requires
earnings to cover the ledger's `spent` and `reserved` amounts. A replay that
runs past its budget incurs a separate `overrun`. That charge travels with
the ledger even when the account is closed. It counts toward consumption
and reduces the credit available for later comparisons.

When controller activation copies a pending publication to another work
record, the frozen archive marks the original and each copy with the same
attempt key and revision. It records the count, bounds and root intersection
of the other unchecked publications separately. The signed grant identifies
the one comparison the new owner can continue. A credited agreement clears
that publication on every linked record. Other revisions
remain unchecked, even when their revision numbers coincide. A transfer must account
for the selected publication and all its copies.

SQLite uses its system allocator and filesystem capacity; Protean imposes no
namespace byte quota or fixed SQLite heap. The linked library's actual BLOB
limit is queried at admission. A storage failure during capture publication
fences the owner; reopening retains unknown delivery and cannot reissue the
external call. A fenced owner's database connection reads and rolls back but
writes and commits nothing. A fence closes adapter hand-off first, then writes
into the seal file, bound to the sealed head, the attempts it authorised but
never handed to an adapter and a committed dispatch whose seal failed, with no
write per send. The next open of that head records up to 64 such attempts as
definitely not sent. An attempt already handed, a process
that dies before its fence, and a fence whose record cannot be written reopen
as unknown delivery. No finite reserve promises publication of an unknown-size reply.

Opening a task service, importing, and exporting reconstruct the retained
dependency graph from canonical task, record, event, and operation bodies and
the compiled projection codecs. Saved requests bind to the program identity
decoded from their task's retained image; the launching image does not determine
that historical binding. Registered capability and schema checks still apply.
The audit checks stored dependency edges and
their lengths, and hashes each distinct reachable object once under one database
transaction. Large opaque checkpoints and captures are hashed in streaming form.
Raw captures remain valid retained data even when interpretation would reject
them. A missing edge or altered object fences the owner. This audit grants no
public artifact access and performs no environmental acquisition.
Import uses the same closure validator on its unpublished transaction. Rejecting
incompatible archive data rolls back without fencing the clean destination, so
valid work or a compatible import can follow in the same service. Actual Store
integrity, rollback, and publication failures retain their fencing behavior.

After this cold retention validation, native context preparation can reuse
checked ancestry within the Store's integrity epoch. The pure validator alone
creates an opaque validated context. Its cache binds the exact codec and
declaration order, catalog meaning, complete reference, task, tenant, audience,
profile and application. Each entry retains the dependency root and epoch.
Unrecognized roots must pass semantic validation and checks of every derived
root/history dependency edge before their facts become reusable. Only committed,
sealed storage can populate the cache; import verification uses full validation.
The Store projection boundary reconstructs missing cold retention validation
through the registered codecs before a sealed read view can reuse context facts.
Continuation in the importing service therefore warms normally without requiring
an export or process restart. Transaction-scoped import and audit projections
remain fully validating and cannot populate the context cache.
Reopen, replacement, integrity invalidation and fencing discard the cache.
Unrelated owner commits preserve it, as does ordinary descendant rejection.

Warm preparation reads the current visible history once and validates new
lineage up to an already checked ancestor. It does not reread all historical
captures and prepared requests. Every actual object read still checks its hash;
the cold audit remains required on reopen, import and export. This does not
promise discovery of an arbitrary disk bit flip in unread historical bytes
before every provider request. Validation facts confer no artifact access.

The committed 128-turn fixture reads 129 objects / 60,146 bytes on warm
preparation (one catalog plus each visible history chunk), versus 513 objects /
3,113,116 bytes through the generic v6 reader. Warm ancestry-validation bytes
are zero at 1, 8, 16, 32, 64 and 128 turns; the exact prepared provider-body
hashes agree in both paths. These are returned-object byte counts, not disk I/O
or a latency claim. Exact prepared requests remain fully journaled.

Native preparation and interpretation now borrow a scoped read view. The Store
establishes a SQLite snapshot before checking the integrity epoch, rejects owner
writes during projection, and releases the snapshot even when the adapter fails.
It checks integrity again before returning. Import verification borrows the
import transaction without committing or rolling it back. No projection snapshot
survives into provider I/O; the subsequent publication transaction independently
checks integrity under its writer lock. Generic readers use the same read-view
interface and continue to validate the complete context on every call.

The task owner rotates among eligible tasks. By default a service allows up
to 32 in-flight attempts, with at most one per subject. Its session reserves
that many slots and creates workers as needed. The service also stops issuing
attempts while existing attempts retain at least 512 MiB of request, prepared
input, profile and recovery bytes. The attempt that crosses this threshold
can still run.

The owner separately keeps up to 32 live residents, one per subject.
Moving to another subject keeps a work's resident live. Its outer operation
is already durable from its suspension and must still match when the work
runs again. A live root, residual or preparation resident is retired as
before, which saves its outer operation and observes its realization.
When the table is full, the owner prefers to retire the least recently run
work without an open attempt. It reopens from durable state on its next turn.
The owner also keeps up to 16 admitted runtimes keyed by artifact identity,
so subjects on the same runtime share one admission.

`work.realize` and `work.realize_controller` switch runtimes off the owner. The
owner checks the command, parks the subject's live resident to an outer capsule,
and gives a job that capsule, the guest image, both runtimes and the owner's
certifier and fences. The job restores the capsule on a Host of its own, builds
the target's plan in the shared table and realizes; its switch callback becomes a
message to the owner. The owner checks the command again, together with the
subject's stored state and its fences; if any of them changed since the job
started it rejects the switch and the command runs again, otherwise it commits.
The issuing subject waits and the switched subject takes no turn meanwhile;
other subjects keep running. After a commit the subject reopens from its
committed checkpoint on the new runtime, never from the switch capsule, so its
next turn is armed for certification. Shutdown closes the switch mailbox under its
lock, answers every queued switch rejected and abandons the jobs still running
without waiting for them; a switch sent after that is rejected without waiting.
An abandoned job finishes on its own thread over its own copies of the inputs and
frees itself; nothing it did is committed, so its command runs again when it is
next issued, after the namespace reopens. Without a session the job runs on the
owner thread.

While a leaf is held, another task can take pure steps, present questions,
read its inbox, use saved replies or cancel when permitted. With capacity
available, the owner can prepare a ready leaf for a different subject and
record its attempt while the first is still running. An inference dispatch
also charges the task for an attempt and its request bytes. When the subject
already has an attempt or the pool has reached either threshold, the leaf
waits without preparation or another charge. Callbacks bind the task,
occurrence, attempt and owner epoch. Owned tasks use the supplied allocator
with no fixed task-count quota. Both native front ends use this scheduling
owner.

Queue waits are measured in scheduling opportunities, not milliseconds. A pump
advances each examined task to the logical back and returns after one actual transition;
new admissions append behind existing continuations. With a fixed set of `N`
continuously eligible tasks and continued host pumping, a task has at most `N-1`
peer transitions ahead of its next turn. A drive executes at most 256 Kosmos
steps; storage, restoration and adapter work do not have a wall-clock deadline.
A pumped turn (a selected root's, or one already handed to Kosmos) pumps at most
65,536 base steps per owner pump on every realization, and its resident keeps at
most eight bounded turns before a queued peer runs. A program root's turn is one
published cut on every realization, the core included, and the next peer runs at
the following pump. Every turn of a work on an approved source root is a pumped
turn: its first turn and the turns that `advance`, a cancel or a reply begin.
The deterministic native fixture checks both initial yielders reach execution
revision 1 in two pumps and a newcomer cannot overtake queued continuations.
With one acquisition held and six peers admitted, its 35-pump observation
window shows a second leaf dispatched exactly once, pure and inbox completion,
cancellation, question presentation and repeated yield progress. Answering
that question completes within the next eight pumps.
Those windows are verified upper bounds for that fixture, not measured latency
percentiles or a bound on arbitrary application completion.

The runnable list keeps a cursor instead of shifting every ID on each probe.
Each idle pass visits the current list once without copying the list for every
waiting leaf. A pump can make a second pass after checking for cleanup work.
New admissions still enter at the logical tail. Removal and parking
preserve that order. Membership updates remain linear, and each idle probe still
reads and validates its task and occurrence through the Store.

`zig build bench-native-scheduler -Doptimize=safe` measures this Service path with
the same authenticated native inputs as `check-native`. It fills every attempt
slot with a distinct task, then queues 256, 1,024, 4,096 or 16,384 additional
ready leaves. `scheduler_admission` reports the number of held attempts and
the maximum pump time while bringing those leaves to their requests.
After one warm-up pump, `scheduler_idle` reports seven individual idle pump
times in nanoseconds per size. Setup, admissions, checks and release of the
held attempts are outside the idle timer. The fixture checks the durable head,
queue length and all held attempt identities after each idle pump, then verifies
that no waiting leaf acquired an attempt. It measures neither provider latency
nor the host loop. No timing threshold gates correctness.

The historical cursor comparison below used the former single-slot owner
on arm64 macOS 27.2 with Zig 0.17.0 Safe. Two alternating runs per
implementation gave these medians over 14 warmed scans per size.
These timings predate the worker pool.

| Ready leaves | Prior rotation (ms) | Cursor (ms) |
| ---: | ---: | ---: |
| 256 | 9.317 | 8.982 |
| 1,024 | 36.526 | 37.220 |
| 4,096 | 155.678 | 148.692 |
| 16,384 | 743.775 | 662.181 |

The 16,384-task samples ranged from 721.7–810.4 ms before and 641.4–706.7 ms
after. Smaller-case ranges overlapped, so this does not establish a speedup for
every size. In that comparison the cursor removed about 4 GiB of ID shifting
per 16,384-task idle scan. Store reads and decoding remain. Admissions and
removals still perform linear membership work, and admission may shift IDs to
preserve the logical tail.

Each drive publishes an outcome and owning checkpoint receipt together. The
Driver retains the receipt before storage publication, including if that commit
fails and fences the namespace. Switching tasks transfers the committed receipt
without serializing the state again. Receipts convey only local native custody;
durable copies remain ordinary data under the namespace owner.

`agent-host/2.2` retains bounded transport windows: framed RPC, output
backpressure, and artifact/event pages. These do
not accumulate into task-lifetime allowances. Parked tasks and archive records
have no application count cap. Status reports `pending_message_count` and a
bounded `pending_messages` view with `pending_messages_truncated`; `task.events`
provides the complete message history in pages. The inbox itself retains every
accepted message until its authored consumption or terminal disposition.

`task.status` also returns `inference_observation` with three decimal-string
counters from the task owner. `admitted_attempts` counts admitted inference
acquisitions, including attempts later established as definitely not sent.
`request_bytes` sums their prepared request lengths, or encoded request lengths
when no preparation exists; it does not measure input tokens or transport bytes.
`known_output_tokens` sums available output-token observations from interpreted
captures. Missing or uninterpreted usage is excluded, so this is a lower bound:
zero does not establish zero consumption. These observations survive restart
and replay with the task's retained accounting. Reading them does not dispatch
work or enforce a spending limit, and they do not report prices or a complete
bill for remote execution.

A refusal while a turn's attempt is open does not stop the host. The refusal
can come from Kosmos at any call the turn makes while its attempt is open, or
from the owner at its cut. The owner counts it on the subject's own turn row
(the root operation, which the first refusal creates if absent, the residual or
work record, or the controller succession for a controller boot), per premise
digest: the executable (with the Kosmos it links), profile, and the runtime of
the subject's own turn (for the root, the controller runtime and realization
revision). For transient refusals (`OutOfMemory`, `Busy`, `RegistryFull`),
the owner waits 100 ms after the first refusal and 200 ms after the second.
The third refusal blocks the subject. This pattern repeats every three
refusals until the eight-refusal limit. A process restart drops the pending
deadline. The refusal count survives both restart and resume, so a second
refusal after a resume still incurs a 200 ms wait. A transient refusal takes
no pair ordinal. After a transient refusal, every turn, the controller boot
included, retries from its last committed state, under that state's key when it
holds one; a turn that has begun advancing re-runs at most the slice since its
last suspend. Once the resident has armed the attempt, `OutOfMemory` or
`Capacity` while the attempt is open drops its
evidence and retries the call once in process, before the first of those three
tries. The dropped capture's key and size survive suspension, including a
restart without a pair. A paired publication or a refusal that settles the
attempt records them. A base publication without a pair takes no pair ordinal
and ends the turn without a report. A retry that re-adopts the committed
record under the dropped key, or that runs under a new key because the dropped
key was never committed, captures again what was dropped, and nothing is
recorded. Every driver end (retire, discard, close or lose) first marks the
driver ended. It then surrenders a key the driver holds unless a committed row
holds it, releases the program, and tears down the resident. If a step fails,
the driver stays lost and retries the unfinished steps. It retains any key it
has yet to surrender. While it still holds the resident, it fences the
resident's namespace, including for a suspended controller boot. The private
resident of a realization job has no namespace. Retrying its cleanup leaves
the owner's switch decision intact. If Kosmos has already
published and the driver fails before handing the publication to the owner,
the resident fences its namespace before returning the error. A refusal is recorded in
the same commit that removes its key from the turn's row. If that commit fails
with a settlement outstanding, the namespace is fenced. Restart restores the
previous committed turn. A non-transient refusal blocks the subject, as does
the third, sixth or eighth transient refusal. The `blocked` event carries
`error`, `class` and `count`. The subject parks with
`publication_refused` unless a work's `request_cut` preserves its certification
hold. In that case the work keeps its blocker and the refusal belongs to the
work, leaving any root hold intact. While a refused root turn or controller boot
blocks the task, `task.status` returns `refusal` with `error`, `class`, `count`
and `reason`. Under unchanged premises, while the turn's certified pair is not
fenced, `task.resume` then fails with `PublicationRefused` (-32012, the same
`refusal` in its data) after a non-transient refusal, after 8 refusals, or at
the reopen that reaches the limit. Its recovery is `cancel_or_change_premises`,
or `change_premises` when a cancel of that subject would be refused. A work or
residual `advance` is rejected with `PublicationRefused`, and a later commit
clears the blocker. Each resume of a root, residual or work turn in flight,
and each cancel of a root turn in flight, counts a reopen. A preparing boot
starts counting resumes only once it carries a refusal. The eighth
blocks it with class `unclassified`. A suspension resets the count only when
its capsule advances beyond the turn's recorded position. The outer revision
and its distance from the start of the turn must both increase. A pending
operation keeps that starting revision across suspension and reopening.
A fresh position without a capsule starts at the current revision floor
(or one if the floor is absent). An unchanged position keeps its original
start when the floor rises.
If the position names a capsule, the provenance must also match.
Replaying earlier or equal slices keeps
the count even when a restart raises the revision floor. A refused boot
restarts from scratch, so each subsequent reopen counts until the boot
ends. When cancellation replaces a recorded turn, it starts with its own
reopen count. This applies when cancellation discards a guard reference
or takes over after a denial or certification hold removed the capsule.
When a queued cancellation takes over a recorded root turn at denial,
the owner records denial and abandonment in successive revisions of one
transaction.
A retained operation still carries its count, as does a retry of the same
cancellation.

A cancel ends a root, residual or work turn that carries a refusal, including the cancel
the owner issues to a residual when its task is cancelled. Its attempt key is
decided, its commit advances the turn's execution revision, and the
cancellation runs from the last committed checkpoint. If a root or work owes
a saved reply, the first cancellation ends the refused ordinary turn and
keeps the reply for delivery with zero guest allowance. Another cancellation
cannot reset that delivery's refusal count or replace cleanup after the
cancellation has taken effect. A cancel is refused when the refused turn is
itself a cancel. An owner-issued cancel refused this way is
recorded once, as a task transition that advances the task's revision, and not
retried until the residual or its premises change. Recovery compares the
decoded residual, control revision and premises of the cleanup event.
A later park or cancel identifies its residual by the published subject.

Each root publication records the prior controller and checkpoint. A commit
records the resulting pair, which can be identical after a yield. Abandonment
keeps the prior pair and records the restart floor above any discarded
capsule. Recovery carries that floor into the next turn. Committing or abandoning
the turn clears its record, as does a cancel that ends it. A denial or restart
that preserves the turn keeps its record. A change of premises or a fence can
lift the refusal without ending the turn. A refusal of task
admission or work start fails that request with the refusal's `error`, `class`
and `reason`, and blocks no row. A refused controller conversion start fails its
succession the same way, `OutOfMemory` included, and leaves the host running. A
refused observer successor leaves its last fold with a `publication_refused`
diagnostic instead. A controller boot retries transient refusals as above and
fails its succession with the reason on any other refusal. A guest that loops is
not refused; it keeps running.

Orderly shutdown discloses every owned recovery task in order through bounded
`server.recovery` notifications followed by one `server.closed` notification.
Each carries `mode`, `disposition`, and a `recovery_tasks` page; concatenate the
pages, including the final one, for the complete list. A small or empty list needs
only `server.closed`. Pages contain at most the advertised `recovery_task_page`
IDs and advance only after entering the output queue. Frame limits, backpressure,
and the existing shutdown delivery deadline remain physical transport boundaries;
they do not limit retained task count or remove durable recovery records.
Parking does not wait for certification replays. After `server.closed` the
stdio host stays up while a replay worker runs, until the shutdown delivery
deadline; it then kills and reaps the worker and exits. The `run`, `resume`,
`respond` and `cancel` commands wait for their replays at most 5 seconds from an
interrupt, or from parking when there was none, and then stop them the same way.
A stopped probation or adaptive job is charged for the lost run and runs again
after restart; a stopped request hold is issued again when its task next reaches
the gate.

### Explicit recovery

Initialization requires an offer containing `agent-host/2.2`; clients offering
only older versions are rejected with the supported version. Discovery publishes
one method set and one immutable protocol schema, including `task.reconcile`,
recovery availability, and reconciliation events. The client JSON mapping is
`agent-client-values/1.1` for every application, including nested optionals.

For an unknown occurrence, 2.1 status includes `recovery` with its original
`occurrence_id`, `attempt_id`, and available `mechanisms`. Submit
`task.reconcile` with those IDs, `task_id`, `expected_revision`, a stable
`client_operation_id`, and `recovery: {"mechanism":"rederive"}`. Keep all
parameters unchanged when replaying that operation. The receipt identifies the
reconciliation and reports its current `pending`, `unresolved`, `capture_admitted`,
`reply_settled`, or `not_sent` status. Capture admission alone does not establish
a typed reply. Replay the unchanged operation to read its current status.

For retired-controller cleanup, pass its `residual_id` to `task.status` to select
that residual's recovery observation, including after the task has completed.
The residual identities are available through current-controller description and
`work.inspect`. Until the retired controller's cancellation takes effect, its
handoff belongs to the previous controller. Status returns null recovery and
offers no disposition for that handoff. For an unknown cleanup request, the
task revision and original occurrence and attempt IDs feed the same
`task.reconcile` command. An empty mechanisms list reports that this
host has no available recovery mechanism for that occurrence.

Pure recovery is compiled for frozen snapshot operations and admitted generated
tools. Admission validates the original bindings and seals a pending reconciliation
before scheduling computation on a worker. The callback receives owned
request, prepared-input, and profile bytes plus a cancellation signal; it has no
Store reader or environmental authority. The control loop and unrelated eligible
tasks continue while recovery runs. It does not invoke the original environmental
adapter. Original ambiguous-delivery history,
prepared inputs and captures remain private, including after archive import.
The provider currently has no receipt-retrieval adapter: its mechanism list is
empty and a rederivation request records an unresolved result without another
inference attempt.

An unsupported, unavailable, inconclusive, or rejected pure derivation records an
unresolved result and preserves the unknown attempt. Replaying its operation
returns that receipt after restart. Callbacks return these non-results explicitly;
errors remain operational failures and leave the pending reconciliation for
restart to mark interrupted. They do not certify a semantic non-result or permit
another invocation. Restart and import interrupt pending recovery without
automatically recomputing it. A new cancellation interrupts queued or running
recovery while preserving unknown delivery. Cancellation requested before a later
explicit reconciliation remains pending until recovery makes it legal to apply;
it does not prevent that reconciliation from computing a result.
If cancellation commits but interrupting queued recovery fails, the namespace is
fenced until reopen marks that recovery interrupted. Retrying cancellation then
returns its original receipt without dispatching recovery.

A capability with a compiled receipt adapter also advertises `lookup` when its
current grant permits retrieval. Selecting it seals a pending reconciliation and
receipt before dispatch through the worker pool. Replays cannot launch another
lookup, and a competing operation for that attempt conflicts while one is pending.
The pure verifier authenticates returned evidence against the original request,
prepared bytes, task, attempt, frozen profile, and ordered resources. Only verified
capture evidence or non-invocation proof can change the occurrence; inconclusive,
unavailable, or rejected evidence preserves unknown delivery. Non-invocation proof
permits cancellation, while another dispatch still requires explicit resume.
Receipt verifiers return semantic non-results explicitly as `RecoveryFinding`
values. Any verifier or input-read error remains an operational failure: it
does not commit a completed reconciliation, and restart records the pending
lookup as interrupted. Errors never certify rejected evidence.
Message and cancellation revisions do not invalidate the lookup's completion.
Restart or import marks a pending lookup interrupted without invoking a provider.
Evidence and predecessor reconciliation bodies stay private and are verified again
during archive admission and cold retention audit.

## Saved state and portability

Application 9.0.0 starts in a new namespace with state format 40, adaptive
invocation v13, context v8, and output v5. This executable refuses older
namespaces, including format 22 and development formats through 39, before
opening the database. Archive manifests and placement grants require version 11.
Recovery uses distinct receipt keys for owner-issued workspace operations,
cancellations and automatic placement imports. A client receipt with the same
operation ID cannot satisfy an owner lookup. Automatic transport sends an empty
`accept_staged.operation` and retries through the signed transfer decision.
A nonempty operation remains a client ID, even if it spells the transfer digest.
Placement reports use signing domain `protean-placement/3/report`.
Keep each existing task's original namespace, image and exact executable.
Continue the task with that executable. Do not migrate its continuation
or delete old state as part of an update.

The optional installer retains the current executable and its observed build
manifest under a content-addressed runtime directory before switching the
default executable:

```sh
node tools/native/install.mjs zig-out/bin/protean "$HOME/.local"
```

The successful terminal `native` job retains the Linux x86-64 archive for
14 days. Match its commit, attempt and SHA-256 with the job summary. From
the unpacked archive, run `node install.mjs ./protean "$HOME/.local"`.
For a local build, use the `-Dahead` recipe above for the CI product's
core selection. A build from the same commit can use a different tier
and have a different executable identity.

Its JSON output names `previous` and `current` executable paths. Keep the previous
path with the corresponding state-directory location, and use it for the old
task. The installer does not modify namespaces, move task data, or grant a new
binary authority over an old task. `bin/protean` selects the new executable;
`lib/protean/runtimes/SHA256/protean` remains independently runnable. New task
namespaces must use distinct paths. This helper requires Node only at install
time, not at runtime.

`test/protean/workspace_runtime_retention.mjs OLD_BINARY NEW_BINARY` exercises a
baseline task parked at a real question, installs the successor into a temporary
prefix, and answers/completes the old task through its retained original binary.

A saved task is bound to its exact image, runtime artifact, schemas, profile,
resources, and application identity. New binaries do not inherit resume authority
from an equal version string. Within the current format, restart and recovery
preserve those bindings and never automatically redispatch an ambiguous effect.

Checkpoint export/import verifies canonical schemas, object closure, occurrences,
captures, event facts, receipts, and compatibility before admission. A valid
archive is not permission to expose private captured data as a public artifact.
An interrupted import does not create a partly authoritative task.
Unknown delivery and uninterpreted captures can be archived, including captures
whose response framing fails interpretation. Import keeps these tasks parked,
preserves recovery receipts and the original private evidence, and does not
invoke an adapter. A captured response still needs its original interpretation
before reply settlement, or a cancellation that disposes it after its adapter
refuses it; an unknown attempt still needs explicit reconciliation.
Export refuses an occurrence with an active environmental dispatch.
Checkpoint export and placement freeze preserve a pending dropped-capture
report separately from the saved attempt. The report follows the publisher
and its turn, even when the turn has no outer capsule. Import checks the
execution and realization revisions, cancellation state and applicable boot
inbox position before restoring it. The report grants no execution or replay
rights. Re-adopting the original capture can still discharge it without an
omission.

The archive lists every subject of the task that holds a request stage. Export
refuses a stage whose subject is not parked under a certification hold; a
root's newest blocked event decides whether it is. A refusal published with
blocked work or a blocked residual in the same revision belongs to that child.
An owner cleanup refusal names its residual directly. Neither changes the
root's hold, and both can occur after root completion. Import marks exactly the
listed stages unavailable, so those subjects stay held, and refuses a listed
stage whose subject is not held. If a later refusal replaces the certification
hold, the imported marker remains. Export and placement then fail with
`UnsettledOccurrence` until the subject regains a hold or consumes the marker.

Authenticated placement transfers work and controller custody through signed
offers and decisions. Runtime selection, canonical guest cuts and exact outer
capsules travel through that owner. Copying an archive alone does not transfer
exclusive custody, credentials, or authority over ambiguous effects.

## Verification boundaries

Linux qualification runs on native Ubuntu x86-64 GitHub Actions runners with
Zig 0.17.1. Use native macOS checks for local feedback on Apple silicon; do not
reproduce required Linux CI through Rosetta, QEMU, or an emulated local container.
Cross-compilation and local emulation do not substitute for the Linux CI result.
Preserve execution tracing, user/mount/PID isolation, every required assertion,
the 600-second limit for each local qualification lane, and CI's 900-second
ordinary build stage and 600-second run stage. The LLVM product build has
a separate 1,500-second limit. The AOT promotion proof has 5,400 seconds
to build and 600 seconds to run.

`check-protean` checks reusable authoring, compile-time rejections, and independent
wire fixtures. `check-native` checks native owners plus the adaptive and HTTPS
peers. The peers run copied binaries under OS execution/file boundaries, using
controlled provider replies, real transport, kills/restarts, cancellation, tool
construction/reuse, and independently altered archives. No paid model calls run.

Required verification is the essential set run by `zig build qualify`. It
includes TigerStyle, `check-protean` and `check-native-https`, the packaged
product's smoke and placement checks, and the direct x86-64 product on Linux. An
independent downstream build must match the product's identity. Hosted core lanes run
the complete native task-owner and general workspace suites. The direct and
lockstep groups run realization-specific owner laws and certification plus
crash recovery. The placement check also launches the product on direct.
CI builds each product and test executable once in its build stage and runs
the downloaded builds in its run stage. See [CI](../.github/CI.md).

The storage lane runs native runtime units and core crash recovery. The
remaining owner support checks, adaptive and projection suites,
`check-workspace-semantics` and `check-recurrence-driver` remain local
diagnostics.

`check-native-recovery-crash`, included in `check-native`, kills the owner process
at the [crash points](../test/protean/native_recovery_crash.mjs) for original
acquisition, receipt lookup, control submission, lease issuance, child work
and controller execution. Two fresh processes reopen each surviving namespace
and check occurrence state, interruption status, exact capture retention,
receipt replay, private evidence access, and token accounting. Recovery never
repeats an original invocation or starts a lookup without a new explicit
admission.

`node test/protean/installations.mjs` drives a clean public downstream build. Node
stays outside the product boundary; absolute Node/Python launches are denied
inside it. Setup, package acquisition, emission, `addNativeSystem`, install,
`describe-build`, and the offline demo execute there using native tools.
`check-workspace-semantics`, included in `check-native`, sends newly constructed
source through Horos's independent source oracle and native Kosmos. Passing
`-Dworkspace-wasm=/absolute/path/to/kosmos-kernel.wasm` additionally compares exact
native/WASM outcomes and alternates checkpoint producers. The oracle and embedding
are the authenticated dependency implementations, not production dependencies.
The deployment mobility lanes use `build-runtime-mobility-peer`, which only emits
the same authored source and inspects published clone-phase objects. Its source
transport is byte-identical to the full peer. Its capsule inspector is shared
with the full peer and neither restores nor advances execution. The full peer
remains in correspondence qualification, including native invocation, independent
source comparison and capsule export/import.
The same check exports a synthetic capsule during an actual clone operation.
The importing peer restores it, rejects a second custody claim and republishes
the outer checkpoint. Its bytes must match the exported checkpoint before
execution advances. Both peers must reach the same next guest checkpoint.
For native platform comparison, build `build-workspace-peer -Doptimize=safe`
on each host.
`zig-out/verification/workspace-semantics capsule-export` emits a qualification
packet; `capsule-import` reads that packet on stdin and emits the next canonical
guest checkpoint. Compare both directions byte for byte. This fixture has no
environmental authority; `check-native-runtime` separately exercises real signed
custody transfer, controller succession and cleanup between native processes.
Use `check-workspace-runtime-retention -Dprevious-runtime=/absolute/path/to/protean`
to exercise an actual prior executable through a temporary installation.

The opt-in [model-use evaluation](../tools/evaluation/README.md) compares ordinary
actions, pure generated computation, and retained interaction on identical
evidence. Normal checks use controlled replies and make no paid inference calls.
