# Protean engineering

Read [docs/tiger-style.md](docs/tiger-style.md) before changing Zig code. It owns
the TigerStyle adaptation, mechanical gate, and review obligations that the
auditor cannot establish.

Preserve checked authoring, model and tool admission, execution custody, durable
recovery, and the independent qualification described in
[.github/CI.md](.github/CI.md). Style adoption does not authorize narrowing
supported inputs or weakening verification. Avoid redundant *what* comments that
restate the code; write concise *why* comments for non-obvious invariants,
protocol laws, and `tiger: event-loop` external-control bounds. Record
behavioral change rationale in commit messages so it remains durable in
`git blame`, not only in pull request descriptions.
