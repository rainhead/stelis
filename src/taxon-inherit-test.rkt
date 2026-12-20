#lang racket/base

;; The pure taxon-inheritance core (st-ozp). Pins what ADR 0008 claims earns the
;; substrate: a trait asserted ONCE at a high rank reaches every descendant, at
;; UNBOUNDED depth, through a SPARSE lineage, carrying the proof of where it came
;; from — and reaches nothing outside that lineage.
;;
;; The fixture is the real beeatlas cuckoo taxonomy in miniature: Nomadinae (a
;; subfamily, 3–4 ranks above its species) and Psithyrus (a subgenus, 1 rank
;; above), with a non-cuckoo Bombus alongside as the negative control.

(require rackunit
         racket/list
         racket/string
         "taxon-inherit.rkt")

;; --- Fixture -------------------------------------------------------------------

;; (family subfamily tribe genus subgenus species) — #f = the rank is absent,
;; which is the common case for subgenus.
(define (lineage . names)
  (lineage->taxa (map cons RANKS names)))

(define fixture
  (merge-taxa
   (append
    ;; deep + sparse: no subgenus, so species hangs off genus, 3 ranks below Nomadinae
    (lineage "Apidae" "Nomadinae" "Nomadini" "Nomada" #f "Nomada bella")
    ;; deeper: subgenus present, 4 ranks below Nomadinae
    (lineage "Apidae" "Nomadinae" "Epeolini" "Epeolus" "Argyroselenis" "Epeolus minimus")
    ;; the shallow assertion: Psithyrus is a SUBGENUS, one rank above its species
    (lineage "Apidae" "Apinae" "Bombini" "Bombus" "Psithyrus" "Bombus insularis")
    ;; negative control: same genus, no Psithyrus — must inherit nothing
    (lineage "Apidae" "Apinae" "Bombini" "Bombus" #f "Bombus melanopygus"))))

;; Two attachments: assertion identities at the taxa they hold for. What each
;; assertion SAYS lives outside the theory (taxon-assertions.rkt); the closure
;; only carries identities, which is what lets two sources say the same thing
;; and stay two assertions.
(define attachments
  '((subfamily:Nomadinae . atlas#1.1)
    (subgenus:Psithyrus . atlas#2.1)))

(define thy (taxonomy->theory fixture attachments))
(define rows (holdings thy)) ; (subject assertion attachment-key)

(define (reaching subject)
  (for/list ([r (in-list rows)] #:when (eq? (first r) subject)) r))
(define (sole subject)
  (define ts (reaching subject))
  (check-equal? (length ts) 1 (format "~a should be reached by exactly one assertion" subject))
  (first ts))

;; --- Sparse lineages still form one unbroken chain -----------------------------

(define nomada-chain (lineage "Apidae" "Nomadinae" "Nomadini" "Nomada" #f "Nomada bella"))
(check-equal? (map taxon-key nomada-chain)
              '(family:Apidae subfamily:Nomadinae tribe:Nomadini
                genus:Nomada |species:Nomada bella|)
              "a missing rank contributes no node")
(check-equal? (taxon-parent (last nomada-chain)) 'genus:Nomada
              "…and the next present rank links to the NEAREST present ancestor, not a hole")

;; --- Inheritance: unbounded depth, through the gap ------------------------------

(check-equal? (sole '|species:Nomada bella|) '(|species:Nomada bella| atlas#1.1 subfamily:Nomadinae)
              "3 ranks up, across an absent subgenus — the closure, not a 1-level join")
(check-equal? (third (sole '|species:Epeolus minimus|)) 'subfamily:Nomadinae
              "…and 4 ranks up through a present subgenus: depth is not fixed")

;; --- Inheritance from a LOW rank, and only within its lineage -------------------

(check-equal? (sole '|species:Bombus insularis|) '(|species:Bombus insularis| atlas#2.1 subgenus:Psithyrus)
              "an assertion one rank up reaches its species too")
(check-equal? (reaching '|species:Bombus melanopygus|) '()
              "a sibling species outside the asserting subgenus is reached by NOTHING (closed world)")
(check-equal? (reaching 'subfamily:Apinae) '()
              "…and an assertion never travels UP: Apinae is not cleptoparasitic")

;; --- The assertion holds at its own taxon (reflexive) ---------------------------

(check-equal? (sole 'subfamily:Nomadinae) '(subfamily:Nomadinae atlas#1.1 subfamily:Nomadinae)
              "the attaching taxon is reached itself, through itself")

;; --- Everything the two attachments reach ---------------------------------------

(check-equal? (sort (map (lambda (r) (symbol->string (first r))) rows) string<?)
              (sort (list "species:Nomada bella" "species:Epeolus minimus"
                          "species:Bombus insularis"
                          "subfamily:Nomadinae" "tribe:Nomadini" "tribe:Epeolini"
                          "genus:Nomada" "genus:Epeolus" "subgenus:Argyroselenis"
                          "subgenus:Psithyrus")
                    string<?)
              "two attachments characterize the whole subtree beneath them — and nothing else")

;; --- One assertion attached at two taxa (a group) -------------------------------

(define grouped
  (holdings (taxonomy->theory fixture '((genus:Nomada . lit#1.1) (genus:Epeolus . lit#1.1)))))
(check-equal? (map first (filter (lambda (r) (eq? 'lit#1.1 (second r))) grouped))
              '(genus:Epeolus genus:Nomada |species:Epeolus minimus| |species:Nomada bella|
                subgenus:Argyroselenis)
              "one identity attached at two taxa reaches both subtrees")

;; --- Attachments at taxa the taxonomy lacks are skipped here ---------------------

(check-equal? (holdings (taxonomy->theory fixture '((subfamily:Xylocopinae . lit#1.1)))) '()
              "the caller resolves names and reports misses; the theory just skips them")

;; --- Determinism (a day-one property, DESIGN) -----------------------------------

(check-equal? (holdings (taxonomy->theory fixture attachments)) rows
              "same taxonomy + attachments ⇒ same rows, same order")
(check-equal? (holdings (taxonomy->theory (reverse fixture) (reverse attachments))) rows
              "…independent of the order the facts were asserted in")

;; --- Homonyms are an error, not a silent mis-graft -------------------------------

(check-exn #rx"homonym: subgenus:Triepeolus"
           (lambda ()
             (merge-taxa
              (append (lineage "Apidae" "Nomadinae" "Epeolini" "Triepeolus" "Triepeolus" #f)
                      (lineage "Apidae" "Nomadinae" "Epeolini" "Epeolus" "Triepeolus" #f))))
           "the same rank+name under two DIFFERENT lineages would graft a subtree wrongly")

;; --- a rank GAP is not a homonym -------------------------------------------------
;; One blank cell used to fail the whole node. Melecta from a complete row hangs
;; off tribe:Melectini; from a row whose tribe cell is blank it hangs off
;; subfamily:Apinae. The parents are on ONE lineage — the second row just carried
;; less — so this resolves to the most specific parent rather than raising.

(define gapped
  (merge-taxa
   (append (lineage "Apidae" "Apinae" "Melectini" "Melecta" #f "Melecta pacifica")
           (lineage "Apidae" "Apinae" #f          "Melecta" #f "Melecta separata"))))
(define melecta (findf (lambda (t) (eq? 'genus:Melecta (taxon-key t))) gapped))
(check-equal? (taxon-parent melecta) 'tribe:Melectini
              "a rank gap resolves to the MOST SPECIFIC parent, not an error")

;; …and an assertion still descends through the repaired chain to BOTH species
(check-equal? (sort (for/list ([r (in-list (holdings (taxonomy->theory gapped '((tribe:Melectini . a#1.1)))))]
                               #:when (regexp-match? #rx"^species:" (symbol->string (first r))))
                      (symbol->string (first r)))
                    string<?)
              '("species:Melecta pacifica" "species:Melecta separata")
              "…and the gapped row's species is still reached — the chain was not broken")

;; the order the rows arrive in must not change the outcome
(check-equal? (taxon-parent
               (findf (lambda (t) (eq? 'genus:Melecta (taxon-key t)))
                      (merge-taxa
                       (append (lineage "Apidae" "Apinae" #f "Melecta" #f "Melecta separata")
                               (lineage "Apidae" "Apinae" "Melectini" "Melecta" #f "Melecta pacifica")))))
              'tribe:Melectini
              "…whichever order the gapped and complete rows arrive in")

;; --- Conflicts and prose read the atlas's rows --------------------------------
;; `inherited' is the atlas's own scalar assertions as they reach a taxon, built by
;; taxon-assertions.rkt's atlas-view. These tests build the rows by hand.

(define (row subject value source rank name)
  (inherited subject 'nesting value source rank name))
(define bella (row '|species:Nomada bella| 'cleptoparasitic 'subfamily:Nomadinae 'subfamily "Nomadinae"))
(define nomadinae (row 'subfamily:Nomadinae 'cleptoparasitic 'subfamily:Nomadinae 'subfamily "Nomadinae"))
(define insularis (row '|species:Bombus insularis| 'cleptoparasitic 'subgenus:Psithyrus 'subgenus "Psithyrus"))

(check-equal? (trait-conflicts (list bella nomadinae insularis)) '()
              "the real cuckoo lineages are disjoint — defeasible override stays deferred")
(define cs (trait-conflicts (list bella (row '|species:Nomada bella| 'ground 'genus:Nomada 'genus "Nomada"))))
(check-equal? (length cs) 1)
(check-equal? (sort (map (lambda (r) (symbol->string (inherited-source r))) (third (first cs))) string<?)
              '("genus:Nomada" "subfamily:Nomadinae")
              "…and a conflict names both claimants, so most-specific-wins can be decided on data")

;; --- Prose: the published half ---------------------------------------------------
;; The composed sentence carries only what is SPECIFIC — the proof, the hosts, any
;; particular note. What "cleptoparasitic" MEANS is deliberately absent: that lives
;; in the glossary and is rendered once per page, not restated per species.

(check-equal? (explanation-string bella "Nomada bella" "ground-nesting bees, chiefly Andrena" #f)
              (string-append "Nomada bella is cleptoparasitic, inherited from the "
                             "subfamily Nomadinae. It parasitizes ground-nesting "
                             "bees, chiefly Andrena.")
              "proof + hosts; no definition of the term")
(check-equal? (explanation-string nomadinae "Nomadinae" "ground-nesting bees, chiefly Andrena" #f)
              "Nomadinae is cleptoparasitic. It parasitizes ground-nesting bees, chiefly Andrena."
              "a trait asserted AT a taxon is not 'inherited from' anywhere")
(check-equal? (explanation-string insularis "Bombus insularis" "other bumble bees"
                                  "The host's own workers raise her offspring.")
              (string-append "Bombus insularis is cleptoparasitic, inherited from the "
                             "subgenus Psithyrus. It parasitizes other bumble bees. "
                             "The host's own workers raise her offspring.")
              "an optional note appends only where a lineage has something particular")
(check-equal? (explanation-string bella "Nomada bella" #f #f)
              "Nomada bella is cleptoparasitic, inherited from the subfamily Nomadinae."
              "…and with no hosts or note, the proof alone still reads as a sentence")

;; A checklist carries genus-level records as species-rank rows, so a node can
;; inherit from another node PUBLISHED UNDER THE SAME NAME. Comparing keys alone
;; produces "Stelis is cleptoparasitic, inherited from the genus Stelis."
(check-equal? (explanation-string (row 'species:Stelis 'cleptoparasitic 'genus:Stelis 'genus "Stelis")
                                  "Stelis" #f #f)
              "Stelis is cleptoparasitic."
              "two nodes published under one name are one taxon to a reader — no self-reference")
