#lang racket/base

;; Sourced trait assertions (st-a7z, ADR 0021). Each test writes a small fact
;; directory to a temporary folder, reads it, and joins it to a taxonomy in
;; miniature, keyed the way beeatlas keys its own (a species by its lowercased
;; canonical name).

(require rackunit
         racket/file
         racket/list
         racket/string
         "taxon-inherit.rkt"
         "taxon-assertions.rkt")

;; --- Fixture -------------------------------------------------------------------

(define (lineage . names) (lineage->taxa (map cons RANKS names)))

(define taxa
  (merge-taxa
   (append
    (lineage "Apidae" "Nomadinae" "Nomadini" "Nomada" #f "nomada bella")
    (lineage "Megachilidae" "Megachilinae" "Osmiini" "Osmia" "Acanthosmioides" "osmia integra")
    (lineage "Megachilidae" "Megachilinae" "Osmiini" "Osmia" "Acanthosmioides" "osmia kenoyeri")
    (lineage "Megachilidae" "Megachilinae" "Osmiini" "Osmia" "Melanosmia" "osmia densa")
    (lineage "Megachilidae" "Megachilinae" "Megachilini" "Megachile" "Xanthosarus" "megachile perihirta")
    (lineage "Megachilidae" "Megachilinae" "Megachilini" "Megachile" "Megachile" "megachile montivaga"))))

(define GLOSSARY
  '(glossary
    (trait nesting scalar (cleptoparasitic "A cuckoo bee."))
    (trait nest structured
      (site (soil "In the ground.") (surface "On a surface.") (wood "In wood."))
      (material (leaf "Leaf pieces.") (mud "Mud.") (petal "Petals.")))
    (trait flight-season months)
    (qualifier (uncertain "The source doubts it."))
    (region (pacific-northwest overlapping "Oregon, Washington, Idaho."))))

(define ATLAS
  '(trait-assertions (source beeatlas) (status checked)
    (subfamily "Nomadinae" (nesting cleptoparasitic (hosts "Andrena")))
    (genus "Xylocopa" (nesting cleptoparasitic))
    (correct (source cane-2007) (species "Osmia integra") (trait nest) (cited "Hicks 1926")
             (overruled (site surface) (material mud))
             (replace (site soil) (material mud))
             (reason "Hicks describes burrows, not surface nests."))))

(define CANE
  '(trait-assertions (source cane-2007) (status checked)
    (species "Osmia integra"
      (nest (site soil) (material leaf) (locator "Table 1"))
      (nest (site surface) (material mud) (cited "Hicks 1926") (locator "Table 1")))
    (species "Osmia kenoyeri" (nest (site soil) (material mud leaf)))
    (subgenus "Acanthosmioides" (flight-season (generation 4 6) (region pacific-northwest)))
    (species "Osmia densa" (nest (site wood) (material leaf (petal uncertain))))))

(define MICHENER
  '(trait-assertions (source michener-2007) (status checked)
    (define-group "Group 1" (genus "Megachile") (subgenus "Xanthosarus"))
    (group "Group 1" (nest (material leaf)))
    (species "Megachile montivaga" (nest (material petal)))))

(define DRAFT
  '(trait-assertions (source draft-2020) (status draft)
    (species "Osmia integra" (bogus x))
    (species "Nomada bella" (nesting cleptoparasitic))))

;; with-dir : (listof (cons filename datum-or-string)) (path -> any) -> any
(define (with-dir files proc)
  (define dir (make-temporary-directory "taxon-assertions-~a"))
  (dynamic-wind
   void
   (lambda ()
     (for ([f (in-list files)])
       (call-with-output-file (build-path dir (car f))
         (lambda (out) (if (string? (cdr f)) (write-string (cdr f) out) (write (cdr f) out)))))
     (proc dir))
   (lambda () (delete-directory/files dir))))

(define BASE
  (list (cons "glossary.rktd" GLOSSARY) (cons "beeatlas.rktd" ATLAS) (cons "cane-2007.rktd" CANE)
        (cons "michener-2007.rktd" MICHENER) (cons "draft-2020.rktd" DRAFT)))

(define (derive files)
  (with-dir files
    (lambda (dir)
      (define-values (g fs report) (read-assertion-dir dir))
      (define-values (helds report2) (derive-assertions taxa g fs))
      (list g fs (append report report2) helds))))

(define (errors-of files)
  (with-handlers ([exn:fail:assertions? exn:fail:assertions-errors])
    (derive files)
    '()))

(define (replace-file files name datum)
  (map (lambda (f) (if (equal? (car f) name) (cons name datum) f)) files))

;; --- The whole directory --------------------------------------------------------

(define result (derive BASE))
(define report (third result))
(define helds (fourth result))

(define (of subject)
  (for/list ([h (in-list helds)] #:when (eq? (held-subject h) subject)) h))
(define (ids subject) (map (lambda (h) (symbol->string (tassertion-id (held-assertion h)))) (of subject)))

(check-equal? (map source-file-key (second result)) '(beeatlas cane-2007 draft-2020 michener-2007))

(check-true (for/or ([r (in-list report)]) (regexp-match? #rx"draft-2020.rktd: .*no trait bogus.*draft, left out" r))
            "an error in a draft is reported, not raised")
(check-true (for/or ([r (in-list report)]) (regexp-match? #rx"beeatlas#2.1: genus \"Xylocopa\" is not in the atlas's taxonomy" r))
            "a miss in the atlas's own file is reported: it may name a taxon with no local species")

;; Two different nests from one source stay two assertions; one is corrected.
(check-equal? (ids '|species:osmia integra|)
              '("beeatlas#3" "cane-2007#1.1" "cane-2007#3.1")
              "fewest species covered first (the two nests, 1 each), then the flight season (2)")
(define replaced (first (of '|species:osmia integra|)))
(check-equal? (tassertion-source (held-assertion replaced)) 'beeatlas
              "a replacement is the atlas's assertion…")
(check-equal? (first (held-correction replaced)) 'replace)
(check-equal? (tassertion-id (third (held-correction replaced))) 'cane-2007#1.2
              "…and carries the assertion it overruled, so the page can show both")
(check-equal? (hash-ref (tassertion-fields (held-assertion replaced)) 'cited) "Hicks 1926"
              "the replacement keeps the overruled assertion's citation")
(check-equal? (held-proof replaced) '(taxon species "Osmia integra")
              "a species proof names the taxon as the file wrote it, not by its lowercased key")

(define season (last (of '|species:osmia integra|)))
(check-equal? (held-covers season) 2)
(check-equal? (held-proof season) '(taxon subgenus "Acanthosmioides"))
(check-equal? (tassertion-value (held-assertion season)) '((4 . 6)))

;; A group whose members nest (Megachile contains Xanthosarus) reaches each
;; species once, and counts each species once.
(check-equal? (ids '|species:megachile perihirta|) '("michener-2007#2.1"))
(check-equal? (held-covers (first (of '|species:megachile perihirta|))) 2
              "covers is the size of the union, not the sum over members")
(check-equal? (held-proof (first (of '|species:megachile perihirta|))) '(group michener-2007 "Group 1"))
(check-equal? (ids '|species:megachile montivaga|) '("michener-2007#3.1" "michener-2007#2.1"))

;; The draft file's valid assertion is not published.
(check-equal? (ids '|species:nomada bella|) '("beeatlas#1.1"))

;; Per-value qualifiers: Cane's "L(+F?)".
(check-equal? (tassertion-value (held-assertion (first (of '|species:osmia densa|))))
              (hasheq 'site '((wood . #f)) 'material '((leaf . #f) (petal . uncertain))))

;; --- The atlas's view: the edges, the conflict check and the sentence ------------

(check-equal? (atlas-view helds)
              (list (inherited '|species:nomada bella| 'nesting 'cleptoparasitic
                               'subfamily:Nomadinae 'subfamily "Nomadinae"))
              "only the atlas's own scalar assertions: no literature, no replacement")

;; --- JSON (decision 12) ----------------------------------------------------------

(define rj (held->jsexpr replaced))
(check-equal? (hash-ref rj 'value)
              (hasheq 'site (list (hasheq 'value "soil")) 'material (list (hasheq 'value "mud"))))
(check-equal? (hash-ref (hash-ref (hash-ref rj 'correction) 'overrules) 'value)
              (hasheq 'site (list (hasheq 'value "surface")) 'material (list (hasheq 'value "mud"))))
(check-equal? (hash-ref rj 'proof) (hasheq 'kind "taxon" 'rank "species" 'name "Osmia integra"))
(check-equal? (hash-ref (held->jsexpr season) 'value) (hasheq 'generations '((4 6))))
(check-equal? (hash-ref (held->jsexpr season) 'fields) (hasheq 'region "pacific-northwest"))
(check-equal? (hash-ref (held->jsexpr (first (of '|species:megachile perihirta|))) 'proof)
              (hasheq 'kind "group" 'source "michener-2007" 'name "Group 1"))
(check-equal? (hash-ref (hash-ref (hash-ref (glossary->jsexpr (first result)) 'traits) 'nest) 'kind)
              "structured")

;; --- atlas-name: a name the atlas uses in place of the printed one ----------------

(define renamed
  (derive (replace-file BASE "michener-2007.rktd"
                        '(trait-assertions (source michener-2007) (status checked)
                          (species "Megachile perihirta-group"
                            (atlas-name "Megachile perihirta" "Megachile montivaga")
                            (nest (material leaf)))))))
(define rh (filter (lambda (h) (eq? 'michener-2007 (tassertion-source (held-assertion h)))) (fourth renamed)))
(check-equal? (map held-subject rh) '(|species:megachile montivaga| |species:megachile perihirta|))
(check-equal? (hash-ref (held->jsexpr (first rh)) 'atlas_names) '("Megachile perihirta" "Megachile montivaga"))
(check-equal? (hash-ref (held->jsexpr (first rh)) 'covers_several) #t)
(check-equal? (hash-ref (held->jsexpr (first rh)) 'printed_name) "Megachile perihirta-group")
(check-equal? (held-proof (first rh)) '(taxon species "Megachile montivaga"))

;; --- What fails ------------------------------------------------------------------

(define (fails-with rx files msg)
  (define errs (errors-of files))
  (check-true (for/or ([e (in-list errs)]) (regexp-match? rx e))
              (format "~a; errors were: ~s" msg errs)))

(fails-with #rx"cane-2007#1.1: species \"Osmia nonexistens\" is not in the atlas's taxonomy"
            (replace-file BASE "cane-2007.rktd"
                          '(trait-assertions (source cane-2007) (status checked)
                            (species "Osmia nonexistens" (nest (site soil)))))
            "a miss in a checked literature file fails: it was transcribed for atlas taxa, so it is a typo")

(check-equal? (errors-of (replace-file BASE "cane-2007.rktd"
                                       '(trait-assertions (source cane-2007) (status checked)
                                         (species "Osmia nonexistens" (status draft) (nest (site soil))))))
              '()
              "…but a draft clause's miss does not")

(define two-errors
  (errors-of (replace-file BASE "cane-2007.rktd"
                           '(trait-assertions (source cane-2007) (status checked)
                             (species "Osmia integra" (nest (site gravel)))
                             (species "Osmia kenoyeri" (nest (sex hermaphrodite) (site soil)))))))
(check-equal? (length two-errors) 2 "every error in a checked file is named in one run")

(fails-with #rx"cannot be read"
            (append BASE (list (cons "broken.rktd" "(trait-assertions (source broken) (status draft)")))
            "a file read cannot parse has no readable status, so it never passes as a draft")

(fails-with #rx"names source cane-2007, so the file must be cane-2007.rktd"
            (append BASE (list (cons "cane.rktd" CANE)))
            "the file name is the source key, so two files cannot name one source")

(fails-with #rx"opens with \\(source key\\) then \\(status draft\\|checked\\)"
            (append BASE (list (cons "x.rktd" '(trait-assertions (source x)))))
            "a file states its status")

(fails-with #rx"atlas's own file asserts about taxa, not groups"
            (replace-file BASE "beeatlas.rktd"
                          '(trait-assertions (source beeatlas) (status checked)
                            (group "G" (nesting cleptoparasitic))))
            "the atlas's assertions feed the edges and the sentence, which need a rank")

(fails-with #rx"does not define"
            (replace-file BASE "michener-2007.rktd"
                          '(trait-assertions (source michener-2007) (status checked)
                            (group "Group 9" (nest (material leaf)))))
            "a group is asserted about only where its source defines it")

(fails-with #rx"corrections live in the atlas's file"
            (replace-file BASE "michener-2007.rktd"
                          '(trait-assertions (source michener-2007) (status checked)
                            (correct (source cane-2007) (species "Osmia integra") (trait nest)
                                     (overruled (site soil)) (retract) (reason "r"))))
            "a correction is the atlas's judgement, so only the atlas's file holds one")

(fails-with #rx"takes two months 1-12"
            (replace-file BASE "cane-2007.rktd"
                          '(trait-assertions (source cane-2007) (status checked)
                            (genus "Osmia" (flight-season (generation 7 13)))))
            "a month is 1 to 12")
(check-equal? (errors-of (replace-file BASE "cane-2007.rktd"
                                       '(trait-assertions (source cane-2007) (status checked)
                                         (genus "Osmia" (flight-season (generation 11 2))))))
              '()
              "a season may run across the new year")

;; A mistyped clause-level status must not publish the clause as checked.
(fails-with #rx"status is draft or checked"
            (replace-file BASE "cane-2007.rktd"
                          '(trait-assertions (source cane-2007) (status checked)
                            (species "Osmia integra" (status drfat) (nest (site soil)))))
            "a clause's (status drfat) is an error, not silence")

(fails-with #rx"every atlas name in one"
            (replace-file BASE "michener-2007.rktd"
                          '(trait-assertions (source michener-2007) (status checked)
                            (species "Megachile x" (atlas-name "Megachile perihirta")
                              (atlas-name "Megachile montivaga") (nest (material leaf)))))
            "a second atlas-name is refused, not ignored")

(define (atlas-with . corrections)
  (replace-file BASE "beeatlas.rktd"
                `(trait-assertions (source beeatlas) (status checked) ,@corrections)))

(fails-with #rx"unknown part locater"
            (atlas-with '(correct (source cane-2007) (species "Osmia integra") (trait nest)
                                  (locater "Table 1") (overruled (site soil) (material leaf))
                                  (retract) (reason "r")))
            "a misspelled matching field is refused, not ignored")
(fails-with #rx"name exactly one target"
            (atlas-with '(correct (source cane-2007) (species "Osmia integra") (genus "Osmia")
                                  (trait nest) (overruled (site soil) (material leaf))
                                  (retract) (reason "r")))
            "a correction names one target")
(fails-with #rx"nest: expected a field \\(name value\\)"
            (atlas-with '(correct (source cane-2007) (species "Osmia integra") (trait nest)
                                  (cited) (overruled (site soil) (material leaf))
                                  (retract) (reason "r")))
            "a malformed matching field is a parse error")
(check-equal? (errors-of (atlas-with '(correct (status draft) (source cane-2007) (species "Osmia integra")
                                               (trait nest) (cited) (overruled (site soil)) (retract) (reason "r"))))
              '()
              "…which in a draft correction is reported, not raised")
(fails-with #rx"both correct cane-2007#1.1"
            (atlas-with '(correct (source cane-2007) (species "Osmia integra") (trait nest)
                                  (locator "Table 1") (overruled (site soil) (material leaf))
                                  (retract) (reason "r"))
                        '(correct (source cane-2007) (species "Osmia integra") (trait nest)
                                  (overruled (site soil) (material leaf))
                                  (replace (site wood)) (reason "r")))
            "two corrections of one assertion: neither wins silently")
(check-true (for/or ([r (in-list (third (derive (atlas-with '(correct (status draft) (source cane-2007)
                                                                      (species "Osmia integra") (trait nest)
                                                                      (overruled (site soil) (material leaf))
                                                                      (retract) (reason "r"))))))])
              (regexp-match? #rx"beeatlas#1: is a draft; not applied" r))
            "a draft correction is reported")

;; A draft's names are joined for the report, so a typo shows before the file is checked.
(check-true (for/or ([r (in-list (third (derive (replace-file BASE "draft-2020.rktd"
                                                             '(trait-assertions (source draft-2020) (status draft)
                                                               (species "Osmia intgera" (nesting cleptoparasitic)))))))])
              (regexp-match? #rx"draft-2020#1.1: species \"Osmia intgera\" is not in the atlas's taxonomy \\(draft\\)" r))
            "a draft's misspelled name is reported")

(fails-with #rx"no glossary entry for qualifier maybe"
            (replace-file BASE "cane-2007.rktd"
                          '(trait-assertions (source cane-2007) (status checked)
                            (genus "Osmia" (nest (material (mud maybe))))))
            "a per-value qualifier comes from the glossary")

(fails-with #rx"matches 2 assertions"
            (replace-file
             (replace-file BASE "cane-2007.rktd"
                           '(trait-assertions (source cane-2007) (status checked)
                             (species "Osmia integra"
                               (nest (site soil) (note "one observer"))
                               (nest (site soil) (note "another")))))
             "beeatlas.rktd"
             '(trait-assertions (source beeatlas) (status checked)
               (correct (source cane-2007) (species "Osmia integra") (trait nest)
                        (overruled (site soil)) (retract) (reason "r"))))
            "a correction must pick out one assertion")

;; A correction is matched by its overruled value too, so two reports that share a
;; citation can each be corrected.
(define retracted
  (fourth
   (derive (replace-file BASE "beeatlas.rktd"
                         '(trait-assertions (source beeatlas) (status checked)
                           (correct (source cane-2007) (species "Osmia integra") (trait nest)
                                    (locator "Table 1") (overruled (site soil) (material leaf))
                                    (retract) (reason "A misreading.")))))))
(define ret (findf (lambda (h) (eq? 'cane-2007#1.1 (tassertion-id (held-assertion h)))) retracted))
(check-equal? (held-correction ret) '(retract "A misreading."))
(check-equal? (hash-ref (held->jsexpr ret) 'value) 'null "a retracted assertion publishes no value")

(define drifted
  (third
   (derive (replace-file BASE "beeatlas.rktd"
                         '(trait-assertions (source beeatlas) (status checked)
                           (correct (source cane-2007) (species "Osmia integra") (trait nest)
                                    (overruled (site wood)) (retract) (reason "r")))))))
(check-true (for/or ([r (in-list drifted)]) (regexp-match? #rx"beeatlas#1: the assertion it names no longer has the overruled value" r))
            "a correction whose target changed is reported, not raised: the source file moved on")

(define on-draft
  (third
   (derive (replace-file BASE "beeatlas.rktd"
                         '(trait-assertions (source beeatlas) (status checked)
                           (correct (source draft-2020) (species "Nomada bella") (trait nesting)
                                    (overruled cleptoparasitic) (retract) (reason "r")))))))
(check-true (for/or ([r (in-list on-draft)]) (regexp-match? #rx"beeatlas#1: targets draft-2020#2.1, which is a draft" r)))

;; --- The glossary ----------------------------------------------------------------

(check-exn #rx"reserved word" (lambda () (parse-glossary '(glossary (trait region scalar)))))
(check-exn #rx"unknown kind" (lambda () (parse-glossary '(glossary (trait t list)))))
(check-exn #rx"expected \\(region-name" (lambda () (parse-glossary '(glossary (region (pnw near "x"))))))
(check-exn #rx"defined twice" (lambda () (parse-glossary '(glossary (trait t scalar (a "x") (a "y"))))))
(check-exn #rx"region pnw is defined twice"
           (lambda () (parse-glossary '(glossary (region (pnw overlapping "x")) (region (pnw within "y"))))))
(check-exn #rx"qualifier q is defined twice"
           (lambda () (parse-glossary '(glossary (qualifier (q "x")) (qualifier (q "y"))))))
