# ADR 0005 — Freshness vs versioning: two stories, one clock stays out (st-sds)

**Status:** accepted · **Horizon:** 1 · **Date:** 2026-07-14

Decides that "is this output current?" (freshness) and "what state is the world
in, and how do I name and traverse states?" (versioning) are distinct concerns
with distinct mechanisms — and that a monotonic event clock belongs only to the
second. Surfaced while designing st-sds's persistence; keeps a logical clock out
of the freshness path.

## Context

st-sds persists build history beyond the single last-build trace (Horizon 1). The
tempting design was a global monotonic **event-id** — a logical clock stamping
every distinct observation — with output freshness reasoned as "is my as-of id
behind the world's?", LSN/watermark style. It reads as the natural substrate for
the near-term targeted-rebuild goal (st-066).

Three things argued it out of the freshness path:

- **We already answer freshness exactly.** `cache.rkt` compares per-input
  *content-hashes* over the dependency graph (ADR 0001/0003); `changed-names` /
  `--why` attribute *which* input moved. Content + graph **is** the freshness
  mechanism. A monotonic id adds no precision over it.

- **An id can't see a content revert (ABA).** Ids advance on every distinct
  observation, including `A → B → A`: an output built against the first `A` has a
  lower id than the input's latest, so the id says "stale" while the content is
  identical. A content compare must arbitrate anyway — so the id can only ever be
  a *cheap trigger* atop the content truth, which is exactly early cutoff
  (ADR 0003), never a decider.

- **The id's real value is a different question.** A total order over whole states
  — naming them, branching, tagging, traversing — is git's job. The roadmap
  already houses that: Horizon 3, "non-linear time: git-like branching and
  grafting of database-programs." The monotonic id is the seed of *that* story,
  not a freshness primitive H1 is missing.

## Decisions

1. **Freshness is content-hash + dependency graph, per-input — never a clock.**
   st-sds gives this existing mechanism *memory* (a history of observations), not
   a new rule for deciding staleness.

2. **History records order for browsing only; freshness never consults it.** The
   append sequence (or source-epoch) orders builds so "when did X last change?" is
   answerable, but staleness reads hashes and edges, never the ordinal. This is
   the line that keeps the two stories from bleeding into each other.

3. **The monotonic event-id / refs / branches / tags are the versioning story =
   Horizon 3, not built now.** If and when non-linear time arrives, it layers over
   the same observation log as its own concern — additive, not a retrofit of the
   freshness path.

4. **Content-hash stays the arbiter.** Any future cheap staleness *hint* (an id, an
   mtime) is an optimization over the content truth, never the truth — so it
   inherits early cutoff's exactness and never forces a false rebuild on a revert.

## Consequences

- st-sds shrinks to what H1 needs: persist and historize the content-hash
  observations and per-derivation bases `cache.rkt` already computes, projected
  into Datalog (provenance-datalog.rkt). No clock, no refs. See st-sds's design.
- st-066 (targeted rebuild) folds over the observation history using content +
  graph; it gains nothing from a freshness clock, so nothing here pre-shapes it
  wrongly or blocks it.
- Horizon 3's versioning model gets a clean seam: it is additive over the same
  observation log, not a rework of freshness.
- No change to `cache.rkt`'s role or the existing input fingerprint (ADR 0001/
  0003) — this ADR records what st-sds must **not** add.

## Amendment 2026-12-29: a build may reuse a file's stored hash (st-mxr.10)

**The decision.** In a `--build` given `--reuse-dir-hashes`, a file of a `'dir`
artifact is not read when the engine holds its content hash and `stat` says the
file is as it was when that hash was taken: the same size, modification time,
change time (both in nanoseconds), inode and device, with the hash taken at least
two seconds after both times. The stored hash is used in the file's place. Every
other build reads every file and replaces the stored hashes
([`dir-hash-store.rkt`](../../src/dir-hash-store.rkt)). A file's address is still
its content hash. What `stat` says decides only whether a stored hash may be
reused.

It applies to the files of directory artifacts and to nothing else. A SQLite or
DuckDB mirror is overwritten in place by another process outside the build lock,
and an unclean shutdown can leave new bytes under old times. A plain `'file`
input may live in the image, where a deploy can repeat a file's size,
modification time and inode. Code files are few and small.

**Why.** salishsea publishes a saved sighting by rewriting one day file, and the
build then hashed the other 4,305 files of `days/` before the run, after it, and
again for the tasks that read it. The user's bar is that a saved sighting is
published within three seconds (st-mxr).

**What this contradicts.** Each of these holds without the flag and is weakened
under it, for the files of directory artifacts:

- decision 1 above, "never a clock": whether a file is read now depends on its
  times and on the clock when its hash was taken;
- decision 4 above, "an optimization over the content truth, never the truth": a
  reused hash is taken as the file's content without checking it;
- [ADR 0003](0003-early-cutoff.md) decision 2, "after a clean run, the task's
  outputs are content-hashed": a file the run did not touch contributes the hash
  taken earlier;
- [ADR 0015](0015-a-task-is-told-which-inputs-changed.md) decision 2, recorded
  outputs that are "present, and digesting to what the last clean run recorded",
  and the definition of `prior-complete-build?` in
  [`exec.rkt`](../../src/exec.rkt), which asks for each `'dir` output's current
  tree digest: the digest may be made from stored hashes;
- the comment in [`written.rkt`](../../src/written.rkt) that a cached observation
  never outlives the build that made it, and the comment at `dir-tree-hashes` in
  [`cache.rkt`](../../src/cache.rkt) that a directory nobody in the build wrote is
  walked on every ask: a stored hash outlives its build. The walk still happens,
  so a new or missing file is always seen, but an unchanged file is not read.

**What it assumes.** No writer of these directories writes through a shared memory
mapping. A second store to a page that is already dirty changes the file's bytes
and none of the five fields (tried on ext4). It also assumes that the file times
and the engine's clock are the same machine's clock, as they are on a local
filesystem. The two seconds cover a write made in the same tick of the kernel's
clock as the write before it. Stored hashes from before a reboot are discarded,
and where the boot id cannot be read (macOS) nothing is reused.

**What a wrong reuse costs.** Nothing reports it. The next build without the flag
reads the file, finds that its hash differs from what was recorded, and reruns the
task that produced the file, or for a directory no task produces the tasks that
read it. The rerun overwrites the wrong result, and that is the whole correction.
It reaches only the directories that build asks about, in the state directory and
export directory it is run with. And it does not happen if the bytes return to
what the reused hash describes before that build: then the record is right again,
and whatever ran in between keeps what it read.

So a project passes the flag only where a build without it also runs regularly
over the same directories.
