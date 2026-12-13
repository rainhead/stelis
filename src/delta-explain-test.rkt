#lang racket/base

;; Integration test for the impure adapter (st-2hh): input-key-deltas must read a
;; changed keyed input's LIVE on-disk map, diff it against that input's last
;; recorded key-observation in a real .stelis history, and name the moved subset.
;; This exercises the IO seam the pure delta-test can't — tree-hashes over a real
;; directory + a real history round-trip.

(require rackunit
         racket/file
         "model.rkt"
         "cache.rkt"
         "history.rkt"
         "trace.rkt"
         "tree-digest.rkt"
         (only-in "keyed-block.rkt" keyed-block-digest)
         "delta.rkt"
         "delta-explain.rkt")

;; a tiny graph: task `mk` produces the 'dir `maps`, task `use` consumes it.
(define g
  (build-graph
   (list (make-task 'mk  'transform #:outputs '(maps))
         (make-task 'use 'transform #:inputs '(maps)))
   (list (make-artifact 'maps 'dir))))

(define root  (make-temporary-file "stelis-dx-~a" 'directory))
(define state (build-path root ".stelis"))
(define live  (build-path root "maps"))          ; the live on-disk 'dir

;; the PREVIOUS state, hashed exactly as the history recorded it — build it, take
;; its tree-hashes, then that's what we persist as `maps`' key-observation.
(make-directory live)
(display-to-file "A"  (build-path live "a.svg"))
(display-to-file "B"  (build-path live "b.svg"))
(define prev-keys (tree-hashes live))            ; (("a.svg" . h) ("b.svg" . h))

;; record one build in which `mk` produced `maps` with those per-key hashes.
(void (history-append! state 'maps g "0"
                       (list (trace-record 'mk #f #f 'ok '() #f
                                           (list (cons 'maps "dir-digest"))
                                           (list (cons 'maps prev-keys))
                                           '()))))

;; now MUTATE the live dir: a.svg unchanged, b.svg edited, c.svg added.
(display-to-file "BB" (build-path live "b.svg") #:exists 'replace)
(display-to-file "C"  (build-path live "c.svg"))

;; env resolves 'maps to the live dir (its export-dir arg is unused here).
(define env (make-build-env (lambda (a _dir) (if (eq? a 'maps) live #f))
                            root (build-path state "cache")))

;; the decision `use` would get: run, inputs changed, naming `maps`.
(define d (decision 'run 'input-changed '(maps)))

;; `use' last ran clean against the recorded map: its cache entry names that digest
;; as what it consumed, which is the delta's basis (st-6d2.2).
(cache-store! (build-path state "cache") 'use (snapshot "r" (hash 'maps "dir-digest")) '() '())
(define deltas (input-key-deltas g 'use d env state))
(check-equal? (length deltas) 1 "one changed keyed input -> one delta")
(define kd (car deltas))
(check-equal? (key-delta-artifact kd) 'maps)
(check-equal? (key-delta-to-build kd) 'pending "the live map is a pending build")
(check-equal? (key-delta-changed kd) '("b.svg") "edited file -> changed")
(check-equal? (key-delta-added kd)   '("c.svg") "new file -> added")
(check-equal? (key-delta-removed kd) '()        "nothing removed")
(check-equal? (key-delta-total kd)   3          "live map has 3 files")

;; a decision that isn't an 'input-changed run yields no deltas.
(check-equal? (input-key-deltas g 'use (decision 'skip 'cached '()) env state) '()
              "a cached skip names no changed inputs")
(check-equal? (input-key-deltas g 'use (decision 'run 'no-cache-entry '()) env state) '()
              "a non-input-changed run names none either")

;; THE BASIS IS WHAT THE TASK CONSUMED, not the input's newest map (st-6d2.2). The
;; producer runs again and records a newer map (b edited to "BB", c added — the live
;; state), but `use' failed that build, so its entry still names the first digest.
;; Its delta must still be taken from the FIRST map, or the keys that moved in
;; between would never be rebuilt.
(void (history-append! state 'maps g "1"
                       (list (trace-record 'mk #f #f 'ok '() #f
                                           (list (cons 'maps "dir-digest-2"))
                                           (list (cons 'maps (tree-hashes live)))
                                           '()))))
(let ([again (car (input-key-deltas g 'use d env state))])
  (check-equal? (key-delta-changed again) '("b.svg") "still diffed against the map `use' consumed")
  (check-equal? (key-delta-added again)   '("c.svg")))
;; once `use' has consumed the newer map, that is the basis: nothing moved since
(cache-store! (build-path state "cache") 'use (snapshot "r" (hash 'maps "dir-digest-2")) '() '())
(let ([none (car (input-key-deltas g 'use d env state))])
  (check-equal? (key-delta-count none) 0 "consumed the live map already: no keys moved"))
;; a digest no recorded map carries (pruned, or never recorded) is no basis at all
(cache-store! (build-path state "cache") 'use (snapshot "r" (hash 'maps "never-recorded")) '() '())
(check-equal? (input-key-deltas g 'use d env state) '() "no basis -> no delta -> the caller rebuilds whole")
;; and a task that never ran clean has none either
(check-equal? (input-key-deltas g 'mk d env state) '() "no cache entry -> no basis")
(cache-store! (build-path state "cache") 'use (snapshot "r" (hash 'maps "dir-digest")) '() '())

;; the decorated renderer appends the subset line to the base reason.
(define reason->string (make-reason->string g env state))
;; the renderer now takes (task decision); the input-changed path ignores the task
(define rendered (reason->string 'use d))
(check-true (regexp-match? #rx"inputs changed: maps" rendered) "keeps the base prose")
(check-true (regexp-match? #rx"maps → .*b\\.svg" rendered)     "adds the moved subset")

;; --- the db-relation path: per-COLUMN, not per-file ---------------------------
;; Same adapter, the other keyed kind: live columns come from the env's
;; resolve-relation-columns slot (not tree-hashes), and values are "digest:count"
;; strings. This pins the branch --history/--why share for db-relations.
(define g2
  (build-graph
   (list (make-task 'load 'transform #:outputs '(rel))
         (make-task 'use2 'transform #:inputs '(rel)))
   (list (make-artifact 'rel 'db-relation))))

(define state2 (build-path root ".stelis-rel"))

;; recorded per-column observation for `rel` at one build.
(define prev-cols (list (cons "col_a" "da:10") (cons "col_b" "db:5")))
(void (history-append! state2 'rel g2 "0"
                       (list (trace-record 'load #f #f 'ok '() #f
                                           (list (cons 'rel "rel-digest"))
                                           (list (cons 'rel prev-cols))
                                           '()))))

;; live columns: col_a's digest changed, col_b unchanged, col_c is new.
(define live-cols (list (cons "col_a" "dX:11") (cons "col_b" "db:5") (cons "col_c" "dc:3")))
(define env2 (make-build-env (lambda (_a _dir) #f)   ; a db-relation has no path
                             root (build-path state2 "cache")
                             #:resolve-relation-columns
                             (lambda (a) (if (eq? a 'rel) live-cols #f))))

(cache-store! (build-path state2 "cache") 'use2 (snapshot "r" (hash 'rel "rel-digest")) '() '())
(define rel-deltas (input-key-deltas g2 'use2 (decision 'run 'input-changed '(rel)) env2 state2))
(check-equal? (length rel-deltas) 1 "one changed keyed db-relation -> one delta")
(define rd (car rel-deltas))
(check-equal? (key-delta-artifact rd) 'rel)
(check-equal? (key-delta-changed rd) '("col_a") "re-digested column -> changed")
(check-equal? (key-delta-added rd)   '("col_c") "new column -> added")
(check-equal? (key-delta-removed rd) '()        "nothing removed")
(check-equal? (key-delta-total rd)   3          "3 live columns")
(check-equal? (key-delta->string rd) "2 of 3 keys: +col_c ~col_a"
              "prose names moved columns, same +/~/- grammar as 'dir")

;; --- the keyed-STORE path: a producerless 'file input (st-2k9) ----------------
;; The notes-store case: an authoritative 'file leaf with NO producer, so its
;; per-key map lives only as input-key-hashes recorded when its consumer ran (not
;; as an output). Live keys come from the env's resolve-store-keys slot. This pins
;; the full Step-2 path: input-key-hashes -> history-key-observations -> live diff.
(define g3
  (build-graph
   (list (make-task 'harvest 'transform #:inputs '(store) #:outputs '(out)))
   (list (make-artifact 'store 'file #:provenance 'authoritative)
         (make-artifact 'out 'file))))

(define state3 (build-path root ".stelis-store"))

;; the store's per-key map recorded as an INPUT-key observation (not an output) —
;; the ingestion-boundary snapshot taken when `harvest' consumed it last build.
(define prev-store (list (cons "apis mellifera" "d1:2") (cons "osmia lignaria" "d2:1")))
(void (history-append! state3 'store g3 "0"
                       (list (trace-record 'harvest #f #f 'ok '() #f
                                           (list (cons 'out "out-digest"))
                                           '()                       ; no 'dir output keys
                                           (list (cons 'store prev-store))))))

;; live store: osmia's note edited (digest moves), a new species added.
(define live-store (list (cons "apis mellifera" "d1:2")
                         (cons "bombus mixtus" "d3:1")
                         (cons "osmia lignaria" "dX:1")))
(define env3 (make-build-env (lambda (_a _dir) #f)   ; the store resolves via keys, not a path
                             root (build-path state3 "cache")
                             #:resolve-store-keys
                             (lambda (a) (if (eq? a 'store) live-store #f))))

;; a store has no producer, so no output digest to match: the consumer's entry names
;; the map's own address (how a store input is addressed), and that is matched
(cache-store! (build-path state3 "cache") 'harvest (snapshot "r" (hash 'store (keyed-block-digest prev-store))) '() '())
(define store-deltas (input-key-deltas g3 'harvest (decision 'run 'input-changed '(store)) env3 state3))
(check-equal? (length store-deltas) 1 "one changed keyed store input -> one delta")
(define sd (car store-deltas))
(check-equal? (key-delta-artifact sd) 'store)
(check-equal? (key-delta-changed sd) '("osmia lignaria") "edited species note -> changed")
(check-equal? (key-delta-added sd)   '("bombus mixtus")  "new species -> added")
(check-equal? (key-delta->string sd) "2 of 3 keys: +bombus mixtus ~osmia lignaria"
              "names the moved species, same grammar as 'dir/db-relation")

;; --- a partial run needs a delta for EVERY changed input (st-d9r) -------------
;; `day` reads two keyed 'dirs (maps, maps2) and one 'file without keys (mask).
(define g4
  (build-graph
   (list (make-task 'mk4 'transform #:outputs '(maps maps2))
         (make-task 'day 'transform #:inputs '(maps maps2 mask)))
   (list (make-artifact 'maps 'dir) (make-artifact 'maps2 'dir)
         (make-artifact 'mask 'file #:provenance 'upstream))))
(define state4 (build-path root ".stelis-d9r"))
(define live2 (build-path root "maps2"))
(make-directory live2)
(display-to-file "X" (build-path live2 "x.svg"))
(define prev2 (tree-hashes live2))
(display-to-file "M" (build-path root "mask.geojson"))
;; maps is recorded at its OLD map (prev-keys), so its live dir has moved since
(void (history-append! state4 'maps g4 "0"
                       (list (trace-record 'mk4 #f #f 'ok '() #f
                                           (list (cons 'maps "m1") (cons 'maps2 "m2"))
                                           (list (cons 'maps prev-keys) (cons 'maps2 prev2))
                                           '()))))
(display-to-file "XX" (build-path live2 "x.svg") #:exists 'replace)
(define env4 (make-build-env (lambda (a _dir)
                               (case a
                                 [(maps) live] [(maps2) live2]
                                 [(mask) (build-path root "mask.geojson")]
                                 [else #f]))
                             root (build-path state4 "cache")))
(cache-store! (build-path state4 "cache") 'day
              (snapshot "r" (hash 'maps "m1" 'maps2 "m2" 'mask "old-mask")) '() '())

;; a keyed and an unkeyed input change together: the mask touches every key -> full
(let ([d (decision 'run 'input-changed '(maps mask))])
  (check-equal? (length (input-key-deltas g4 'day d env4 state4)) 1
                "--why still names the keyed input's moved keys")
  (check-false (partial-run-deltas g4 'day d env4 state4)
               "an unkeyed input changed too -> full run"))
;; two keyed inputs change, both with a basis: still partial
(let ([pd (partial-run-deltas g4 'day (decision 'run 'input-changed '(maps maps2)) env4 state4)])
  (check-equal? (map key-delta-artifact pd) '(maps maps2) "both keyed -> partial")
  (check-equal? (key-delta-changed (cadr pd)) '("x.svg")))
;; a keyed input with no recorded basis says nothing about which keys moved -> full
(cache-store! (build-path state4 "cache") 'day
              (snapshot "r" (hash 'maps "m1" 'maps2 "never-recorded" 'mask "old-mask")) '() '())
(check-false (partial-run-deltas g4 'day (decision 'run 'input-changed '(maps maps2)) env4 state4)
             "a keyed input without a basis -> full run")
;; and one keyed input with a basis alone is partial, as before
(check-equal? (length (partial-run-deltas g4 'day (decision 'run 'input-changed '(maps)) env4 state4)) 1)

(delete-directory/files root)
