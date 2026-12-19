# ADR 0021 — Taxon assertions carry their source, and the most specific rank speaks (st-a7z)

**Status:** proposed · **Horizon:** 2 (reasoning) · **Date:** 2026-12-19

The engine half of beeatlas [ADR 0049](https://github.com/rainhead/beeatlas/blob/main/docs/adr/0049-a-species-trait-is-a-set-of-sourced-assertions.md), which decides what a species' traits are and how its pages show them. This ADR decides what changes in the taxon reasoning node to make that possible.

## Context

The taxon reasoning node (`taxon-inherit.rkt`, `taxon-derive.rkt`, the `taxon-reasoning` task in `beeatlas.rkt`) reads one fact file, `data/taxon-traits.rktd`. Each assertion in it says that a trait holds for a taxon at some rank and for everything below it. The file's glossary defines every value, and the parser refuses a value without a definition. The node passes assertions down the rank tree, with the asserting taxon as the proof, and writes `species_reasoning.json`. When one species is reached by two different values for the same trait, `trait-conflicts` reports it and the beeatlas node fails. ADR 0008 deferred "defeasible override", the most specific assertion winning, "until a real lineage actually conflicts".

BeeAtlas now wants assertions transcribed from the literature, and they differ from the curated file in four ways.

- **They have a source,** and each must be published with it: a citation, the place in the source, and often the primary reference the source compiled the claim from.
- **They carry more than a value.** Cane, Griswold & Parker 2007 report a nest's site, its materials and the part of the nest they were used for together. They also mark doubtful reports, and some claims describe a region or one sex.
- **Sources disagree, and that is not an error.** Cane et al. report two different nests for *Osmia integra* from two observers. Failing the build on that would make the literature unpublishable.
- **They are made about groups a source defines.** Michener 2007 states nest material for *Megachile* "Group 1", a set of subgenera, then states a different material for one species in it, *M. montivaga*. That is the real lineage conflict ADR 0008 was waiting for: a species assertion and a group assertion that both reach one species, where the species assertion should win.

## Decisions

1. **The node reads a directory of fact files, one per source, from the beeatlas checkout.** The files live in beeatlas's `content/trait-assertions/`, with one shared glossary file. The directory is one authoritative input artifact, content-addressed over its files, so adding a source changes no graph. `data/taxon-traits.rktd` moves there as the file whose source is the atlas: it is BeeAtlas's data, and ADR 0020's reasoning about a project's graph applies equally to its facts.

2. **A fact file opens with its source.** The header gives a key, the full citation, a URL or DOI, the terms of use, and a status of `draft` or `checked`. The node reads only `checked` files and lists `draft` ones in its note, so a transcription can be committed before a curator has compared it with the source.

3. **An assertion carries named, optional fields.** The fields are `qualifier`, `cited`, `locator`, `verbatim`, `region`, `sex`, `caste` and `atlas-name`, beside the existing `hosts` and `note`. A trait's value may be structured: a `nest` assertion holds `site`, `material` and `part`, each taking one or more glossary values; a `flight-season` holds a first and last month. The parser refuses an unknown field, an undefined value, and an undefined region, as it refuses an undefined value now: a hand-edited file that drops something silently publishes less than its author wrote.

4. **A file may define a group and assert about it.** A group lists its members as taxa in the atlas's taxonomy, and an assertion about the group reaches each member's subtree with the group as its proof. For specificity, a group ranks one step coarser than its coarsest member. This is how a source's own grouping, or a subgenus whose boundaries differ from ours, is stated without pretending it is one of our taxa.

5. **An assertion joins the taxonomy by `atlas-name` when it has one,** and by its printed rank and name otherwise. `atlas-name` may list several taxa, when the printed name covered what are now several species and the curator cannot say which one the source observed. Such an assertion reaches each of them but is never effective (decision 6). `unresolved-assertions` keeps reporting what joins nothing. It stays a report, not a failure, as now.

6. **The most specific rank speaks, and nothing else is overridden.** This is ADR 0008's deferred override, decided on the lineage it was waiting for. Effective assertions are decided separately for each species, each property of a trait, and each sex or caste:
   - **Per property.** For a structured trait, each property (a nest's `site`, its `material`) is decided on its own, among the assertions that state it. A species assertion that states only a site leaves a genus assertion about material effective.
   - **Per sex or caste.** An assertion about one sex or caste outranks only assertions about the same sex or caste, or about none, and only for that sex or caste.
   - **Not per region.** Region does not enter the rule; the page uses it for ordering and labels.

   Within those, the effective assertions are the ones whose proof sits at the most specific rank that reaches the species. Every reaching assertion is still published, each with its proof; only the effective ones are marked as such. A conflict between sources stops failing the node. `trait-conflicts` keeps reporting it in the node's note, because a conflict at the effective rank means a reader sees disagreeing sources, which a curator may want to know about.

7. **A correction overrules a named assertion before inheritance, as ADR 0009 decides.** It lives in the atlas's file. It names the assertion it overrules by source, taxon and trait, plus whichever further fields (value, `cited`, `region`, `sex`) it takes to match exactly one assertion, and says `replace` (with the new value) or `retract`, and why. The node refuses a correction that matches more than one assertion: silently overruling two would retract a report nobody looked at. The overruled assertion is dropped before the closure runs, so it is never published. A correction that names no existing assertion is reported in the node's note, as `corrections-drift.rkt` reports a stale `expected_upstream`, because the likely cause is that the assertion was since fixed in its file.

8. **The per-species traits from the mart become assertions too.** The node already reads `species_traits.parquet` to cross-check its results. It now also emits those values as species-rank assertions whose source is Bee-Gap or Fowler, so a species page renders one list. The mart's own corrections have already applied by then. Their vocabulary gets glossary entries of its own and is not translated.

9. **`species_reasoning.json` carries structured assertions, not only sentences.** Per species, it lists each reaching assertion with its trait, its fields, its source key, its proof, and whether it is effective. A proof is one of two kinds, marked as such: a taxon (its rank and name), or a group (the source that defines it and the group's name). A group is never written as if it were a taxon, since it is not one of ours. It also carries the sources and the glossary once each. The page composes the wording; `explanation-string` remains for the sentence form while the page moves over.

## Consequences

- `parse-fact-file` grows the header, the fields, structured values, groups and corrections; `read-fact-file` becomes a read of the directory. The datalog theory gains a group's membership and the specificity order, but its closure is unchanged: a group asserting at its members is ordinary `asserts` facts with a different proof.
- The beeatlas node no longer fails on a conflict. That was its way of forcing this decision, and the decision is now made.
- The `taxon-reasoning` task's inputs change, which is a change to the beeatlas graph. ADR 0020 says beeatlas's graph moves to its own repository when it next changes; this work either does that move or records why it waits.
- Literature conflicts become routine content in the node's note. If that note grows too long to read, the report should count conflicts by source rather than list them.

## Rejected alternatives

- **Keep the fact file in Stelis and add the literature to it.** The facts describe BeeAtlas's taxa and come from its sources. Every transcription would be a Stelis commit, the lockstep ADR 0020 removed for graphs.
- **One file holding every source.** A source could no longer be reviewed, marked `checked`, or withdrawn as a unit.
- **Put the literature in dbt seeds and leave the node alone.** It was beeatlas ADR 0049's first draft. A flat row cannot hold a nest's site together with its materials, and pages would have three trait mechanisms.
- **Keep failing on conflicts.** It would make the literature unpublishable: two observers reporting two different nests is the normal case.
- **Override by source rather than by rank** (one source always beating another). Which source is better is a judgement per claim, and ADR 0009's corrections already exist for that. Rank specificity is the one ordering that needs no judgement.
