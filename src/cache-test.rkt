#lang racket/base

;; Unit tests for the cache decision core (cache.rkt, st-yg7.1): the pure
;; `decide' over constructed snapshots and entries, then the IO round trip —
;; store, hit, change an input, lose an output — over a tiny synthetic graph
;; with real files in a scratch directory.

(require rackunit
         racket/file
         "model.rkt"
         "cache.rkt"
         "dir-hash-store.rkt")

;; --- decide: the pure core ---------------------------------------------------

(define snap-a (snapshot "r1" (hash 'x "hx" 'y "hy")))
;; an entry as read-cache-entry returns it (input-hashes is a sorted alist)
(define (entry #:recipe [r "r1"] #:inputs [ins '((x . "hx") (y . "hy"))]
               #:out-hashes [outs '()])
  (hash 'version 3 'recipe-hash r 'input-hashes ins 'outputs '()
        'output-hashes outs))

(define (reason d) (decision-reason d))

(check-equal? (decide snap-a (entry) '())
              (decision 'skip 'cached '())
              "same recipe, same inputs, outputs present -> cached")
(check-equal? (decide snap-a #f '())
              (decision 'run 'no-cache-entry '())
              "no usable entry -> run")
(check-equal? (decide snap-a (entry #:recipe "r0") '())
              (decision 'run 'recipe-changed '())
              "the command itself changed -> run")
;; task code (st-top): a changed script file is its own reason, 'code-changed,
;; with the file named; an entry from before the code layer reads as empty.
(check-equal? (decide (snapshot "r1" (hash 'x "hx" 'y "hy") (hash "s.py" "c2"))
                      (entry) '())
              (decision 'run 'code-changed '("s.py"))
              "a changed code file is named")
(check-equal? (reason (decide (snapshot "r1" (hash 'x "OLD" 'y "hy") (hash "s.py" "c2"))
                              (entry) '()))
              'code-changed
              "a code change outranks a data-input change as the reason")
(check-equal? (decide (snapshot "r9" (hash 'x "hx" 'y "hy") (hash "s.py" "c2"))
                      (entry) '())
              (decision 'run 'code-changed '("s.py"))
              "command + code changed together: the file is still named")
(check-equal? (decide snap-a (entry #:inputs '((x . "OLD") (y . "hy"))) '())
              (decision 'run 'input-changed '(x))
              "a changed input is named")
(check-equal? (decide snap-a (entry #:inputs '((x . "hx"))) '())
              (decision 'run 'input-changed '(y))
              "an input the entry never saw counts as changed")
(check-equal? (decide snap-a (entry #:inputs '((x . "OLD") (y . "hy") (z . "hz"))) '())
              (decision 'run 'input-changed '(x z))
              "changed + removed inputs, in stable sorted order")
(check-equal? (decide snap-a (entry) '("out.db"))
              (decision 'run 'output-missing '("out.db"))
              "unchanged inputs but a recorded output is gone -> run")
(check-equal? (reason (decide snap-a (entry #:inputs '((x . "OLD") (y . "hy"))) '("out.db")))
              'input-changed
              "content change outranks missing output as the reason")

;; stale db-relation outputs (st-84u): unchanged inputs, but a recorded db-relation
;; output no longer matches the current DuckDB -> rerun, not skip.
(check-equal? (decide snap-a (entry) '() (lambda () '(rel)))
              (decision 'run 'output-stale '(rel))
              "a stale db-relation output forces a rerun")
(check-equal? (reason (decide snap-a (entry) '("out.db") (lambda () '(rel))))
              'output-missing
              "a missing file output outranks a stale relation")
(check-equal? (reason (decide snap-a (entry #:inputs '((x . "OLD") (y . "hy"))) '() (lambda () '(rel))))
              'input-changed
              "a content change still outranks a stale relation")
;; the stale question is the one that costs IO, and a task already bound to run
;; has no use for its answer (st-3jv): it is asked only when nothing else decided
(let ([asked 0])
  (define (stale) (set! asked (add1 asked)) '(rel))
  (decide snap-a (entry #:inputs '((x . "OLD") (y . "hy"))) '() stale)
  (decide snap-a (entry) '("out.db") stale)
  (decide snap-a #f '() stale)
  (check-equal? asked 0 "a content change or a missing output decides without asking")
  (decide snap-a (entry) '() stale)
  (check-equal? asked 1 "only a task that would otherwise skip asks"))

;; artifact-key-parts (ADR 0016): a db-relation the project declares KEYED has its
;; keys as parts, in place of its columns; one it does not, its columns.
(let ()
  (define keyed '(("2026-10-05" . "h1:2") ("2026-10-06" . "h2:1")))
  (define columns '(("s.ev.*" . "3") ("s.ev.v" . "c:3")))
  (define env (make-build-env (lambda (a _d) #f) "/nowhere" "/nowhere/cache"
                              #:resolve-relation-columns (lambda (a) columns)
                              #:resolve-store-keys (lambda (a) (and (eq? a 'by-day) keyed))))
  (check-equal? (artifact-key-parts 'by-day 'db-relation env) keyed
                "a keyed relation's per-part layer is its per-key map")
  (check-equal? (artifact-key-parts 'plain 'db-relation env) columns
                "an unkeyed relation keeps its per-column observation"))

;; stale-relation-outputs: which db-relation outputs no longer match the DuckDB.
(let* ([dummy (build-path "/tmp/cache-test-x")]
       [g (build-graph (list (make-task 'load 'transform #:outputs '(rel)))
                       (list (make-artifact 'rel 'db-relation)))]
       [env-now (make-build-env (lambda (_a _d) #f) dummy dummy
                                #:resolve-relation (lambda (a) (and (eq? a 'rel) "NOW")))]
       [env-gone (make-build-env (lambda (_a _d) #f) dummy dummy
                                 #:resolve-relation (lambda (_a) #f))]
       [env-none (make-build-env (lambda (_a _d) #f) dummy dummy)])
  (check-equal? (stale-relation-outputs g 'load env-now (entry #:out-hashes '((rel . "NOW")))) '()
                "current digest matches recorded -> not stale")
  (check-equal? (stale-relation-outputs g 'load env-now (entry #:out-hashes '((rel . "OLD")))) '(rel)
                "current digest differs (db mutated/swapped) -> stale")
  (check-equal? (stale-relation-outputs g 'load env-now (entry #:out-hashes '())) '(rel)
                "no recorded digest -> stale")
  (check-equal? (stale-relation-outputs g 'load env-gone (entry #:out-hashes '((rel . "NOW")))) '(rel)
                "table gone from the current db -> stale")
  (check-equal? (stale-relation-outputs g 'load env-none (entry #:out-hashes '((rel . "OLD")))) '()
                "no relation resolver -> nothing to check")
  (check-equal? (stale-relation-outputs g 'load env-now #f) '()
                "no cache entry -> nothing to check"))

;; --- compare-outputs: the pure cutoff question (st-8ig) -----------------------

(check-false (compare-outputs #f '((out . "h1")))
             "no prior entry — no basis to compare")
(check-false (compare-outputs (entry #:out-hashes '((out . "h1"))) '())
             "nothing hashable this run — no basis to compare")
(check-equal? (compare-outputs (entry #:out-hashes '((out . "h1"))) '((out . "h1")))
              (output-delta 'identical '(out))
              "rebuilt to identical content — the cutoff signal, outputs named")
(check-equal? (compare-outputs (entry #:out-hashes '((out . "h1"))) '((out . "h2")))
              (output-delta 'changed '(out))
              "a changed output is named")
(check-equal? (compare-outputs (entry #:out-hashes '((a . "h1"))) '((b . "h1")))
              (output-delta 'changed '(a b))
              "outputs present on only one side count as changed")

;; --- the IO round trip over a synthetic graph --------------------------------

(define tmp (make-temporary-file "stelis-cache-test-~a" 'directory))
(define cache-dir (build-path tmp "cache"))
(define raw-path  (build-path tmp "raw.csv"))
(define out-path  (build-path tmp "out.db"))
(define (resolve a)
  (case a [(raw) raw-path] [(out) out-path] [else #f]))
(define env (make-build-env (lambda (a _export-dir) (resolve a)) tmp cache-dir))

(define (graph-with-invoke invoke)
  (build-graph
   (list (make-task 'ingest      'boundary  #:outputs '(raw))
         (make-task 'xform       'transform #:inputs '(raw) #:outputs '(out)
                    #:invoke invoke)
         (make-task 'needs-token 'transform #:inputs '(raw token) #:outputs '(out2)))
   (list (make-artifact 'raw 'file) (make-artifact 'out 'file)
         (make-artifact 'out2 'file) (make-artifact 'token 'token #:provenance 'upstream))))
(define g (graph-with-invoke "v1"))

(display-to-file "a,b\n1,2\n" raw-path)
(display-to-file "db-bytes" out-path)

(check-equal? (task-decision g 'ingest env)
              (decision 'run 'boundary '())
              "boundary tasks are never content-skipped")
(check-equal? (task-decision g 'needs-token env)
              (decision 'run 'inputs-unresolvable '(token))
              "an unresolvable input is named")
(check-equal? (task-decision g 'xform env)
              (decision 'run 'no-cache-entry '())
              "first sight of a task -> run")

;; store, then ask again: a hit, through both the decision and boolean APIs
(define snap-1 (input-snapshot g 'xform resolve))
(check-pred snapshot? snap-1 "xform's inputs all resolve to files")
(cache-store! cache-dir 'xform snap-1 (list out-path) (output-snapshot g 'xform env))
(check-equal? (task-decision g 'xform env)
              (decision 'skip 'cached '())
              "stored + unchanged + outputs present -> cached")
(check-true (cache-hit? cache-dir 'xform snap-1 (list out-path))
            "cache-hit? agrees with the decision verdict")

;; --- output snapshots: what cutoff may hash (st-8ig) --------------------------

(check-equal? (map car (output-snapshot g 'xform env)) '(out)
              "a derived, resolvable, existing output is hashed")
(check-equal? (output-snapshot g 'needs-token env) '()
              "an unresolvable output has nothing to hash")
(define g-auth
  (build-graph
   (list (make-task 'xform 'transform #:inputs '(raw) #:outputs '(out)))
   (list (make-artifact 'raw 'file #:provenance 'upstream)
         (make-artifact 'out 'file #:provenance 'authoritative))))
(check-equal? (output-snapshot g-auth 'xform env) '()
              "an authoritative output is never cutoff-eligible")

;; the stored entry vs a fresh snapshot of unchanged outputs: the cutoff signal
(check-equal? (compare-outputs (read-cache-entry cache-dir 'xform)
                               (output-snapshot g 'xform env))
              (output-delta 'identical '(out))
              "rebuilt-to-identical reads back through the store as identical")

;; change the input's content -> the changed input is named
(display-to-file "a,b\n9,9\n" raw-path #:exists 'replace)
(check-equal? (task-decision g 'xform env)
              (decision 'run 'input-changed '(raw))
              "a content change to raw is attributed to raw")

;; restore the input, lose the output
(display-to-file "a,b\n1,2\n" raw-path #:exists 'replace)
(delete-file out-path)
(check-equal? (task-decision g 'xform env)
              (decision 'run 'output-missing (list (path->string out-path)))
              "inputs unchanged but the output is gone (named as a string: the detail is written to the history, st-abp)")
(display-to-file "db-bytes" out-path)

;; --- an output MUTATED on disk, not lost (st-zh2) -----------------------------
;; The gap 'output-missing left open: the file is still there, so existence says
;; nothing, but it is no longer what this task wrote. Somebody outside the graph
;; rewrote it — the shape beeatlas hit when one step overwrote a sibling's output
;; in place and the sibling went on reporting 'cached (beeatlas-hyq).
(check-equal? (task-decision g 'xform env)
              (decision 'skip 'cached '())
              "baseline: the restored output matches, so this is a clean skip")
(display-to-file "TAMPERED" out-path #:exists 'replace)
(check-equal? (task-decision g 'xform env)
              (decision 'run 'output-stale '(out))
              "the output still EXISTS but is not ours -> rerun, naming it")
(check-equal? (stale-disk-outputs g 'xform env (read-cache-entry cache-dir 'xform))
              '(out)
              "stale-disk-outputs names the mutated output")
;; content, not mtime: rewriting the same bytes is not a change.
(display-to-file "db-bytes" out-path #:exists 'replace)
(file-or-directory-modify-seconds out-path (+ 4242 (file-or-directory-modify-seconds out-path)))
(check-equal? (task-decision g 'xform env)
              (decision 'skip 'cached '())
              "same bytes at a newer mtime is still a skip")
;; a content change to the INPUT outranks it: the sharper report is the cause,
;; not the symptom downstream.
(display-to-file "a,b\n9,9\n" raw-path #:exists 'replace)
(display-to-file "TAMPERED" out-path #:exists 'replace)
(check-equal? (task-decision g 'xform env)
              (decision 'run 'input-changed '(raw))
              "a changed input still outranks a mutated output as the reason")
(display-to-file "a,b\n1,2\n" raw-path #:exists 'replace)
(display-to-file "db-bytes" out-path #:exists 'replace)

;; the same for a 'dir output, whose digest is the roll-up of its per-file hashes —
;; so a single edited file inside a 1,600-file tree moves it.
;; Run twice: reading every file, and reusing stored hashes (st-mxr.10) from a clock
;; an hour ahead, so that every entry is old enough to reuse. The short sleeps stand
;; for the margin that clock skips: a later write must get a later time.
(define (an-hour-ahead)
  (+ (* (floor (inexact->exact (current-inexact-milliseconds))) 1000000) 3600000000000))
(for ([store (in-list (list #f
                            (make-dir-hash-store (build-path tmp "dir-hashes")
                                                 #:reuse? #t #:clock an-hour-ahead
                                                 #:boot-id "boot-1")))])
  (define (put! file content)
    (sleep 0.05)
    (display-to-file content file #:exists 'replace))
(let* ([dir-out (build-path tmp (if store "pages-reused" "pages"))]
       [g-d (build-graph
             (list (make-task 'render 'transform #:inputs '(raw) #:outputs '(pages)))
             (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'pages 'dir)))]
       [env-d (make-build-env (lambda (a _d)
                                (case a [(raw) raw-path] [(pages) dir-out] [else #f]))
                              tmp cache-dir #:dir-hash-store store)])
  (make-directory dir-out)
  (display-to-file "one" (build-path dir-out "a.json"))
  (display-to-file "two" (build-path dir-out "b.json"))
  (cache-store! cache-dir 'render (input-snapshot g-d 'render (lambda (a) (and (eq? a 'raw) raw-path)))
                (list dir-out) (output-snapshot g-d 'render env-d))
  (check-equal? (task-decision g-d 'render env-d) (decision 'skip 'cached '())
                "an untouched dir output is a clean skip")
  (when store
    (check-true (positive? (dir-hash-store-reused store)) "the clean skip reused hashes"))
  (put! (build-path dir-out "b.json") "owt")
  (check-equal? (task-decision g-d 'render env-d)
                (decision 'run 'output-stale '(pages))
                "one file edited to the same size makes the dir output stale")
  (put! (build-path dir-out "b.json") "two, edited")
  (check-equal? (task-decision g-d 'render env-d)
                (decision 'run 'output-stale '(pages))
                "one edited file inside the tree makes the dir output stale")
  (put! (build-path dir-out "b.json") "two")
  (put! (build-path dir-out "c.json") "three")
  (check-equal? (task-decision g-d 'render env-d)
                (decision 'run 'output-stale '(pages))
                "a STRAY file nobody declared also moves it — the dir is the artifact")
  (delete-file (build-path dir-out "c.json"))
  (delete-file (build-path dir-out "a.json"))
  (check-equal? (task-decision g-d 'render env-d)
                (decision 'run 'output-stale '(pages))
                "and so does a deleted one")))

;; an AUTHORITATIVE output is exempt: it is never recorded (cutoff doesn't apply to
;; forward-only state), so comparing it to a recorded digest would rerun forever.
;; Its bytes differing from anything we stored is the normal case, not a defect.
(let* ([auth-out (build-path tmp "auth.db")]
       [g-a (build-graph
             (list (make-task 'writes 'transform #:inputs '(raw) #:outputs '(authout)))
             (list (make-artifact 'raw 'file #:provenance 'upstream)
                   (make-artifact 'authout 'file #:provenance 'authoritative)))]
       [env-a (make-build-env (lambda (a _d)
                                (case a [(raw) raw-path] [(authout) auth-out] [else #f]))
                              tmp cache-dir)])
  (display-to-file "forward-only state" auth-out)
  (cache-store! cache-dir 'writes (input-snapshot g-a 'writes (lambda (a) (and (eq? a 'raw) raw-path)))
                (list auth-out) (output-snapshot g-a 'writes env-a))
  (display-to-file "moved on, as authoritative state does" auth-out #:exists 'replace)
  (check-equal? (stale-disk-outputs g-a 'writes env-a (read-cache-entry cache-dir 'writes))
                '()
                "an authoritative output that moved is not 'stale'")
  (check-equal? (task-decision g-a 'writes env-a)
                (decision 'skip 'cached '())
                "...and does not force a rerun"))

;; a different recipe against the same stored entry
(check-equal? (task-decision (graph-with-invoke "v2") 'xform env)
              (decision 'run 'recipe-changed '())
              "editing the recipe invalidates the entry")

;; --- task code in the input address (st-top) ----------------------------------
;; A recipe's named script is hashed like an input: store, edit the script ->
;; rerun with the file named; delete it -> conservative (not addressable, named).
(define script-path (build-path tmp "script.py"))
(define script-str (path->string script-path))
(display-to-file "print('v1')" script-path)
(define gc
  (build-graph
   (list (make-task 'codegen 'transform #:inputs '(raw) #:outputs '(out)
                    #:invoke (recipe 'uv '("-c" "run()") (list script-str))))
   (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'out 'file))))
(define snap-c (input-snapshot gc 'codegen resolve))
(check-pred snapshot? snap-c "a present script file resolves like any input")
(cache-store! cache-dir 'codegen snap-c (list out-path)
              (output-snapshot gc 'codegen env))
(check-equal? (task-decision gc 'codegen env)
              (decision 'skip 'cached '())
              "unchanged code + unchanged inputs -> cached")
(display-to-file "print('v2')" script-path #:exists 'replace)
(check-equal? (task-decision gc 'codegen env)
              (decision 'run 'code-changed (list script-str))
              "editing the script invalidates the cache, the file named (st-top)")
(delete-file script-path)
(check-equal? (task-decision gc 'codegen env)
              (decision 'run 'inputs-unresolvable (list script-str))
              "a missing script is conservative: not addressable, named")
(display-to-file "print('v2')" script-path)

;; a DIRECTORY code entry (st-0ql: dbt's models/) expands per-file, so the
;; decision names the exact file inside — edited, added, or removed.
(define code-dir (build-path tmp "models"))
(make-directory code-dir)
(display-to-file "select 1" (build-path code-dir "a.sql"))
(display-to-file "select 2" (build-path code-dir "b.sql"))
(define (dirfile name) (path->string (build-path code-dir name)))
(define gdc
  (build-graph
   (list (make-task 'dbtish 'transform #:inputs '(raw) #:outputs '(out)
                    #:invoke (recipe 'dbt '("build")
                                     (list (path->string code-dir)))))
   (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'out 'file))))
(define snap-d (input-snapshot gdc 'dbtish resolve))
(check-pred snapshot? snap-d "a directory code entry resolves")
(check-equal? (sort (hash-keys (snapshot-code-hashes snap-d)) string<?)
              (list (dirfile "a.sql") (dirfile "b.sql"))
              "the directory expands to one entry per file inside")
(cache-store! cache-dir 'dbtish snap-d (list out-path)
              (output-snapshot gdc 'dbtish env))
(check-equal? (task-decision gdc 'dbtish env)
              (decision 'skip 'cached '())
              "unchanged tree -> cached")
(display-to-file "select 22" (build-path code-dir "b.sql") #:exists 'replace)
(check-equal? (task-decision gdc 'dbtish env)
              (decision 'run 'code-changed (list (dirfile "b.sql")))
              "an edited file inside the tree is named exactly")
(display-to-file "select 22" (build-path code-dir "b.sql") #:exists 'replace)
(display-to-file "select 3" (build-path code-dir "c.sql"))
(check-equal? (decision-details (task-decision gdc 'dbtish env))
              (list (dirfile "b.sql") (dirfile "c.sql"))
              "an added file surfaces as a key change, named alongside")
(delete-directory/files code-dir)
(check-equal? (task-decision gdc 'dbtish env)
              (decision 'run 'inputs-unresolvable (list (path->string code-dir)))
              "a missing code directory is conservative, named as the dir")

;; --- a declared DATA input inside a code directory is data, once (st-6w9) -----
;; dbt's seeds/ is code, but auto_synonyms.csv in it is written by another task.
;; Declared as an input, it is addressed on the data side ONLY: hashed on both, the
;; code side would win the decision, and its producer's rewrite would read as an
;; edit by hand ('code-changed) rather than an upstream change.
(define seeds-dir (build-path tmp "seeds"))
(make-directory seeds-dir)
(display-to-file "a,b\n" (build-path seeds-dir "authored.csv"))
(define produced-path (build-path seeds-dir "produced.csv"))
(display-to-file "synonym\n" produced-path)
(define (resolve-s a) (if (eq? a 'produced) produced-path (resolve a)))
(define env-s (make-build-env (lambda (a _export-dir) (resolve-s a)) tmp cache-dir))
(define gseed
  (build-graph
   (list (make-task 'remap 'transform #:inputs '(raw) #:outputs '(produced))
         (make-task 'seedish 'transform #:inputs '(raw produced) #:outputs '(out)
                    #:invoke (recipe 'dbt '("build") (list (path->string seeds-dir)))))
   (list (make-artifact 'raw 'file #:provenance 'upstream)
         (make-artifact 'produced 'file) (make-artifact 'out 'file))))
(define snap-s (input-snapshot gseed 'seedish resolve-s))
(check-equal? (hash-keys (snapshot-code-hashes snap-s))
              (list (path->string (build-path seeds-dir "authored.csv")))
              "the declared input is dropped from the code tree's expansion")
(check-true (hash-has-key? (snapshot-input-hashes snap-s) 'produced)
            "and addressed as the data input it is declared as")
(cache-store! cache-dir 'seedish snap-s (list out-path)
              (output-snapshot gseed 'seedish env-s))
(display-to-file "synonym\nfoo\n" produced-path #:exists 'replace)
(check-equal? (task-decision gseed 'seedish env-s)
              (decision 'run 'input-changed '(produced))
              "its producer's rewrite reads as an input change, not a code edit")
(delete-directory/files seeds-dir)

;; --- an OPTIONAL code entry: absence is a value (st-e4y) ----------------------
;; A code path whose absence is a legitimate steady state (Vite's .env.production,
;; unwritten here) addresses to a stable sentinel instead of #f. So the task still
;; SKIPS while the file is missing — where the required script above would rerun
;; forever — and the file appearing or disappearing is an ordinary 'code-changed
;; naming it, which is the whole point: a rotated token cannot arrive unnoticed.
(define env-file (build-path tmp ".env.production"))
(define env-str (path->string env-file))
(define gopt
  (build-graph
   (list (make-task 'bundle 'transform #:inputs '(raw) #:outputs '(out)
                    #:invoke (recipe 'node '("build")
                                     (list script-str (optional-code env-str)))))
   (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'out 'file))))
(define snap-o (input-snapshot gopt 'bundle resolve))
(check-pred snapshot? snap-o
            "an absent optional entry is still addressable — not 'inputs-unresolvable")
(check-equal? (hash-ref (snapshot-code-hashes snap-o) env-str #f)
              ABSENT-ADDRESS
              "absence addresses to the sentinel")
(cache-store! cache-dir 'bundle snap-o (list out-path) (output-snapshot gopt 'bundle env))
(check-equal? (task-decision gopt 'bundle env)
              (decision 'skip 'cached '())
              "still absent -> cached; the task is skippable, not pinned")
(display-to-file "VITE_TOKEN=rotated" env-file)
(check-equal? (task-decision gopt 'bundle env)
              (decision 'run 'code-changed (list env-str))
              "the file APPEARING is a content change, named (beeatlas ADR 0019)")
(define-values (_dec-o snap-o2) (decision+snapshot gopt 'bundle env))
(cache-store! cache-dir 'bundle snap-o2 (list out-path) (output-snapshot gopt 'bundle env))
(check-equal? (task-decision gopt 'bundle env)
              (decision 'skip 'cached '())
              "present and unchanged -> cached again")
(display-to-file "VITE_TOKEN=rotated-again" env-file #:exists 'replace)
(check-equal? (task-decision gopt 'bundle env)
              (decision 'run 'code-changed (list env-str))
              "editing it reads like any other code file")
(delete-file env-file)
(check-equal? (task-decision gopt 'bundle env)
              (decision 'run 'code-changed (list env-str))
              "and DISAPPEARING is a change too, not a suddenly-unaddressable input")

;; runtime identity (st-top): with a runtimes map on the env, the recipe hash
;; covers the RESOLVED argv, so a launch/pin change invalidates — with '()
;; details (the command moved, not the code).
(define (env-with rts)
  (make-build-env (lambda (a _d) (resolve a)) tmp cache-dir #:runtimes rts))
(define rts-314 (hash 'uv (runtime 'uv '("uv" "run" "python3.14") "uv/3.14")))
(define rts-315 (hash 'uv (runtime 'uv '("uv" "run" "python3.15") "uv/3.15")))
(define-values (dec-rt snap-rt) (decision+snapshot gc 'codegen (env-with rts-314)))
(cache-store! cache-dir 'codegen snap-rt (list out-path)
              (output-snapshot gc 'codegen (env-with rts-314)))
(check-equal? (task-decision gc 'codegen (env-with rts-314))
              (decision 'skip 'cached '())
              "same runtimes -> still a hit")
(check-equal? (task-decision gc 'codegen (env-with rts-315))
              (decision 'run 'recipe-changed '())
              "a runtime pin change invalidates like an args change")

;; resolved runtime identity (st-jkl): a runtime that declares an identity probe
;; contributes the observed interpreter version to the CODE side of the address,
;; keyed "runtime:<name>" and valued by the probe's own output (not a hash of
;; it — the ABSENT-ADDRESS argument: legible in history, cannot collide with a
;; 40-hex sha1). The pin file states intent; this pair states reality, so a
;; patch release inside the pin's range reads as 'code-changed naming the
;; runtime. Unresolvable — no resolver injected, or the probe answered #f —
;; takes the conservative missing-code arm: forced run, never a skip.
(define rts-probed
  (hash 'uv (runtime 'uv '("uv" "run" "python3.14") "uv/3.14" '("--version"))))
(define (env-probed identify)
  (make-build-env (lambda (a _d) (resolve a)) tmp cache-dir
                  #:runtimes rts-probed
                  #:resolve-runtime-identity identify))
(define snap-id (input-snapshot gc 'codegen resolve #f #f rts-probed #f #f
                                (lambda (_name) "v24.18.0")))
(check-equal? (hash-ref (snapshot-code-hashes snap-id) "runtime:uv" #f)
              "v24.18.0"
              "the probe's answer rides the code side, keyed runtime:<name>")
(define env-v0 (env-probed (lambda (_n) "v24.18.0")))
(define-values (_dec-id snap-id2) (decision+snapshot gc 'codegen env-v0))
(cache-store! cache-dir 'codegen snap-id2 (list out-path)
              (output-snapshot gc 'codegen env-v0))
(check-equal? (task-decision gc 'codegen env-v0)
              (decision 'skip 'cached '())
              "same resolved interpreter -> still a hit")
(check-equal? (task-decision gc 'codegen (env-probed (lambda (_n) "v24.18.1")))
              (decision 'run 'code-changed '("runtime:uv"))
              "a patch bump the pin file cannot see invalidates, named")
(check-equal? (task-decision gc 'codegen (env-probed (lambda (_n) #f)))
              (decision 'run 'inputs-unresolvable '("runtime:uv"))
              "probe failed -> conservative run naming the runtime, never a skip")
(check-equal? (task-decision gc 'codegen (env-probed #f))
              (decision 'run 'inputs-unresolvable '("runtime:uv"))
              "probe declared but no resolver injected -> same conservative run")
(check-equal? (hash-ref (snapshot-code-hashes
                         (input-snapshot gc 'codegen resolve #f #f rts-314 #f #f
                                         (lambda (_name) "v24.18.0")))
                        "runtime:uv" #f)
              #f
              "a runtime with no probe contributes nothing, resolver or not")

;; an old-format (v1) entry is a miss, never an error
(call-with-output-file (build-path cache-dir "xform.rktd") #:exists 'replace
  (lambda (o) (write (hash 'version 1 'input-fp "deadbeef" 'outputs '()) o)))
(check-equal? (task-decision g 'xform env)
              (decision 'run 'no-cache-entry '())
              "other-version entry reads as no entry")

;; --- a 'dir output: content-addressed as a whole tree (st-cly) ----------------
;; A task producing a directory artifact caches on the tree digest: present +
;; unchanged -> skip; a file changed anywhere inside -> run; the whole dir gone ->
;; run (output-missing sees the directory, not a file).
(define dir-out (build-path tmp "maps"))
(make-directory dir-out)
(display-to-file "svg-a" (build-path dir-out "a.svg"))
(define (dir-resolve a) (case a [(raw) raw-path] [(maps) dir-out] [else #f]))
(define dir-env (make-build-env (lambda (a _e) (dir-resolve a)) tmp cache-dir))
(define gdir
  (build-graph
   (list (make-task 'ingest 'boundary #:outputs '(raw))
         (make-task 'render 'transform #:inputs '(raw) #:outputs '(maps)
                    #:invoke "v1"))
   (list (make-artifact 'raw 'file) (make-artifact 'maps 'dir))))

(check-equal? (map car (output-snapshot gdir 'render dir-env)) '(maps)
              "a derived, resolvable, existing 'dir output is hashed")

(define snap-dir (input-snapshot gdir 'render dir-resolve))
(cache-store! cache-dir 'render snap-dir (list dir-out)
              (output-snapshot gdir 'render dir-env))
(check-equal? (task-decision gdir 'render dir-env)
              (decision 'skip 'cached '())
              "stored + dir present + inputs unchanged -> cached")

;; add a file inside the directory: the tree digest changes, cutoff would fire
(display-to-file "svg-b" (build-path dir-out "b.svg"))
(check-equal? (compare-outputs (read-cache-entry cache-dir 'render)
                               (output-snapshot gdir 'render dir-env))
              (output-delta 'changed '(maps))
              "a new file inside the dir changes its tree digest")

;; lose the whole directory: output-missing names the dir path, not a file
(delete-directory/files dir-out)
(check-equal? (task-decision gdir 'render dir-env)
              (decision 'run 'output-missing (list (path->string dir-out)))
              "a 'dir output gone entirely -> run, output-missing")

;; --- a keyed 'file store input: addressed by key digests, NOT bytes (st-2k9) --
;; The WAL regression (found live, 2026-07-17): a long-running writer keeps the
;; SQLite store's committed rows in the -wal, so the main db file's bytes freeze
;; at the last checkpoint. If the decision hashed bytes, a committed note would
;; read "inputs unchanged" forever while the per-key observation layer saw the
;; change — the two layers must read the same boundary (like 'dir: tree-digest is
;; the roll-up of tree-hashes).
(define store-path (build-path tmp "store.db"))
(define store-out  (build-path tmp "notes.json"))
(display-to-file "frozen-main-file-bytes" store-path)
(display-to-file "{}" store-out)
(define store-keys (box '(("apis mellifera" . "d1:1"))))
(define (store-resolve a)
  (case a [(store) store-path] [(notes-out) store-out] [else #f]))
(define store-env
  (make-build-env (lambda (a _e) (store-resolve a)) tmp cache-dir
                  #:resolve-store-keys
                  (lambda (a) (and (eq? a 'store) (unbox store-keys)))))
(define gstore
  (build-graph
   (list (make-task 'harvest 'transform #:inputs '(store) #:outputs '(notes-out)
                    #:invoke "v1"))
   (list (make-artifact 'store 'file #:provenance 'authoritative)
         (make-artifact 'notes-out 'file))))

(define-values (dec-s0 snap-s0) (decision+snapshot gstore 'harvest store-env))
(cache-store! cache-dir 'harvest snap-s0 (list store-out)
              (output-snapshot gstore 'harvest store-env))
(check-equal? (task-decision gstore 'harvest store-env)
              (decision 'skip 'cached '())
              "keyed store stored + unchanged -> cached")

;; the WAL shape: file bytes untouched, a committed write adds a key
(set-box! store-keys '(("apis mellifera" . "d1:1") ("bombus fervidus" . "d9:1")))
(check-equal? (task-decision gstore 'harvest store-env)
              (decision 'run 'input-changed '(store))
              "a key change with frozen file bytes IS an input change (the WAL bug)")

;; converse: bytes churn (e.g. a checkpoint rewrites the file) with keys constant
(define-values (dec-s1 snap-s1) (decision+snapshot gstore 'harvest store-env))
(cache-store! cache-dir 'harvest snap-s1 (list store-out)
              (output-snapshot gstore 'harvest store-env))
(display-to-file "checkpoint-rewrote-these-bytes" store-path #:exists 'replace)
(check-equal? (task-decision gstore 'harvest store-env)
              (decision 'skip 'cached '())
              "byte churn with unchanged keys does NOT dirty the harvest")

;; a plain file (resolve-store-keys returns #f for it) still hashes by bytes:
;; xform's raw input has no key layer, and byte edits keep being attributed (the
;; earlier sections above already pin that behavior under a #f slot; this pins it
;; under a PRESENT slot that just doesn't know the artifact)
(define plain-env
  (make-build-env (lambda (a _e) (resolve a)) tmp cache-dir
                  #:resolve-store-keys (lambda (_a) #f)))
(define-values (dec-p0 snap-p0) (decision+snapshot g 'xform plain-env))
(cache-store! cache-dir 'xform snap-p0 (list out-path)
              (output-snapshot g 'xform plain-env))
(display-to-file "a,b\n5,5\n" raw-path #:exists 'replace)
(check-equal? (task-decision g 'xform plain-env)
              (decision 'run 'input-changed '(raw))
              "a plain file under a present-but-#f key slot hashes by bytes")

;; --- 'code inputs: the reason partition + the import closure (st-whi) ---------
;; Shared helpers promoted from flattened recipe-code lists to producerless
;; 'code artifacts with `imports' edges. The task consumes only its DIRECT
;; import; the second hop must still be part of its input address (via
;; code-closure), and BOTH must report as 'code-changed naming the file —
;; while a data input keeps reporting 'input-changed. That partition is the
;; whole point: reasons are interface, layers are implementation.
(define helper-a (build-path tmp "helper_a.py"))   ; direct import
(define helper-b (build-path tmp "helper_b.py"))   ; second hop: a imports b
(display-to-file "A1" helper-a)
(display-to-file "B1" helper-b)
(define (h-resolve a)
  (case a [(raw) raw-path] [(out) out-path]
          [(helper_a.py) helper-a] [(helper_b.py) helper-b] [else #f]))
(define henv (make-build-env (lambda (a _e) (h-resolve a)) tmp cache-dir))
(define gh
  (build-graph
   (list (make-task 'expo 'transform #:inputs '(raw helper_a.py) #:outputs '(out)
                    #:invoke "v1"))
   (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'out 'file)
         (make-artifact 'helper_a.py 'code #:imports '(helper_b.py))
         (make-artifact 'helper_b.py 'code))))

(define snap-h (input-snapshot gh 'expo h-resolve))
(check-pred snapshot? snap-h "code inputs + their closure all resolve")
(check-equal? (sort (hash-keys (snapshot-code-hashes snap-h)) string<?)
              (list (path->string helper-a) (path->string helper-b))
              "the DIRECT input and its imports-edge hop both land on the code side")
(check-equal? (hash-keys (snapshot-input-hashes snap-h)) '(raw)
              "code inputs stay off the data side of the snapshot")
(cache-store! cache-dir 'expo snap-h (list out-path) (output-snapshot gh 'expo henv))
(check-equal? (task-decision gh 'expo henv)
              (decision 'skip 'cached '())
              "unchanged helpers + unchanged data -> cached")
(display-to-file "A2" helper-a #:exists 'replace)
(check-equal? (task-decision gh 'expo henv)
              (decision 'run 'code-changed (list (path->string helper-a)))
              "editing the direct helper is 'code-changed, the file named")
(display-to-file "A1" helper-a #:exists 'replace)
(display-to-file "B2" helper-b #:exists 'replace)
(check-equal? (task-decision gh 'expo henv)
              (decision 'run 'code-changed (list (path->string helper-b)))
              "editing the SECOND-HOP helper reaches the address via the imports edge")
(display-to-file "B1" helper-b #:exists 'replace)
(display-to-file "a,b\n7,7\n" raw-path #:exists 'replace)
(check-equal? (task-decision gh 'expo henv)
              (decision 'run 'input-changed '(raw))
              "a data input still reports 'input-changed — the partition holds")
(display-to-file "a,b\n1,2\n" raw-path #:exists 'replace)
;; conservative degradations: a helper file gone names its PATH; a code artifact
;; the resolver doesn't know names its ARTIFACT — both 'inputs-unresolvable.
(delete-file helper-b)
(check-equal? (task-decision gh 'expo henv)
              (decision 'run 'inputs-unresolvable (list (path->string helper-b)))
              "a missing helper file is conservative, named by path")
(display-to-file "B1" helper-b)
(define (h-resolve/no-b a) (and (not (eq? a 'helper_b.py)) (h-resolve a)))
(check-equal? (input-snapshot gh 'expo h-resolve/no-b)
              (decision 'run 'inputs-unresolvable '(helper_b.py))
              "an unresolvable code artifact is conservative, named by artifact")

;; --- gate tokens (st-ysf): addressed by the gate's recorded input address -----
;; A token hashes as a digest of its producer's cache entry (recipe + inputs +
;; code of the last PASS), so a consumer (dbt-build) skips exactly when nothing
;; upstream of the gate, and nothing about the gate itself, moved.
(define gate-in (build-path tmp "gate-in.csv"))
(define tok-out (build-path tmp "tout.db"))
(display-to-file "g1" gate-in)
(display-to-file "made" tok-out)
(define (t-resolve a) (case a [(gate-in) gate-in] [(tok-out) tok-out] [else #f]))
(define tenv (make-build-env (lambda (a _d) (t-resolve a)) tmp cache-dir))
(define (token-graph gate-invoke)
  (build-graph
   (list (make-task 'gatekeeper 'gate #:inputs '(gate-in) #:outputs '(tok)
                    #:invoke gate-invoke)
         (make-task 'consumer 'transform #:inputs '(tok) #:outputs '(tok-out)
                    #:invoke "use"))
   (list (make-artifact 'gate-in 'file #:provenance 'upstream) (make-artifact 'tok 'token)
         (make-artifact 'tok-out 'file))))
(define tg (token-graph "check-v1"))

;; before the gate ever passed here: no entry -> conservative, the token named
(check-equal? (task-decision tg 'consumer tenv)
              (decision 'run 'inputs-unresolvable '(tok))
              "a token whose gate has no entry stays unresolvable")

;; the gate passes (run-plan stores its entry on ok); the consumer becomes
;; addressable and, once stored, skips
(define gate-snap (input-snapshot tg 'gatekeeper t-resolve))
(cache-store! cache-dir 'gatekeeper gate-snap '() '())
(define consumer-snap (input-snapshot tg 'consumer t-resolve #f #f #f cache-dir))
(check-pred snapshot? consumer-snap "with a gate entry the token resolves")
(cache-store! cache-dir 'consumer consumer-snap (list tok-out)
              (output-snapshot tg 'consumer tenv))
(check-equal? (task-decision tg 'consumer tenv)
              (decision 'skip 'cached '())
              "gate unchanged -> token unchanged -> the consumer skips")

;; the gate's INPUT moves and the gate re-passes: the token flips, named as such
(display-to-file "g2" gate-in #:exists 'replace)
(cache-store! cache-dir 'gatekeeper (input-snapshot tg 'gatekeeper t-resolve) '() '())
(check-equal? (task-decision tg 'consumer tenv)
              (decision 'run 'input-changed '(tok))
              "a move upstream of the gate surfaces on the consumer AS the token")

;; the gate's own RECIPE changes (a rule/threshold edit) and re-passes: same flip
;; even though the guarded data never moved
(cache-store! cache-dir 'consumer (input-snapshot tg 'consumer t-resolve #f #f #f cache-dir)
              (list tok-out) (output-snapshot tg 'consumer tenv))
(let ([tg2 (token-graph "check-v2")])
  (cache-store! cache-dir 'gatekeeper (input-snapshot tg2 'gatekeeper t-resolve) '() '())
  (check-equal? (task-decision tg2 'consumer tenv)
                (decision 'run 'input-changed '(tok))
                "a gate rule change moves the token — a verdict about new criteria"))

;; a gate entry stored WITHOUT a snapshot (its own inputs weren't addressable)
;; cannot vouch: the token goes back to unresolvable, never a stale skip
(cache-store! cache-dir 'gatekeeper #f '() '())
(check-equal? (task-decision tg 'consumer tenv)
              (decision 'run 'inputs-unresolvable '(tok))
              "an unaddressed gate verdict propagates — it never launders")

(delete-directory/files tmp)
