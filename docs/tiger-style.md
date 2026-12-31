# TigerStyle for Protean

This contract applies to all tracked Zig code, including tests,
examples and build tools. Its upstream reference is
[TigerBeetle TigerStyle at `ba8d4b3`](https://github.com/tigerbeetle/tigerbeetle/blob/ba8d4b347cbb29057fd52243d2909b7a830f9336/docs/TIGER_STYLE.md).
It adapts the
[skills-zig TigerStyle contract](https://github.com/tkersey/skills-zig/blob/60e112f78c5de71958a288cbe4f723ca73116153/docs/engineering/TIGER_STYLE.md)
to Protean's authoring library and native agent host. Safety, performance and
developer experience are the priorities, in that order.

## Design and ownership

Identify valid inputs, rejected states, the owner of each transition and its
failure behavior before choosing a representation. Require checked admission
to construct trusted states and preserve their invariants through public
operations. Keep authored control flow in Horos programs, execution and
continuation in Kosmos, and provider I/O, tools and task storage in Protean.

Preserve request-time model and tool offers, typed replies, task identity and
execution custody. Admit restored state before execution; imported checkpoint
bytes alone do not authorize resumption. Publish durable successors only after
validation succeeds and preserve the preceding authoritative state on failure.
Cancellation and retry must respect external effects and existing recovery
contracts. Style adoption does not change these behaviors.

Pass allocators, I/O and process capabilities explicitly. Returned owners must
outlive their source storage; borrows must remain within their storage lifetime.
Do not retain collection element pointers across growth or release. Group
acquisition with cleanup and preserve ownership on allocation failure and
partial construction. Check size arithmetic and conversions before use.

Use explicitly sized integers for persistent identities, wire fields and
serialized counts. `usize` remains appropriate for in-memory indexing and
allocator interfaces. Use `camelCase` for functions (matching the Zig standard
library), `snake_case` for files, variables and constants, and put big-endian
units or qualifiers last (`*_max`, `*_ms`, `*_bytes`), such as
`output_bytes_max` or `timeout_ms`.

## Work, allocation and errors

Give traversals an explicit progress argument over admitted inputs or an
existing caller-selected budget. Prefer checked worklists to native call-stack
recursion on input graphs. Recursive authored programs and recursive value
schemas remain supported; they do not require native implementation recursion.
Do not impose new global input, execution or allocation ceilings for style.

Dynamic allocation is permitted with explicit ownership, lifetime, growth and
failure behavior. Bound scratch and retained work by their admitted source or
existing capacity and resource contracts. Preserve caller-selected quanta,
supported execution and allocator failures.

Intentional event loops need the auditor's same-line
`// tiger: event-loop -- <reason>` directive stating the external control,
cancellation or termination bound. The marker does not establish a progress or
resource bound on its own.

Return malformed input, exhausted resources and environmental failures through
their declared error paths; do not discard errors with `catch {}`,
`catch |_| {}`, `catch |err| { _ = err; }`, `catch unreachable` or multiline
equivalents. Assertions (`std.debug.assert`) express programmer and boundary
invariants, not admission checks for untrusted inputs; because Protean builds
and qualifies with `-Doptimize=safe`, paired boundary assertions remain active
in shipped binaries. Use independent checks at meaningful producer/consumer and
persistence boundaries.

## Source shape and performance

Keep functions and test blocks within 70 physical lines and Zig lines within
100 columns. Multiline-string data is exempt from the column limit. Nested
functions are measured independently and excluded from the enclosing function's
line count. Explicitly `inline` type-driven expansion must terminate during
compilation and introduces no recursive native call frames.

Use precise names, narrow scopes and domain responsibilities when factoring
code. Preserve compile-time contracts and independent test observations.
Use spaces, remove trailing whitespace and resolve `TODO`, `FIXME` and `HACK`
markers before merging code.

Avoid redundant *what* comments that restate the code. Concise *why* comments
are allowed and encouraged for non-obvious invariants, protocol laws, safety
constraints and `tiger: event-loop -- <reason>` external-control bounds, along
with mandatory legal notices and required machine directives. Record behavioral
change rationale in commit messages so it remains durable in `git blame`, rather
than relying only on ephemeral pull request descriptions.

The added-lines check lists new comments for review. Reviewers check that
they explain a constraint or decision. Malformed formatting and event-loop
directives fail the check. A trailing comment cannot exempt the code before it.

For a new data path, identify relevant CPU work, allocation, copying and retained
storage. Measure before adding caches; define their key, invalidation and owner.
Keep build inputs tracked so cached builds observe changed source.

Runtime SHA-256 has one entry point, `hash_abi.Sha256`, which selects CPU
extensions or Protean's software implementation once; the raw hash ABI
functions are private to it. Product code names `std.crypto` only in
`runtime/native/crypto.zig`, which re-exports `secureZero`, `Ed25519`,
`Sha3_256` and `hash_abi.Sha256`. Add a member there only if it cannot compute
SHA-256. Outside that facade, `zig build lint` rejects every identifier named
`crypto`, including the `@"..."` form after decoding its escapes, and every
single-line or multiline string literal whose decoded value is `crypto` or
`sha2`. The lint guards against accidental use. It does not evaluate names
computed at compile time, such as concatenated strings, comptime parameters or
reflected declarations; deliberate comptime obfuscation is out of scope. The
exceptions are test oracles (test declarations and `test/`), the facade, the
lint itself (`tools/native/sha256_entry.zig`), the standalone dependency setup
tool `tools/native/dependencies.zig`, the build-time asset emitter
`tools/native/emit.zig` and the accelerated implementation
`runtime/native/hash_accelerated.zig`.

## Mechanical gate

`tools/tiger_style.zig` acquires the immutable `skills-zig` auditor pinned at
commit `60e112f78c5de71958a288cbe4f723ca73116153` (caching clean verified
checkouts, with `--offline` and `TIGER_STYLE_AUDITOR_DIR` support), runs its
self-tests and invokes `audit-commit` with `--forbid-global-capabilities`. It is
a development dependency outside the runtime package dependency graph. Git and
exact Zig 0.17.1 are required; Bash is not needed.

From a clean committed checkout, run:

```sh
zig run tools/tiger_style.zig -- audit --head HEAD
```

CI audits every tracked Zig file's raw Git blob, including unchanged code, for
pull requests, main pushes and manual runs. TigerStyle runs alongside runtime
qualification and is required by the terminal `native` gate. The [CI qualification budgets](../.github/CI.md) apply to each stage.

`audit-commit` verifies that the selected head is checked out with a clean
index and tracked worktree, rejects nonregular/symlink tracked Zig sources and
binary-classified Zig files, and audits raw Git blobs directly from the commit
tree. Whole-file checks reject lines over 100 columns (excluding `\\` multiline
data), tabs, trailing whitespace, unresolved `TODO`/`FIXME`/`HACK` comments,
functions or test blocks over 70 lines, AST-detected discarded errors
(`catch {}`, `catch |_| {}`, `catch |err| { _ = err; }`, `catch unreachable`
and multiline spellings), AST-detected unmarked `while (true)` loops (including
multiline spellings), direct native recursion (including calls through `self` or
through a typed first parameter matching `@This()` or the enclosing container),
and production global capabilities (`std.heap.page_allocator`,
`std.heap.smp_allocator` and `std.Io.Threaded.global_single_threaded`) under
`--forbid-global-capabilities`. Zig's parser identifies declaration and call
boundaries; invalid syntax fails the audit.

Acquisition failures, tool errors and auditor resource limits fail the check.
Mechanical checks cannot establish indirect or mutual recursion, lifetime
safety, valid error handling or semantic correctness. The skills-zig
repository-mapping audit is specific to skills-zig and is not a Protean check.

Run `zig test tools/tiger_style.zig` after changing the runner or pin. Its unit
tests verify argument parsing, Git environment sanitization, fail-closed offline
cache checks and verified local-mirror exports, while the auditor's own
`zig test` suite verifies `audit-commit`, `audit-diff`, AST checks and Git
fixture edge cases on every run.

## Verification

Keep [.github/CI.md](../.github/CI.md) authoritative for qualification, platform
coverage and time limits. TigerStyle supplements the existing checks.

Explain the affected invariant, owner, valid and invalid behavior, resource
growth, cleanup and compatibility impact when relevant. Reuse focused positive,
negative and boundary observations, including allocation failure where ownership
changes. Every required check must finish successfully against the delivered
state before the change is called verified.
