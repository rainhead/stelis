# ADR 0021 — Taxon assertions carry their source, and sources may disagree (st-a7z)

**Status:** accepted · **Horizon:** 2 (reasoning) · **Date:** 2026-12-19

The engine half of beeatlas [ADR 0049](https://github.com/rainhead/beeatlas/blob/main/docs/adr/0049-a-species-trait-is-a-set-of-sourced-assertions.md), which decides what a species' traits are and how its pages show them. This ADR decides what changes in taxon reasoning to make that possible, and in what order.

## Context

The taxon reasoning node reads one fact file, `data/taxon-traits.rktd`, through three modules:

- `taxon-inherit.rkt`, the pure core: the parser, the Datalog theory and the queries.
- `taxon-derive.rkt`, the seam that reads the beeatlas marts and writes the artifacts.
- `taxon-edges.rkt`, which types the cuckoo-bee dependency edges in `species_dependencies.json`.

Each assertion says that a trait holds for a taxon at some rank and for everything below it. The file's glossary defines every value, and the parser refuses a value without a definition. In the theory an assertion is the fact `asserts(K, T, V)`, a taxon, a trait and a value. A derived trait's proof is the taxon that asserted it, and `assertion-index` finds an assertion's prose by taxon and trait. When one species is reached by two different values for one trait, `trait-conflicts` reports it and the node fails. The edges rely on that: `taxon-edges.rkt` reads one `nesting` fact per species and types a parasite's edge by whether it is `cleptoparasitic`.

BeeAtlas now wants assertions transcribed from the literature. They differ from the curated file in five ways.

- **They have a source,** and each must be published with it: a citation, the place in the source, and often the primary reference the source compiled the assertion from.
- **They carry more than a value.** Cane, Griswold & Parker 2007 report a nest's site, its materials and the part of the nest they were used for together. They also mark doubtful reports, and some assertions describe a region or one sex.
- **One source makes several assertions about one taxon and trait,** and two sources can make the same one. Cane et al. report two different nests for *Osmia integra* from two observers. The current theory would merge two identical facts, and `assertion-index` would let one *O. integra* nest overwrite the other.
- **Sources disagree, and that is not an error.** Failing the build on it would make the literature unpublishable.
- **They are made about groups a source defines.** Michener 2007 states nest material for *Megachile* "Group 1", a set of subgenera, then a different material for one species in it, *M. montivaga*. The current theory has no way to name a group as a proof.

Most of the first literature data is about species and needs no inheritance at all; only group statements such as Michener's do. What brings it into this node is that it must sit beside the curated assertions as one mechanism, with nested values. This widens ADR 0008 decision 5: the node becomes where BeeAtlas's sourced traits are published, not only where traits are inherited.

## Decisions

1. **First, beeatlas's graph and its seam move to the beeatlas repository, as ADR 0020 intends.** `src/beeatlas.rkt`, `taxon-derive.rkt` and the tests that need a beeatlas checkout (`taxon-derive-integration-test.rkt` among them) move to beeatlas, as salishsea's graph did. The pure cores (`taxon-inherit.rkt` and whichever of `taxon-edges.rkt` and `taxon-risk.rkt` hold no beeatlas column names) stay in the engine collection. Without the move, the fact files and the code that reads beeatlas's marts would sit in two repositories, and every change to either would be two pull requests and a pin move, the lockstep ADR 0020 removed. The rest of this ADR assumes the move is done.

2. **Fact files live in beeatlas, one per source, read as one directory.** They live in `content/trait-assertions/`, beside one shared glossary file. The directory is one authoritative `'dir` input artifact. `input-hash` already digests a directory input by its tree, and the input snapshot records each file's hash, so `--why` names the changed source file and adding a source changes no graph. `data/taxon-traits.rktd` moves there as the file whose source is the atlas; its `(glossary …)` section moves into the shared glossary.

3. **A fact file opens with its source's key and a status.** The key names an entry in beeatlas's publications register, `content/publications.toml`, which holds the citation, the DOI or URL and the terms of use; the atlas's own file uses `beeatlas`. Stelis does not read the register. Racket has no TOML reader in its standard library, and formatting a bibliography is the site's work, so Stelis passes keys through and the beeatlas build checks them. The status is `draft` or `checked`. An assertion may carry its own `draft` status, so one added to a `checked` file, or an existing one edited, is held back without unpublishing the rest. Draft files and assertions are parsed on every build, and their errors are reported in the node's note without failing it, so mistakes show up before a curator checks the file rather than after. Errors in `checked` files fail the node, as now.

4. **The glossary is keyed by trait and property.** A value is defined for the place it is used: `nest/site/wood` and `nest/material/wood-chips` are different entries, and Bee-Gap's "Wood" would be a third if it were ever brought in. Regions are defined in the same file, each with its relation to Washington: within, overlapping, adjacent, or elsewhere.

5. **An assertion carries named, optional fields.** These are `qualifier`, `cited`, `locator`, `verbatim`, `region`, `sex`, `caste` and `atlas-name`, beside the existing `hosts` and `note`. A trait's value may be structured: a `nest` assertion holds `site`, `material` and `part`, each taking one or more glossary values; a `flight-season` holds one or more month ranges, one for each generation the source reports. The parser refuses an unknown field, an undefined value and an undefined region.

6. **Each assertion has an identity, and the theory reasons about identities, not values.** The parser numbers each assertion within its source (source key and position), and the theory asserts `asserts(K, A)`: assertion `A` attaches to taxon `K`. Inheritance derives `has-trait(X, A)` for every species `X` at or below `K`. The trait, the value, the fields, the source and the proof are all looked up by `A`, outside the theory. The closure keeps its downward shape and its cost. What changes is everything that read a value out of the theory: `inherited`, `inherited<?`, `assertion-index`, the artifact writer and `explanation-string`. Two identical assertions from two sources stay two, Cane's two *O. integra* nests stay two, and a structured value never enters the theory.

7. **A group is an attachment with its own proof.** A file defines a group by listing its members as taxa in the atlas's taxonomy. An assertion about the group attaches at each member, and its proof is the group: the source that defines it and the group's name, never presented as one of our taxa.

8. **Assertions join the taxonomy by a stated rule.** A species-rank assertion joins by the lowercased binomial, which is the key the seam already builds species from (`species:osmia integra`). A higher rank joins by rank and name as printed. `atlas-name` overrides either. It may list several species when the printed name covered what are now several and the curator cannot say which one the source observed; the assertion then attaches to each, marked as covering several. In a `checked` file an assertion that joins nothing fails the node, because the literature is transcribed only for taxa in the atlas, so a miss is a typo. In the atlas's own file it stays a report, as now, because a curated assertion may name a taxon with no local species.

9. **Literature assertions are never compared with one another, and the curated file keeps its conflict check.** `trait-conflicts` runs only over the atlas file's assertions, as it does now, and still fails the node. Disagreement among literature assertions is the normal case, and their structured values have no single meaning of "different". The cuckoo-bee edges read only the atlas file's assertions, so `taxon-edges.rkt` keeps its one-value-per-species input. Choosing one value per species from literature assertions, ADR 0008's deferred override, stays deferred to the beeatlas ADR that builds trait filters. These drafts' reviews found what that rule must handle: a group inside a genus, structured properties decided separately, one sex or caste, and names that covered several species.

10. **A correction to a literature assertion lives in the atlas's file and is applied in the node.** This amends ADR 0009 decision 2 for file assertions. That decision put the fix in dbt because the values it corrected were in dbt; these are not, so the fix sits where the assertions are read. The rules:
    - **Which assertion.** A correction names its target by source, taxon and trait, plus whichever further fields (`cited`, `locator`, `region`, `sex`) it takes to match exactly one. It always states the overruled value, which is the citation ADR 0009 decision 3 requires, whether or not matching needs it. A correction that matches more than one assertion fails the node. One that matches none is reported, as `corrections-drift.rkt` reports a stale `expected_upstream`.
    - **Never a mart value.** It may not target a value from the `species_traits` mart; those are corrected in `bee_traits_corrections.csv`, as now.
    - **What gets published.** A `replace` publishes the replacement as the atlas's assertion, with its reason and a pointer to the assertion it overruled. A `retract` publishes the overruled assertion's source and the reason in place of its value. Either way a reader can see that a source was corrected, as ADR 0009 decision 1 requires.

11. **The mart's per-species traits are not turned into assertions.** The node keeps reading `species_traits.parquet` for the Bee-Gap cross-check and the edges, exactly as now. Making those values assertions would put a second `nesting` vocabulary into the edges' input. It would also cite Bee-Gap for the one value a correction replaced, and present the genus table we inferred from Bee-Gap as if Bee-Gap had stated it. Bringing them together is a later decision.

12. **`species_reasoning.json` grows, and keeps its old keys for one release.** A deploy renders against the previous nightly's file, so the page must read both shapes while the change rolls out: an old file without the new keys renders as having no literature assertions, not as an error. The existing keys (`glossary`, and per species `value`, `because` and `explanation`) stay for the atlas's own scalar assertions. New keys carry the rest:
    - per species `assertions`: identity, trait, value (a symbol, or for a structured value an object of property to list of values), fields, source key, and proof;
    - the glossary keyed by trait and property.

    A proof is `{"kind": "taxon", "rank", "name"}` or `{"kind": "group", "source", "name"}`. `explanation-string` stays for scalar atlas assertions only.

13. **Assertions are listed by how many atlas species their attachment covers, fewest first.** It is a display order only, not precedence. A species assertion covers one species. A group or taxon covers its members' species, and ties break by name. This orders a group spanning two subgenera against one member's own subgenus, which "most specific rank" cannot.

14. **A parse-only check runs in beeatlas's CI.** Stelis gains a command that parses a fact directory against a species list and reports what would fail the node. beeatlas runs it on every pull request that touches `content/trait-assertions/`, so a typo fails a pull request instead of the 03:00 nightly.

## Consequences

- The work lands in this order: the beeatlas graph moves (decision 1); the parser, the theory and the check command change here; beeatlas moves its Stelis pin and adds the directory, the glossary and the atlas's file in one pull request; literature files follow as `draft`.
- `parse-fact-file` grows the header, the fields, structured values, groups, corrections and per-assertion status; `read-fact-file` becomes a read of the directory. The theory's facts change shape (decision 6). That is more change to `taxon-inherit.rkt` than to anything else in this ADR.
- The beeatlas species page gets literature assertions as a list of their own beside the rows it shows today (beeatlas ADR 0049).
- A conflict among the atlas's own assertions still fails the node, as now.

## Rejected alternatives

- **Keep the fact file in Stelis and add the literature to it.** The facts describe BeeAtlas's taxa and come from its sources. Every transcription would be a Stelis commit.
- **Move the facts before the graph.** The fact-file format would then live in one repository and the files in another, with the seam that reads beeatlas's marts on the Stelis side. Every format change would be two commits and a pin move.
- **Put the citation in each fact file's header.** BeeAtlas already keeps citations in three places as free text; a fourth copy per fact file would be one more to fall out of step.
- **One file holding every source.** A source could no longer be reviewed, marked `checked`, or withdrawn as a unit.
- **Put the literature in dbt seeds and leave the node alone.** It was beeatlas ADR 0049's first draft. A flat row cannot hold a nest's site together with its materials, and pages would have three trait mechanisms.
- **Keep the theory's `asserts(K, T, V)` and add a proof slot.** It would still merge identical assertions from two sources, and every new field would become another argument of every rule.
- **Fail on any conflict, as now.** Two observers reporting two different nests is the normal case in the literature.
