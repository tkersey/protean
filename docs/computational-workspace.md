# Model-directed computational workspace

The adaptive controller can construct a parameterized Horos program, run it on
independent inputs, retain unfinished work, answer a typed port, or explicitly
delegate an interpretation. Its ordinary actions remain available while a child
waits. The controller can leave the question unanswered and pursue another
method. This is a capability, not a prescribed investigation sequence.

The canonical model interface is `program`, `work`, and `context` in
`src/workspace_contracts.zig`. Short action examples and port/policy observations
are in [the application guide](../examples/adaptive/README.md#construct-and-retain-computations).
The previous `tool_build`/`tool_run` action route is retired in this image.
Component recipes remain an input to the shared program build owner.
Build references identify stored construction documents. A typed source value
must have the exact source-document schema; other frozen runtime values reject
before build expansion. Ordinary value and source inspection remains available.

## Construction and authority

`runtime/native/source_records.zig` derives a versioned transport from the linked
Horos records. It carries no callbacks. Strict decoding and
`source_preflight.zig` check fields, indices, forward dependencies, and unused
declarations before Horos's source checker/lowerer. `program_construction.zig`
rejects raw protected and external identities. Model-selected exposures cause
`workspace_driver.zig` to construct ordinary typed handlers; the compiler still
checks captures, regions, cleanup and linear/multi-shot use. Explicit capability
attachments retain their identities. Repeated alternatives instantiate a real
resumption rather than copying or restarting the whole work item.

`dynamic_values.zig` projects actual canonical descriptors. Integer/byte/text
conversion does not infer types from JSON shape. Internal computations,
capabilities, cells and resumptions cannot cross this export boundary.
Program admission does not certify that an algorithm answers the user's question.

`workspace_build.zig` runs compilation on the existing worker using immutable
inputs. The Service owns the Store and task residents. It validates the
capture and publishes the program, schema/source/image closure and operation
receipt in one transaction. Same-image recompilation establishes exact image
identity; behavioral comparison never substitutes foreign request digests.

### Checked consumer construction

`program.inspect` with a `consumer` target selects an owned program, function
and binding term. It returns a paged Horos consumer inspection bound to the
exact source identity, including input and answer schemas, actual argument
bindings, retained variables, other producer uses and eligibility blockers.
Inspection cannot grant a transformation proof. Source and target diagnostic
IDs belong to their respective programs.

`program.build` accepts `source_kind: "source_derivation"` through its existing
worker and publication transaction. `program.describe` with
`source_derivations` exposes the complete record schema. The version-one
`protean-horos-source-derivation/1` document contains `predecessor`, `original`,
`candidate` and finite `steps` in addition to `version`. The constructor
preflights both modules, checks the predecessor digest, and asks Horos's source
relation to validate the actual candidate and every step. Ordinary authority,
lowering and interface admission then apply. Failure publishes no program.
Input may be JSON text, a stored source, or a retained value with the exact
derivation-document schema. Equal-looking JSON with another typed schema rejects.

For example, inspect the bound call in `source.examples.consumerComposition`,
compose it with Horos's `source.consumer.compose` on that source and site, then
place its candidate and record steps in the derivation document. Submit it
through `program.build`, inspect any rejection, and run the admitted program on
the desired inputs. A well-typed result-changing candidate rejects at the
relation phase. A known continuation mismatch can additionally report
`continuation_contract`, including source/target domain and contract dimension.
The ordinary rejection variant and its encoding are retained when no detail is
available. Existing published programs and replay receipts survive failed builds.

The result is a new guest image, not a realization switch for the ancestor.
It cannot inherit an ancestor checkpoint through this constructor. Fixed-guest
derivation and recovery continue through their existing separate owners.
Logical-context inspection uses an explicitly disclosed immutable frame value
and a separately scheduled query, as described below. These capabilities do not
establish that a model finds useful candidates or saves tokens; no live-model
evaluation is included.

## Retention, effects and context

The existing Service queue schedules roots, child work, controller preparation and retired-controller cleanup under one task. A work record binds the
program/input, Kosmos checkpoint, execution/control revisions and run policy.
The existing occurrence engine binds external delivery to that exact subject.
An optional driver port exposes a typed command, not a raw stack or settlement
capability. Ordinary Horos BPI3 admission and program-relative PST3 restoration
remain separate checks.

`context.expand` on a port pages its full payload. A failed work observation
includes a `failure` reference; expanding it pages the full failure value.
Inspection previews remain bounded, and every page reports its byte range and
whether it reaches the end. If a compact value's expanded JSON length exceeds
`u64`, its automatic preview reports `{"error":"Overflow","complete":false}`
alongside the retained reference; explicit expansion reports `Overflow`.
The operation remains admitted. These reads use the existing task-owned records.

All authoritative workspace mutations commit through `workspaceCommit` or the
existing occurrence transaction. Kernel publication precedes durable receipt
transfer. If Kosmos refuses trace capture, the owner rejects a new start or
records the refusal against the existing work, preserving its last committed
guest cut. A storage failure after publication fences the owner. Receipt replay
returns the original immutable work and occurrence observation even if either
has since advanced. Ordinary workspace replies retain the inputs to their
projection: immutable content, historical work/checkpoint observations, or the
matching operation receipt. Import re-renders these replies and checks work
claims against Kosmos; a changed reply and recomputed digest are insufficient.
Initial inputs retain either the explicitly selected value's ancestry or the
constructor's empty-source hypothesis. Equal payloads cannot substitute a
different derivation across the current record and its publication history.
Scope and wait observations also use the retained event prefix. A workspace
authorization callback can encounter a view or consumer observation that the
task has yet to acquire. The occurrence retains the journal position of that
lookup, even if the callback handles the absence and returns a command.
Replay uses that prefix for membership. Command execution still checks current
custody and readiness. Captured native
rejections carry diagnostics only, with no result or authority references.
Applied-cancellation markers on both root and child checkpoints must agree with
the kernel's actual reason, including the outermost exit of unfinished cleanup.
Admission reads the public checkpoint graph without advancing cleanup.
Parent-wait eligibility and queue capacity are prepared before
the transaction commits. Capture and interpretation can remain staged through
pure computation until dispatch, publication, idle wait or close. A failure
while notifying a child rolls back the failing transition and seals earlier
transitions before fencing. If the process dies or SQLite has already rolled
the whole transaction back before sealing, the original physical attempt
recovers as unknown. Completed
delegated answers remain eligible for delivery after explicit task resumption.
Host shutdown preserves admitted child scheduling intent; reopening alone does
not resume execution, and explicit controller parks remain parked. Task
cancellation also reaches unfinished children after the root has completed,
without replacing its saved result. A new cancellation request after reopening
can continue already admitted cleanup. A request after the task and all its
children finish can leave the cancellation reason unset. If a later child
move requires cleanup, the first request that installs a reason owns it.
Lookup and replay still return each request's original receipt.
A fresh parent cancellation resumes cleanup that was explicitly parked or
held for certification. A pending cancellation can reach the child once even
if a certification hold intervenes. After acknowledgement, a later park or
certification decision stops automatic cleanup until a new cancellation.
An unresolved delivery still needs a disposition for that exact occurrence
and attempt. A retry can use an existing matching disposition.
Cancellation may retain pending cleanup or unknown delivery. Neither is rendered
as successful disposal. Independent work is interleaved; alternative tokens stay
inside their work's checkpoint and do not imply parallel parent agents.

`workspace_instrument.zig` constructs an ordinary single-effect child only after
an explicit authorized snapshot/model delegation. Revocation is checked before
dispatch. A pending input alone creates no acquisition. Direct answers are
hypotheses, pure results have computation ancestry, authenticated source slices
have acquisition ancestry, and delegated model answers are judgments.
Import binds each completed instrument's result and answer provenance to its
actual admitted reply, including unavailable answers. A valid checkpoint alone
cannot substitute a different instrument reply.
When a model request has a byte limit, compact JSON measurement rejects oversized
selected values and port observations before their logical elements are allocated.
The final request still checks envelopes and escaping against the same limit;
this is not a general memory ceiling.

Values, sources and views have task custody as well as content identity.
Acquisition records bind the exact frozen source universe and slice; computations
retain their exact inputs, program and work. There is no cache keyed only by an
equal result payload. A new source universe cannot silently reuse an old absence
claim as evidence about that universe. `context.select` changes the next context
epoch; prepared requests remain frozen. It cannot remove policy, user messages,
active skills or action availability. Omitted evidence remains expandable.
Provenance expansion folds source references into the requested byte range,
preserving their order and multiplicity without retaining the full expanded JSON.
It still loads and validates the stored provenance metadata; paging is not a
constant-memory guarantee for all retained state.

## Executable consumer presentations

Projection is optional. `context.select` accepts either
`{"tag":"values","value":[value_reference]}` or
`{"tag":"projected","value":completed_result_reference}`. Both use the
existing view owner and request renderer. Selecting a view performs no inference,
answers no port, and adopts no controller.

Use `context.inspect.consumer` with `target.controller` or an authorized exact
`target.model` to obtain an owner observation. The observation binds the task,
controller epoch or pending work/port generation, instruction revision, protected
interface and model profile. Optional `required_current` work revisions are
checked explicitly. Ordinary progress does not invalidate historical inputs;
changes to the bound consumer or required-current subjects do. An observation
reference grants no additional access, and copying its fields into authored data
does not create an authentic observation.

`program.describe` with `projection` exposes the envelope schemas and a minimal
ordinary-source example. Build that source using `program.build`, materialize
`ProjectionInput(T)` with the observed consumer and actual typed data, and execute
it using the ordinary work operations. The result is `ProjectionResult(U)`:
the canonical `ProjectionProposal` followed by an independently typed payload.
The proposal returns the same consumer reference supplied in its actual input.
Its ordered blocks select authorized values or acquired UTF-8 source slices,
render the exact computed payload, or provide attributed explanation text.
Explanation text cannot assign provider roles or protected instructions.

Selection verifies completed execution, checked purity, the input/result
relationship, consumer authenticity and reference custody. Computed content
retains the provenance of its actual input and work; transformation does not
turn hypotheses or judgments into acquisition. Use `context.materialize.sources`
to retain the evidence supplied to authored computations. A partial source slice
or an empty selection does not establish absence over the original domain.
Admission establishes structural permission to use a presentation, not its truth
or adequacy for the task.

Delegated model answers retain judgment provenance from the context actually
selected: ordinary values, or the projector result and its selected values.
The projector result retains its computation inputs. Ordered and repeated
sources remain visible through answer inspection and archive recovery.

Preparation rechecks the consumer and renders the selected data together with
protected user/policy material, skills, action declarations and the causal suffix.
The final serialized request is budget checked. Each immutable preparation links
to its selected view, which retains the actual result, work, program, input and
consumer observation. View publication and request preparation remain distinct
events. Each preparation retains its event cut and exact attempt; response
interpretation and archive validation reconstruct the applicability decision at
that cut, including whether a selection or delegation had published the view.
Archive admission also checks applicability immediately before every selection
or delegation publication. An earlier valid selection cannot authorize later
republication after an amendment or required-current change. Later changes do
not invalidate a selection that was valid at its own publication cut.
The retained completed projector snapshot must precede the selection or delegation
publication. Completion later in the journal cannot validate an earlier selection.
Publishing the same view later cannot change an earlier unavailable-context
rejection. Missing preparation evidence makes an archive inadmissible. Fresh
operations check their own current cut. Replay returns its historical receipt
without selecting or dispatching again. `context.expand` exposes scoped proposal
and provenance observations; private provider captures remain private.

Receipt lookup reconstructs the original preparation at its recorded cut while
retaining current recovery-authority checks. A confirmed not-sent request must be
rearmed before retry; that fresh preparation checks the current consumer again.
Replacing or clearing a selection invalidates prior opaque reasoning while
preserving protected material and complete call/result pairs.

Native context preparation returns complete requests by default. The seed and
stock successor explicitly request a checked-responder template: full rendering
and budget validation happen before omitting the intermediate action declarations.
The checked responder reconstructs those declarations from its compiled catalog
before model admission. General controllers use complete requests; forwarding a
compact template directly fails declaration binding. The captured preparation
mode is replayed with the same immutable inputs.

The seed and emitted successor expose projection preparation rejection and
return once to ordinary context. If ordinary preparation also fails, they park
with a recoverable question. Recovery preserves the task and its unfinished work;
it cannot discard protected material to fit a budget. The controller may acquire
missing information, expand existing evidence, choose another representation,
use ordinary selection, or report an incomplete result. No compulsory refinement
cycle is imposed.

`examples/adaptive/projection_example.zig` supplies ordinary producer, inadequate
projector, comparison and repaired-projector sources for a finite scan. Its
domain-specific outcome distinguishes a supported counterexample, exhausted
declared domain, and incomplete coverage. Exhaustion requires successful coverage
of every distinct member of the known domain at the same identity and revision;
duplicate visits cannot fill a missing member. These are authored computations,
not native semantic certification or evidence of live-model efficacy.

The [directed interface-repair evaluation](../tools/evaluation/README.md#directed-interface-repair)
starts from that Boolean collision, lets a model construct and select a replacement,
and tests the frozen program on ten fresh scans. Its reports bind selection to
actual prepared requests and measure supported downstream decisions and costs.

## Semantic source, observations and construction

These operations compose through the same program, work and context owners.
They do not prescribe an analysis sequence or require a runtime replacement.
`program.describe` with `semantic_candidates` returns the actual proposal and
indexed-source schemas, checker identity, permitted roots/checkers and guard
availability.

`program.inspect.target.semantic_source` names a retained runtime, a work with
exact execution/control/realization revisions, or a controller cut/action.
Its sections are `summary`, `generic`, `selected`, `helper`, `evidence` and a
pure generic-source `slice` selected by function ID. The source exporter uses the compiler's
construction owners. The summary binds the guest image, actual runtime,
source digests, helper roles and root/derivation identities. Selecting a derived
runtime changes its selected-source observation; stale cuts reject instead of
silently inspecting a different evaluator. Controller actions use their returned
interaction/epoch/realization target, not a guessed global runtime.
Inspection returns a reusable `subject` and the code's `runtime_identity`.
Only retained selectable runtimes also return a `runtime` reference; packaged
execution keeps its exact work or controller subject and guest binding.

`context.materialize.input.semantic_source` retains a typed source document for
the selected generic module, selected module, helper or pure slice. It binds the
exact runtime, guest and frozen observation. An ordinary generated program can
consume this value and compute another source/evidence document. Source and
evidence inspection is paged; materializing a module deliberately retains the
whole typed module. Merely declaring a `kosmos.semantic-service` effect in
ordinary source, including unused source, cannot acquire the private bridge.

The optional `references: true` materialization selects a distinct typed
`IndexedDocument` containing `version`, `module` and `references`. The default
retains the existing version-one `Document` and does not construct an index.
Kosmos binds the index to the selected module's canonical source digest. For each
source catalog kind and declaration ID, its reverse-reference rows contain the
sorted, unique declarations that refer to it. These are complete source facts;
the host does not select a transformation, target, rewrite or proof rule. An
ordinary program can consume the index to perform those decisions and produce
the same independently checked candidate format.

Materializing references performs work and allocation proportional to source
catalogs and reference edges, then retains the complete typed index alongside
the module. Existing materialization limits and allocator failures still apply;
the index adds no implicit truncation or fallback. Retained provenance includes
the selection, so replay and archive validation reconstruct the same canonical
module and index rather than trusting a submitted index. Requesting references
does not grant execution, publication or runtime-replacement authority.

`work.observe` selects an ordinary program, a `guest_view` source, an initial
accumulator and an explicit policy. Its input is the typed product
`[[ObserverEnvelope, View], Accumulator]`; its result is `[Accumulator, Result]`.
The envelope binds the actual publication, cursor/gaps and control observation.
A successor fold names its
`previous` work; ordinary work state retains progress and results. Inspection
exposes `observer.previous` and `observer.successor` as work references. Follow
successor links to the current fold and use its inspected revisions with
`work.stop_observing` to end that subscription. Policy chooses
`sampled` or `lossless` delivery, cadence, `publication` or `one_guest_step`
granularity, and explicit or owner-scheduled continuation. Sampling reports gaps.
Lossless delivery blocks source progression with `observation_blocked` until the
fold finishes; `work.stop_observing` explicitly ends the subscription. A later
explicit source park remains parked after the fold finishes. An observer failure
does not become a guest-language failure. Failed successor preparation retains the
last completed fold and an `incomplete` diagnostic bound to the source publication
and runtime. A refused successor start reports `publication_refused` there. It
does not retry that source revision automatically or release a lossless
subscription. Sampling can continue when the source revision advances.
Historical replies retain the blocking state of their original event prefix.
The envelope reports `one_guest_step` only for an observed segment containing at
most one guest step; an already pending larger segment retains its actual scope.
Archive admission checks the count by privately executing the retained segment
with its original control and guest allowance, comparing the resulting checkpoint
and outcome. A held request retried after an interruption keeps the allowance of
its original attempt when a `one_guest_step` observer has since attached or
stopped. Admission accepts that allowance only if it was available at the
source's current execution revision. This execution does not dispatch external effects. Publications
retain their immutable work observations through collection and transfer.

Logical annotations can be ordinary immutable `{domain, key, metadata}` values
inside generated programs. Horos's logical-context examples use Reader/local,
explicit snapshots and independent branch values. `logicalQuery` selects the
newest matching domain/key in a supplied frame sequence; it does not inspect a
physical stack or confer permissions from a label.

An observer can retain an explicitly disclosed context snapshot as its typed
accumulator and query it through that ordinary source function. The integration
witness expands the actual pending cleanup port's snapshot, materializes it with
the selected guest-view provenance, and runs the query through `work.observe`.
A partial selected view emits an explicit omission result. Graph completeness
alone does not disclose application values, and an empty projection does not
establish that the guest has no annotations. Results describe the supplied
snapshot and selected publication, not unrecorded scopes or complete history.

The observer receives immutable data and keeps its own work identity. Its result,
failure or park cannot answer the source's pending port: request identity,
checkpoint, revisions and occurrence settlement remain with the existing source
owner. Reading a snapshot does not resume the protected computation or discharge
its cleanup obligation.

Interpretations are ordinary built programs and retained work. They can consume
initial inputs, authorized snapshots or semantic slices, implement alternative
reply sequences, and retain an unfinished alternative through ordinary state and
ports. Missing answers remain unavailable. A disclosed partial view does not
establish a complete guest state. Preserve source values in materialization
ancestry; equal hypothetical and acquired payloads retain different origins and
do not grant settlement or continuation custody.

Owner-produced `interpretation_evidence` names the actual executable, program,
work, input/provenance and result. Its control observation binds the task event
prefix, checkpoint and revisions, with coverage limited to committed
publications. Unchecked interpretation claims are `experimental`, with no analysis
checker. This classification does not erase actual acquisitions or effects in
the provenance. A program's output labels cannot promote it to
`concrete_witness_checked` or `certified_analysis`; no general certified-analysis
checker is installed. Calling approved source functions does not by itself prove
the interpretation's claimed property or coverage.

`program.derive` freezes an exact ancestor target, admitted guest program and
proposal document. A proposal may come from JSON or a generated work's typed
value. Construction produces an inert `candidate`, retaining its proposal,
producer, guest, ancestor and compiled code. `program.validate` independently
checks the retained candidate through the configured checker. Its outcomes are
`validated`, `rejected`, `unsupported_relation`, `resource_exhausted`,
`interrupted` and `unavailable_dependency`; only `validated` publishes a usable
runtime fact. Retrying an operation uses its original receipt.

The linked finite source checker covers identity, relocation, scalar folding/
identities/projection, supported call inlining, private product-layout changes
and checked specialization. It checks complete successor changes and transports
protected roles, helpers and recovery correspondence to final code. Arbitrary
equivalence claims, unsupported transformations and exhausted checking do not
approve code. Structural admission, a producer's assertion and agreement on
samples are separate from this relation.

`work.realize` explicitly selects a validated runtime for the same guest at an
exact retained cut. `work.realize_controller` applies the corresponding root
target and authority checks. Neither operation changes the guest program or
transfers another work's continuation. `work.guard` instead selects an inert
candidate for a bounded reference comparison. Only the trusted reference commits
guest state and external effects; candidate execution cannot issue an external
request or settle an occurrence. Suspended or divergent comparison remains
visible, and cancellation retains reference cleanup responsibility.
`work.unguard` is an explicit revision-bound control.

The operator's current application configuration may contain:

```json
"semantic_construction": {
  "roots": ["<64 lowercase hexadecimal digits>"],
  "checkers": ["<exact installed checker identity>"],
  "guard": true
}
```

Omission or `null` grants no selected-runtime trust, including built-in
specializations. Roots come from operator approval of the actual source summary;
proposals cannot select new trust roots.
Protean passes Kosmos no allowance. Kosmos never bounds pumped guest work; it
bounds each call on an approved source root that cannot pause, such as a
checkpoint or publication, by `kosmos.authoredCallLimit` of its state size, and
refuses it with `Limit` beyond that.
Guest work on an approved source root runs only in pausable slices of 65,536 base
transitions, one per owner step, so a long or looping turn shares the owner with
other work. Its start replies at revision 1, `progressed` and `queued`, with no
guest work; the owner runs the first turn, and its result arrives through
`work.wait`, `collect` or `inspect`. A turn begun by the start, the owner,
`advance`, a cancel or a reply stays queued across slices until its cut. A command
writes the slice it runs; between the owner's own slices the turn stays in memory
and is written only at its cut, or as a pending outer operation at host park,
close or shutdown. A crash, or any other write of the work such as a park, ends a
turn held in memory, and the work runs it again from its last written state. The
owner parks unfinished work when its task finishes. Ordinary `advance` and
`pump` cannot restart that work. Cancellation can still initiate cleanup,
and a `pump` can continue it. Cancelling a work whose turn is still unpublished
abandons that turn and runs the cancellation from the last published checkpoint.
A program that loops inside its own cancellation still never stops. Archive import and export,
offline commands, replay such a turn in the same slices. A placement freeze or
accept instead queues it for the owner, which replays one slice per step between
its other work, taking the queued re-checks in turn so that one that never ends
does not hold up the rest. While preparation is pending, placement answers
`Overloaded` with `retry_same_operation_or_inspect` and sets
`error.data.preparation_pending` to `true`. A source retries staged acceptance
only on that signal. A shared replay counts as pending. A full queue with no
replay for this request, or an allocation failure opening the archive, leaves
the move available for inspection and explicit retry or withdrawal.
A replay that fails for a reason a retry could change, such as
memory or capacity, restarts from its original inputs on retry. Cancel-mode
shutdown retains the re-checks needed to drain pending moves until they settle
or the host parks. Parking drops all outstanding re-checks. Packaged and built
roots keep one-call turns.
The existing build/run and realization permissions still apply. The policy
participates in the frozen profile identity, while native trust is taken only
from explicit current launch configuration. Reopening or importing profile bytes
alone cannot install it. Destination use revalidates under its current root and
checker policy; a sender signature is not a semantic proof. Start, realization
selection and execution check the current policy, including after restoration.
For a work on a derived runtime, revocation preserves receipt replay, return to
the packaged runtime and retained cancellation cleanup. For a work on an approved
source root, revocation preserves receipt replay and retained cancellation
cleanup, but a return to the packaged runtime is refused with
`IncompatibleRuntime`.

## Reconstructing the active controller

Application 8 uses `protean-workspace/5` and native state writer 20. The packaged
seed is an ordinary controller artifact built through the same source constructor
as later candidates. `program.describe` with `current_controller` pages the
actual binding, epoch, program, source, interfaces and residual references.
`context.expand` reads that exact source. `controller_contract` describes the
host's admitted imports and stable task result/failure interface.

Retained controller reads bind their execution revision to the native event or
compiler attempt that captured the read. Source materializations require their
owning publication. Later execution does not change those historical cuts, and
rehashing a read or its projected reply cannot substitute an earlier revision.

`program.build` accepts `role: "controller"` for general source records. Its entry
is `[TaskAnchor, Private]`; the controller chooses an exportable `Private` and
carry schema. Internal `controller/1/` imports bind existing owner services.
The deliberate import accepts `[proposal, carry]` and returns a response plus an
optional owner diagnostic. Construction checks exact schemas and authority,
then inserts the protected offer/model/handoff bridge and inert boot boundary.
Raw private imports, external effects and nonexportable carry are rejected.
The model can choose other evidence or reconstruction while child work waits.
Invalid output evidence or citations park only that task at its last published
cut with an `InvalidResultReference` diagnostic. Its acquired replies and cleanup
remain owned, cancellation remains available, and unrelated tasks can continue.

Enable `tools.reconstruct` alongside the existing build/run permissions to allow
activation. `program.adopt` names the successor and a pure converter, the
`expected_controller_epoch` and `expected_handoff_identity` from the protected
request overlay, an optional trial selection, and a reason. The converter takes
`[carry, OwnerView]` and returns the successor's private input. OwnerView freezes
the real task input, ordered user amendments and published child observations.
A trial reference is supporting information; it never replaces conversion.

Only the owner commits activation. The new checkpoint reaches construction-owned
`boot_ready` before receiving live authority. A transaction changes the binding
and advances the controller epoch once. Task identity, original inputs, child
identities, evidence, costs and event history remain. A later return to old code
uses a new forward conversion; it cannot restore old task facts. Receipt replay
precedes current-epoch checks. Instruction or cancellation changes during
preparation invalidate activation, while independent child progress remains.

An operator can call `task.adopt` with a stable `client_operation_id`, `task_id`,
`expected_revision` and the same `adoption` value. Task status exposes
`controller_epoch` and `controller_handoff` for this request. The owner can force
a park at a protected model or handoff request with valid carry and known delivery.
Unknown or active dispatch and unavailable private-state translation block recovery.
Conversion uses current owner facts; failed operator preparation leaves the old
controller parked. Replaying the same operation returns its original admission.

The superseded execution becomes a residual under its original image. The
service owns its outstanding guest requests. A successor can take over during
a protected handoff when the service can reproduce the pending request under
supersession and prove that its bound answer finishes cleanup. Otherwise
preparation reports `ControllerCleanupPending` and the predecessor keeps the
request. In particular, a second deliberate request in that preview requires
the predecessor to continue.

Before replacing an authored controller during ordinary execution, the
service previews the first supersession turn in the same slices as live
cleanup. The guest must record the cancellation reason. It may pause or
issue a fresh cleanup request. For operator adoption, a guest that ignores
or declines cancellation keeps its request. The service parks that controller
and reports `ControllerCleanupPending`.
A turn that keeps running without a result can keep preparation pending.
The owner can still run other tasks between slices.

Inspect residual references through `work.inspect`. Use `work.park`, `advance`
or `cancel` with the observed execution and control revisions. An already
committed handoff receives the recorded response once, without another
adoption. An explicit operator replacement returns the response with
`ControllerSuperseded`. No residual can select a controller.

The successor owns the task inbox. A retired controller polling during cleanup
receives an empty reply even when messages are queued. It can still ask a fresh
question. Select its `residual_id` in `task.status` to see that question, then
use `task.respond` with the returned question ID, revision and request digest.
The service checks current permissions for the issuing controller. The answer
resumes only that cleanup, even after the successor finishes. An unqualified
`task.status` shows the active controller's question.

An older build using the same state format could transfer an unsent model
request during operator adoption. Cancelling ordinary body execution
can also enter cleanup that makes a fresh request. The first case preserves
the original offer and controller context. In the second case the service
prepares the new offer without a controller role. Each model request waits for
the native service owner to call
`Service.authorizeCleanup(allocator, operation_id, task_id, residual_id, execution_revision, control_revision, occurrence_id)`.
Use the current residual occurrence after supersession. The grant allows one
attempt under normal capability checks and task accounting. A later control
supersedes it. Replaying a receipt, advancing or cancelling cannot renew it.
Confirmed non-transmission requires a new grant for the same occurrence.

Retained observations preserve the published cleanup state at their event cut.
Root completion does not imply that residual cleanup is complete. Reconcile
unknown delivery against the original attempt. A refused capture retains its
evidence until the owner supplies an admissible disposition. The grant is a
native service operation. It adds no method to the agent protocol. Readers
predating the grant cannot replay histories that contain it.

A controller `work.start` requires an explicit `trial` binding. Synthetic bindings
name exact typed payload/response pairs and a frozen task view. Unseen requests
remain unavailable. Optional live inference requires `live_inference: true` and
the ordinary inference grant; actual calls are charged to the task. Trial
adoptions remain proposals, trial outputs retain trial provenance, and synthetic
answers never become acquired evidence. Trials cannot issue live root commands.
Explicit trials progress through `work.advance` or `work.pump`; changing their
continuation policy can admit owner scheduling. Each trial reply publishes its
occurrence with the work observation, including before the next evaluator step.
An explicit trial parks after that host reply; a fresh `advance` or bounded `pump`
consumes it. Host settlement does not grant an additional evaluator quantum.

Behavioral succession and controller movement advance one authority lineage.
Frozen movement excludes activation; preparation excludes a controller move.
Signed behavioral transitions precede later remote commands through the existing
peer path. Child custody and evaluator realization revisions remain independent.
BPI3, PST3, ERQ3, ERS3 and PKO3 retain their existing meanings. Old tasks require
their original executable and namespace contract; upgrading the installed binary
does not rewrite their checkpoints. No live-model improvement is claimed.

## Acceptance witnesses

### Optional runtime inspection

`program.specialize` derives a checked runtime for an admitted guest program.
Its `origin_program` names the first source artifact used to admit that runtime;
`guest` identifies the exact compiled guest image. Distinct task-owned sources
with that same image can share the runtime, while each work item retains its own
source, exposed ports and authority. Copying runtime bytes grants no task custody.
The compile job that produces the runtime also validates it and builds its
execution plan in the process's shared plan table on a Host of its own, as does
the worker job that validates a derived candidate; the owner then finds both by
lookup instead of building the plan when a work first runs on that runtime.
`work.start.runtime` selects that runtime or the packaged generic evaluator.
`work.realize` switches at the exact execution, control and realization revision;
the guest checkpoint and execution revision stay fixed. The switch runs on a Host
of its own from the work's parked capsule while other subjects keep running; the
owner checks the command, the work and its fences again before it commits, and
the work's next turn starts from its committed checkpoint on the new runtime.
`work.request_cut`
publishes either a guest cut or an outer execution capsule. These operations are
optional and never grant environmental authority.

`context.materialize` accepts `guest_view` with an expected work revision,
realization revision, and `nodes` scope (`all` or selected numeric node IDs).
The task owner authorizes data from that task's own work. The default result is
metadata: reference/ownership edges, roots, node kinds and available
block/activation positions. Optional `disclosure` selects typed values by node
or field and exact blob ranges. Each observation reports its actual scope and
omissions; it does not imply complete graph, value or blob coverage. Numeric
node IDs describe one checkpoint; they are not continuation handles.
Selected schemas include owned structural definitions and their reachable schema
dependencies. IDs retain their program-relative meaning; a wire descriptor is
present only for exportable types.

Explicit `disclosure.snapshot: true` returns an owned, reconstructible guest
state only at `guest_cut`, with `nodes.all`, `disclosure.values.nodes.all` and
no bounded blob ranges. It opts into the complete payload, bound to the exact
checkpoint and disclosure. Partial selections and outer snapshots are rejected;
ordinary metadata and richer partial views carry no reconstructible snapshot.
The disclosed state is analysis input and conveys no live execution or custody.

The `inspection` derivation retains the exact work publication, checkpoint,
runtime code, node scope and disclosure. Access reconstructs the value from that publication;
archive validation checks its journal and runtime dependencies. A partial view
does not claim graph completeness. A later request may select another scope.
Materializing or querying a view does not advance the inspected work.
The selection's `level` distinguishes `guest_cut` from `outer_execution`;
unfinished physical evaluator progress is not a new committed guest cut.

The [native controller](native-single-binary.md) chooses how to advance a root
from its origin and whether Kosmos already holds the turn. A fresh turn of the
packaged program with its packaged runtime publishes one guest cut in a single
operation on every realization. Selected roots and turns already handed to
Kosmos run in bounded physical steps on the core. Parking, eviction, export or
placement can preserve an unfinished turn as an outer capsule with its exact
accepted control. Recovery resumes a retained operation before applying newer
cancellation intent and consumes an acquired response once. The next fresh
turn follows the root's current program and runtime. Physical steps leave the
guest execution revision unchanged. Publication of a guest cut or abandonment
of the turn advances it.

### Optional native placement

`placement.sites`, `inspect` and `assess` expose operator-admitted peers and
retained custody/cut facts. `placement.move` selects a peer name, an independent
controller or work subject, an operation name and the expected custody epoch.
The native owner captures the cut, signs and retains the action, freezes that
subject, then stages its complete archive over the configured peer channel.
An exact outer capsule includes its selected runtime artifact; that artifact
does not have to be preinstalled at the destination.

Derived runtime compatibility additionally binds `semantic_root` and
`semantic_checker` (the checker identity digest); peer configuration supplies
both or neither. The archive retains candidate, validation and runtime closure,
and the destination still needs current approval for that exact root/checker.
Movement while a work has an active guard is explicitly unsupported. An active
observer and its source cannot be split across sites, and controller movement
with an owner-scheduled subscription is unsupported. Stop the subscription
before those moves. Explicit subscriptions may remain at their original site
when the controller moves; signed remote `stop_observing` reaches that executor.
These limits are reported before custody freezes, rather than silently dropping
guard or observer obligations.

The configured command opens an owner stdio session. Access to that session
grants the full owner API, including unsigned local placement operations.
Operators must restrict process launch and stdio access to trusted owners;
the signed peer handshake does not authenticate or restrict a stdio client.
Peer replies are parsed as responses and cannot call back into the launching
owner's API.

The launch option `--placement-config FILE` reads this operator-owned shape:

```json
{
  "signing_key_file": "/private/site-key.hex",
  "transport_directory": "/private/placement-spool",
  "staging_limits": {"bytes": 1073741824, "files": 16},
  "peers": [{
    "name": "worker",
    "public_key": "<64 hexadecimal characters>",
    "namespace": "<64 hexadecimal characters>",
    "native_build": "<64 hexadecimal characters>",
    "compatibility": {
      "base": "<64 hexadecimal characters>",
      "admission": "<64 hexadecimal characters>",
      "bridge": "<64 hexadecimal characters>",
      "semantics": "<64 hexadecimal characters>",
      "private_state": "<64 hexadecimal characters>"
    },
    "resource_binding": "<64 hexadecimal characters>",
    "disclosure": {"allow_private": true},
    "command": ["/approved/protean", "serve", "--transport", "stdio",
                "--offline", "--state-dir", "/private/worker",
                "--placement-config", "/private/worker.json"],
    "remote_name": "controller",
    "timeout_ms": 30000
  }]
}
```

The seed file contains 32 bytes as hexadecimal and must be owned by the current
user with no group/other permissions. The spool must already exist as a private
directory outside the execution namespace. Keys and command paths are launch
inputs; they never enter model actions or transferred archives. Native
`placement` RPC requests `identify` and `compatibility` expose the actual site,
build, resource and subject profile identities used for operator pinning.
Disclosures default to denied. Optional `denied_objects`,
`maximum_object_bytes` and peer `archive_limit` constrain the actual retained
closure, including code, constants, runtime metadata and observations.
Optional `staging_limits` bounds aggregate incoming archive bytes and file count
under the spool lock. Staging returns `Denied` when an offer exceeds a fixed
limit. It returns `Overloaded` when other staged files occupy the space the
offer needs. The source retries the same staging request once after 100 ms.
If the peer is still overloaded, the move records the error for inspection
and explicit retry or withdrawal. This leaves acceptance re-checks free to
continue retrying after staging. With quotas omitted, filesystem capacity sets
the limit. Durable acceptance or refusal retires the staged archive and the source
transport copy. Restart completes interrupted retirement from retained decisions,
while undecided transfers preserve resumable bytes.

`placement.retry` continues a retained transfer. `placement.withdraw` cancels an
unsent transfer locally or asks the destination for its signed decision. Before
releasing an unsent freeze, the source removes the outgoing spool copy only
if it matches the frozen archive. An interrupted withdrawal can reconstruct the
copy from the retained snapshot while the freeze remains in effect. A lost
reply or a disconnected process never releases frozen source custody. If the
destination already accepted, withdrawal returns that acceptance. Reusing the
same operation with changed parameters rejects. Imported copies cannot activate
serialized local or frozen custody, even if the tags name the receiving site.
Omitting those tags or disabling placement configuration grants no execution:
fresh local admission belongs to the namespace and is never exported. Only the
subject verified by bilateral acceptance becomes local. Other copied subjects
remain remote, including a child frozen before its controller moved; signed
executor succession resolves its eventual destination.
Freezing retains the complete archive manifest in the source transaction.
Other locally owned work may progress afterward without changing that export.
The retained export is a source obligation and is excluded from transferred
archives. Replaying an offer still checks the current runtime, peer profile,
size limit and disclosure policy.

`placement.control` sends a revision-bound work command to the current executor;
`placement.expand` requests a page from that executor. Signed controller
succession accompanies controls after controller movement. Returned references
remain remote references and do not become locally owned values or selected
views. Remote reply observations preserve the original signed response.
If work moves onward, the previous executor returns its signed bilateral
succession proof. The controller verifies each transfer, updates its directory
and sends the original command to the configured successor. A retained report
from an earlier executor remains an exact receipt; it is not fresh progress at
the successor. Cached messages and newly routed messages require current
disclosure admission before transmission.

Parent cancellation uses signed executor observations to cancel and pump
separately placed work. Completion requires a terminal executor observation
with cleanup complete. An unresolved control or unavailable transport remains
incomplete; a stale local work copy cannot certify remote cleanup. A fresh parent
cancellation after reopening retries an unanswered idempotent control whose
transport has not recorded a failure. Recorded failures require explicit retry
or reconciliation.
When an executor is waiting for a work retry deadline, it can return
`Overloaded` with `work_retry_pending` set to `true` before admitting an
automatic cleanup control. The controller retries the same signed request.
This temporary response leaves the final control receipt open. Other overloads
retain their existing failure and retry behavior.

Each automatic cleanup request names the controller's durable cancellation
event. A later explicit executor park remains parked until a fresh cancellation
request. Cancellation remains an owned obligation while custody is frozen and
resumes when an abort or refusal restores local custody. Cancel-mode shutdown
drains active placement transport within its existing deadline and reports
unresolved cleanup as incomplete.

Placement admits a returning controller into an occupied namespace when its signed
lineage continues that namespace's recorded departure, the task is its only task,
and it retains no child custody. A return into a namespace that still holds a
child of that task is refused as `ChildCustodyRetained` and preserves the
departure: the home child and the returning archive advanced independently, and
placement does not merge independently advancing task archives. Move that child
first. Finishing it does not undo that divergence.

Home keeps the receipts and replies for child operations admitted after
the controller froze. A lost-acknowledgement retry at home returns the original
reply even after a controller return and restart. These local receipts grant
no custody and stay outside the returning controller's archive. A return that
would bind one operation key to two different receipts fails atomically.

A task-level transfer freezes
only settled occurrences, so its import requires them settled and recovers none.
Acceptance retains the continuation without automatically resuming it; an
explicit native resume or remote work command selects subsequent execution. The
subprocess channel closes after the signed response, so long-running remote
execution needs a continuing native owner. The protocol preserves custody across
that process lifetime.

`program.describe` sections `retention_query` and `divergence_query` return
ordinary Horos source records for building reusable query programs. The retention
input is a view and target node. The divergence input contains two finite traces
with explicit bindings and completeness. Results distinguish partial absence,
observed finite agreement and incomparable controls. Preserve the view references
in `context.materialize.sources` when constructing a query input, then start the
query from that value reference so its result retains the inspection ancestry.
These sections and `hypothetical_reply` are informative: Kosmos generates them
outside its stable contract, so their records may change with any Kosmos release.
Build from the records a describe call returns, never from remembered bytes.

These are bounded discriminators, not a proof of arbitrary algorithm correctness.
The acceptance IDs identify the requested relationships. Owner/source inspection
is distinguished from concrete execution where it supplies the argument.

| Obligations | Executed witness / owning mechanism |
|---|---|
| C01–C06 | The shared A → B → A fixture builds general source, changes private representation and traversal, preserves the held child and amendment, and checks active source, protected offers, stale authority and receipt replay. |
| C07–C09 | Variants of that fixture reject failed, malformed and interrupted conversion, invalidate stale instruction/cancellation cuts, and retain completed or unresolved predecessor cleanup under its original binding. |
| C10 | The existing crash harness kills and reopens the same succession before activation, at commit uncertainty and after publication; the operation and controller epoch remain singular. |
| C11 | The shared continuity fixture runs isolated trials, rejects unseen request pairs and authority escalation, and checks distinct trial provenance. |
| C12 | The packaged runtime mobility trace builds and adopts a controller, survives a process kill, reads the active source, then transfers that controller and finishes its existing remote child's cleanup. |
| AUT-01, AUT-02, AUT-03, AUT-09 | Existing ordinary offline demo and `adaptive_recovery.zig` reframing trace through actual prepared model offers; report/stop parks unfinished work. |
| AUT-04, AUT-06, AUT-08 | `workspace_programs.zig` delegates a 300-element recursive computation; a variant with no yields or ports is parked/cancelled at native quantum boundaries. |
| AUT-05, AUT-10, OWN-01 | Pure and port execution use an empty environmental registry; source/native traces finish or wait without model dispatch or mandatory alternatives. |
| AUT-07, OWN-11 | Authored waits wake for messages, selected progress, unknown delivery and definitely-not-sent results while the worker is occupied. Allocation rejection after commit cannot lose prepared parent-wait wake-up, cancellation or resumed child eligibility. |
| BUILD-01, BUILD-02 | Novel GCD on two inputs; recursive schema/list traversal across more than 300 boundaries, plus independent source/native execution. |
| BUILD-03, BUILD-04, BUILD-05 | Source transport, unused malformed declaration, index/order, protected identity and nested action rejection fixtures. |
| BUILD-06, BUILD-08 | Existing component recipes use the shared worker/owner; actual controller traces revise rejected construction without losing ordinary offers. |
| BUILD-07 | Source compilation allocation fault sweep checks released owners; cancellation admits no program; interrupted build restarts as pure work. |
| BUILD-09 | Independent scalar codecs, malformed/unsupported values, deep recursive projection and allocator-failure fixtures in `dynamic_values.zig`. |
| BUILD-10 | Packaged native peer constructs and reuses programs inside existing OS execution boundaries; downstream installation builds authenticated dependencies independently. |
| WORK-01–05 | Actual retained work/port restart, repeated operations, stale/conflicting answers, inspection and exact receipt observations in `workspace_programs.zig`. |
| WORK-06–08 | Prefix 101 occurs once; actual multi-shot inputs 10/20 yield 111/121 with mutable aliases preserved within each branch and isolated across branches; exclusive capture rejects. |
| WORK-09, WORK-10 | Independent source/native/WASM fixtures preserve distinct attachments, shallow behavior and explicit successor-state capabilities. |
| WORK-11 | Ordered collection includes repeated, completed, cancelled, pending and missing identities without cloning the parent. |
| WORK-12, WORK-13 | No image-replacement operation exists; records bind exact admitted program/checkpoint. Ordinary quantum control is separate from generation-bound port commands; stale/no-port controls reject. |
| WORK-14 | Real cancellation cleanup yields, exposes a request, yields again and completes; inspection reports pending cleanup until terminal disposal. Rehashed checkpoints with a different cancellation reason reject for roots and children. Explicit parking survives older cancellation, including a later definitely-not-sent worker completion; fresh cancellation resumes cleanup. |
| CTX-01, CTX-02, CTX-08 | Partial snapshot omits a rare exception; full source expansion reveals it; a different task cannot expand the same digest. |
| CTX-03, CTX-04 | Equal payloads from different work retain distinct derivations; inline inputs and subsequent computation retain hypothesis ancestry. Coherently substituting a judgment for an inline input across all publications rejects; explicitly starting from that judgment remains valid. |
| CTX-05–07 | Adaptive context fixtures exercise view epochs, pair preservation, rejected undeclared calls, policy/user messages, skill unloading, model change and retained opaque-content rules; preparation uses immutable captures. |
| CTX-09 | Existing long catalogs/input/resources and large prompt/result tests retained; workspace source/value/view pages report completeness and coverage. First and final source pages of a billion-unit frozen input fit a 16 MiB allocator. |
| CTX-10 | Exact snapshot/resource and ancestry checks in `workspaceValueReference`, `workspaceSnapshotAccess`, archive admission and the existing profile binding; no cross-universe value cache. |
| OWN-02–07, OWN-10, OWN-14 | Delegation fixture uses the same typed input directly, from pure computation and from explicit inference; distinct occurrences, wrong callback rejection, parent amendment, pre-dispatch revocation, malformed capture and cancellation/unknown cases. Rehashed answer provenance, omitted answers and an alternative same-program checkpoint are rejected; valid unavailable answers and model/snapshot handoffs survive recovery. |
| OWN-08 | Actual SQLite write denial after kernel publication fences the owner. An authorized original send waits at adapter hand-off while work is unsealed. A fenced owner hands off no further sends (`public session holds an authorized send until staged work seals`, `public session prevents an authorized send after a storage fence`). The fence records beside the seal up to 64 authorised sends it never handed to an adapter, across all services in the namespace. Reopening reports the recorded sends as definitely not sent. Any excess and sends handed off before the fence reopen with unknown delivery (`public session reopens a fenced unsent attempt as definitely not sent`, `public session reopens a send handed before the fence as unknown`). With two agents in flight, nothing is handed to an adapter after the fence; on reopen the agent whose send never reached the adapter is definitely not sent and the one handed before the fence is unknown (`public session sends nothing after a fence with two agents in flight`). A dispatch whose commit landed but whose seal failed is recorded by the same fence and reopens as definitely not sent; the fenced connection commits nothing after the fence (`public session commits nothing after a failed dispatch seal and reopens it not sent`). When the seal file itself cannot be written the dispatch reopens as unknown (`public session refuses a worker start on an unsealed head and reopens it unknown`). |
| OWN-09, OWN-12 | Frozen receipt replay after work/occurrence advancement and owner replacement, completed-answer handoff after namespace reopen, interrupted/captured build recovery, independent archive mutation, exact child/result restoration and private capture checks. Existing process-kill recovery matrix remains enabled. |
| OWN-13 | Prior application parked at a question, temporary installation retains its exact binary, and the old task completes through that retained runtime. |

Historical independent byte fixtures are retained. Replaced old tool-action tests
now exercise the new canonical actions, with the same large catalog, reuse,
authorization and recovery obligations. Current generated sources additionally
recompile to identical BPI3 before execution. Qualification runs the workspace
test roots, imported product modules and shipped native executable in Safe mode.

## Qualification and measurements

Run the repository's normal `zig build check-protean check-native -Doptimize=safe`.
The workspace source oracle is included in `check-native`. Add
`-Dworkspace-wasm=/absolute/path/to/kosmos-kernel.wasm` for native/WASM equality
and producer switching. The latter share an evaluator and are not independent
semantic implementations; Horos's source oracle is the independent comparator.
It covers the GCD, recursive list, pure/mutable alternatives, shallow, successor
and attachment fixtures, not arbitrary source or environmental delivery.

An Apple-silicon local run measured 304 boundaries for the yielding 300-element
list, 940,376 cumulative checkpoint bytes and a 3,540-byte maximum checkpoint.
The two-alternative mutable fixture used five boundaries, 841 cumulative
checkpoint bytes and a 223-byte maximum. Every case had zero controller/delegated
inference calls. Timing varies with compiler/host and native process startup;
the check prints actual compiler, arena, native and WASM measurements per run.

The [evaluation runner](../tools/evaluation/README.md) freezes matched workload
families and suite-specific comparison arms, records actual costs, and leaves
quality adjudication explicit. No live model efficacy or token-saving percentage
is claimed.

Application 9.0.0 uses `protean-workspace/6`, context v8, output v5 and native
state format 40. Older namespaces require their compatible executable. The
[dependency lock](../conformance/protean/dependencies.lock.json) binds the selected Horos and Kosmos packages
to their exact source archives. The
[implementation report](semantic-construction-report.md) records the original
construction qualification, including remote archive transport. `describe-build` records
the exact compiler, image, package and executable hashes for each platform.
The [retaining installer](native-single-binary.md#saved-state-and-portability)
is `tools/native/install.mjs` in the source tree. It never migrates old continuations or edits
their namespace. Building/qualifying this feature does not update an installed
runtime, merge a PR or publish a release.
