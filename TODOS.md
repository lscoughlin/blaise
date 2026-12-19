# TODOS

Deferred work captured during reviews. Each item states what, why, and where to start.

## Lazy enumerable pipelines (functional collections)

- **What:** Deferred `Map`/`Where`/`Take`/`Skip` pipelines over `Generics.Collections`
  that do not allocate intermediate lists — an iterator/enumerator protocol that
  composes with `for..in` (e.g. `People.Where(IsAdult).Map(NameOf)` evaluates lazily,
  one element at a time, with no temporary `TList<T>` per stage).
- **Why:** Eager LINQ-lite (E2, accepted into `docs/anonymous-methods-design.adoc`)
  allocates a new collection per stage. For large collections or long chains that is
  wasteful; lazy pipelines make chained transforms cheap and is the "ideal" form of
  the functional layer.
- **Pros:** Allocation-free chains; composes naturally with `for..in`; the expected
  shape for anyone coming from LINQ / Kotlin sequences / Java streams.
- **Cons:** Needs an iterator/enumerator protocol that does not exist yet — a
  meaningfully bigger lift than eager ops. Lazy evaluation also has sharper edges
  (deferred exceptions, single-enumeration gotchas).
- **Context:** Surfaced in the 2026-06-30 `/plan-ceo-review` of
  `docs/anonymous-methods-design.adoc` as expansion item **E4**, deferred while E1
  (type vocabulary), E2 (eager ops), E3 (lambda Sort), and E5 (`->` syntax) were
  accepted. Start once the closure primitive (Phases 0-7) and the eager functional
  layer (Phases 8-10) land — lazy pipelines are their natural successor.
- **Depends on:** anonymous-methods primitive (closures) + E1 type vocabulary; an
  iterator/enumerator protocol (`for..in` over a user enumerator) which may itself
  need a small language/RTL design of its own.

## LSP: willRenameFiles refused after didRenameFiles (move-back rejected)

- **What:** After a unit move (`willRenameFiles` forward with edits, `didRenameFiles`
  notification), a second `willRenameFiles` for the moved file — back to the old
  unit name or on to a third name — answers null instead of edits. Forward move
  works (heading + `uses` rewrite + dependent refresh); the refusal only affects
  moves of an already-moved file.
- **Why:** Post-`didRename` the moved file has current syntax and semantics
  (outline shows the new unit; hover/references resolve), yet the move target
  check fails — most likely a stale unit-name registration (`meConflict`) or
  stale semantic link (`meSameName`) surviving the didRename close/open refresh
  in `Lsp.Ide.Moves` / the analysis host. G5 (2026-12-11) evidenced it and closed
  on the forward flow; this remainder needs the verdict pinned down.
- **Reproducer:** two-unit fixture (`unit Greeter;` + caller), capable client caps
  (`workspace.fileOperations.willRename`, `resourceOperations rename`):
  `willRenameFiles Greeter.pas -> Saluter.pas` (edits OK), apply as `didChange`,
  `didRenameFiles`, then `willRenameFiles Saluter.pas -> Greeter.pas` (null) and
  `willRenameFiles Saluter.pas -> Helper.pas` (null).
- **Where to start:** `TryResolveMoveTarget` / `HasMoveConflict` /
  `ApplyDidRenameFiles` in `blaise-lsp/src/main/pascal/Lsp.Ide.Moves.pas`;
  check whether the didRename close drops the old unit-name registration and
  whether the carried file's semantic decl is current when the second move runs.
  Server rev at filing: `lsp/integration` past `d056148`.
