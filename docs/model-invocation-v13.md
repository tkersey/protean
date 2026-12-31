# Adaptive Responses contract (v13)

`agent.model.invoke.v13` binds inference selection and context projection to the
existing model/responder owner. It is the sole invocation contract. Old
invocation producers, replay readers, and disposable examples are replaced;
there is no invocation migration or compatibility adapter.
The reference consumer is [Protean](../examples/adaptive/README.md).

## Authored API and execution

Horos authors and checks the program; native Kosmos executes its continuation.

`protean.adaptive_controls.defineInference` and `defineSkill(P, ...)` construct
reusable control transitions. `P.declare` and
`protean.responders.defineModelObserved(P, ...)` provide the admitted model
effect and checked continuation. These owners are independent of the repository
example. Consumers compose them through existing Protean/Horos authoring;
Kosmos executes the emitted BPI3 and owns its saved continuation.

The program owns task state, inference selection, skill residency, revisions,
projection revisions, D/O masks, accounting and completion. Native Zig
adapters perform deterministic projection, provider I/O and storage at
explicit effect boundaries. They cannot choose the next action from a transcript,
substitute a model, mutate a skill, reset an epoch or retry unknown delivery.

The existing native reference embedding and build helper remain supported.
`protean-image` emits BPI3 and ordinary wire contracts; `protean`
adds the existing native reference vehicle. A prebuilt vehicle does not invoke
the Zig compiler or require an adaptive JS runtime. Separate final distribution
polish is deferred, not a blocker on the reusable API or reference integration.

## Ownership and identities

| Value | Meaning and owner |
| --- | --- |
| Frozen task profile and ordered resources | Existing native grant identity. Contains the approved universe and explicitly selected constraints for this task. |
| `AdaptiveSelection.profile_id/profile_digest` | One approved inference entry; the digest covers its ordinary encoded value. It cannot replace the task policy. |
| `control_revision` | Authored configuration revision. Separate from native task revision, message ordinal, provider call ID, and physical attempt count. |
| `AdaptivePlan.epoch/watermark` | Explicit projection lineage and committed response position. |
| `eviction_generation` | Authored exclusion fence. Every newly selected lineage must respect it. |
| `AdaptiveContextReference` | Content reference plus schema, policy, inference selection, task, tenant, audience, epoch, watermark, and eviction bindings. |

The additional identities are `agent.model.context.responses.adaptive.v9` and
`agent.model.policy.adaptive.v2`. Every model effect uses the same v13
request/result envelope and the v8 context reference.

## Requests and checked actions

`P.AdaptiveRequest` contains the ordinary invocation, frozen policy digest,
selection, projection plan, materialized mask, offered mask, and settled tool
results. `defineModelObserved` derives definitions from the compiled
catalog and captures the original offered set with the continuation.

The three sets have distinct meanings:

- **C:** compiled action variants, schemas and codecs;
- **D:** definitions materialized from C by the core and loaded skills;
- **O:** actions currently callable, within D and the active frozen permissions.

Retaining a definition does not retain its execution permission. The responder
admits against original O. Application work additionally binds to the original
captured call, task, snapshot and exact native resource role. The adaptive
model identity remains protected against raw model-effect authoring bypasses.

An inference profile explicitly declares its model, efforts, reasoning mode and
context, feature flags, opaque-family label, optional output-token maximum, byte bounds
and timeout. Normal live configuration leaves all four null. No feature is inferred from a model-name prefix. An admitted `effort_update: true` keeps the original top-level effort and
appends a configuration update after the actual settled control result. The
rendered update sequence is folded to validate effective effort again before
dispatch. With `effort_update: false`, the request-level effort changes, but
visible history is still retained. A logical epoch revision does not itself
replace the transcript.

## Projection and eviction

The core instructions and metadata remain fixed within a task. Work results,
user input, tool additions and resident bodies appear at their actual history
positions. Transient bodies are appended after committed history and are not
copied into it. Their subsequent movement therefore limits the genuinely
unchanged visible prefix.

Explicit caching places a marker on the epoch core and the latest newly
appended eligible input-text block, including eligible tool-result content.
Earlier markers retain their positions. At most two new marker positions are
selected in one request; no marker is inserted into `additional_tools` or opaque
provider items. Transient suffixes follow all selected boundaries. The field
locations and diagnostic comparison request follow the official
[prompt-caching guide](https://developers.openai.com/api/docs/guides/prompt-caching)
and [diagnostics guide](https://developers.openai.com/api/docs/guides/prompt-caching/diagnostics).
These documents do not establish live acceptance or a cache hit.

Resident deactivation removes offers while retaining material. Hard unload and
transient deactivation remove owned injected instructions and exclusive tool
definitions. Projection records each injected body's catalog identity; it never
identifies an injection by searching for equal text in evidence. Each opaque
output records the approved skills it could have observed, including dependency
carried by retained opaque output. Body eviction excludes dependent opaque output while preserving unrelated output,
including inactive intervals. Definition removal separately excludes opaque output
that could have observed a removed tool definition. Retained tool additions must
satisfy the destination profile; cache markers are removed when it disables
explicit caching.

Model changes preserve compatible visible messages and complete settled
call/result exchanges. They exclude old opaque reasoning and old-profile
configuration updates. Skill eviction preserves current effort updates and the
original top-level effort. Unchanged input prefixes and their cache breakpoints
are retained; stale breakpoints in an edited suffix are replaced by the current
eligible suffix boundary. Shared provider cache across models is not assumed.

The reference program uses Horos resumptions through Kosmos to retain task
state, evidence references, control state and pending results. It no longer
constructs a second JSON representation of task state for ordinary transitions.
Explicit replacement contexts are retired: a plan continues its prior transcript
and cannot supply replacement messages for an existing context.

Context schema v6 pairs each retained provider item with its origin in immutable
history chunks. A root references the current visible history; its prior context,
prepared request, and raw capture retain a separate audit ancestry. Appends store
new events and a root, while edits reuse unchanged chunks. There is no fixed
catalog mask, event-size quota, or history-depth quota. Replacement seeds remain
absent from the plan. Current recovery uses exact image, schema, profile, and
runtime bindings. This release starts with fresh state; v5 contexts and old
application continuations are not migrated.

Report arguments use nested products and variable-length vectors. JSON schemas
and argument codecs derive from the same canonical Zig types. Flat profiles
retain their existing field-vector encoding. Profiles with nested fields use a
preorder codec forest: each node carries field metadata, its direct child count,
and an optional sequence bound. Products list their fields in declaration order;
sequences have one unnamed element child. Enum names retain their declared wire
tags. Typed decoding rejects unknown, missing, or duplicate fields at every
object level and preserves exact integer values.

## Acquisition and replay

Native execution reuses `CaptureAdapter.prepare/acquire/interpret` and the
existing task owner. Preparation fixes the exact request, selection and plan.
Dispatch charges a physical attempt and seals it before the external call.
Capture, pure interpretation and subsequent pure quantum cuts can share a
transaction until the next dispatch, outward reply, host wait or close. A
process loss in that window can lose the response and its usage, leaving the
sealed attempt with unknown delivery. On a fencing failure, the owner rolls
back the failing transition and seals its predecessors. If SQLite has already
rolled the transaction back, recovery uses the preceding durable head.
Physical-attempt accounting does not impose a stopping condition. Captured
replay does not dispatch another attempt.

A lost process after dispatch without capture leaves unknown delivery. Neither
the native host nor the adapter silently retries it. Native restoration and
archive admission use original captures and their original request settings.

`P.AdaptiveResult` separates normalized result, replay reference/disposition,
and optional usage. Exact provider bytes remain a `CapturedResponse`, while the
adaptive context records the original prepared request and capture. The replay
grammar is closed, preserves call/result pairing and admitted phase/opaque
fields, and rejects provider-created tool additions. Explicitly bounded consumer
profiles may return `normalization_limit`; the normal adaptive application uses
variable-length replies and retains complete captures.

The native grammar is checked against independent declarative fixtures,
including exact failure classifications, full-width integer arguments, Unicode,
opaque fields and ordered replay. The removed JS adaptive implementation is
superseded by scope change; no differential execution or dual-backend gate is
required. New tasks use the current application namespace. Existing installations retain
their matching runtime; old event and invocation schemas are not reinterpreted.

Before dispatch, a projected request can return `preparation_rejected` with
its selected view and a stale, unavailable, invalid, or oversized diagnostic.
This appended result variant has no provider capture, replay reference, usage,
or physical attempt charge. The native owner settles it atomically with the
original occurrence and a preparation-rejection event. Archive admission
reconstructs the rejection at that event's original cut; it cannot authenticate
it from the diagnostic alone.

The reference controller preserves its prior messages, pending results, replay,
and model-call count, reads current user input, and prepares a new ordinary
request. The rejected occurrence stays immutable. Other controllers must handle
this variant or preserve a recoverable diagnostic under their protected contract.

## Bounds and observations

The application has no cumulative model/work/control/question/build/run quota.
Growing histories and results use existing immutable objects, variable-length
values, and stable references. Worker and SQLite allocation follows actual need;
there is no application namespace-size quota. Model requests omit an artificial
output-token cap and have no default transport size or task-time allowance.
Cancellation, checked integer arithmetic, physical allocation/storage failure,
actual provider constraints, protocol framing, and resumable execution/page
quanta remain. Large public questions/results use the existing artifact path.
Old configuration v1/v2 values are not reinterpreted as unlimited: new tasks use
configuration v3 and newly versioned application/model/native contracts.

External read-only qualification observations record actual byte counts, selection/epoch identities,
skill residency, D/O identities, marker positions, local visible-prefix equality,
returned model/context when supplied, optional usage, and bounded diagnostic
kind/reason/counts. Missing, null and zero usage are distinguished in the
observation report. Diagnostic counts are separate from billing usage and
cannot alter task success, trigger an extra request, or authorize a fallback.
No price or provider cache saving is inferred from fixture data or local bytes.

See the [acceptance map](adaptive-responses-acceptance.md) for executable proof
surfaces, artifact subjects and remaining qualification limits.
