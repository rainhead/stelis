#lang racket/base

;; Tests for db-relation content-addressing (st-d5d): the DuckDB digest itself,
;; and its end-to-end effect on the cache decision (unchanged relation -> skip,
;; changed relation -> rerun). Hermetic: each test builds its own tiny .duckdb in
;; a temp dir via the duckdb CLI. If duckdb isn't on PATH the suite no-ops with a
;; note rather than failing (the mechanism is unexercisable without it).

(require "test-gate.rkt")
(require rackunit
         racket/system
         racket/port
         racket/file
         racket/string
         "model.rkt"
         "cache.rkt"
         "relation-digest.rkt"
         "written.rkt")

(define duckdb (find-executable-path "duckdb"))

(cond
  [(not duckdb)
   (skip-or-fail "relation-digest-test" "duckdb is not on PATH, so nothing was checked")]
  [else

   ;; run a setup/DDL statement against `db'; error if the CLI fails.
   (define (ddl! db sql)
     (define-values (sp out in err)
       (subprocess #f #f #f duckdb (path->string db) "-c" sql))
     (close-output-port in)
     (port->string out)
     (define e (port->string err))
     (subprocess-wait sp)
     (unless (eqv? 0 (subprocess-status sp))
       (error 'ddl "duckdb failed: ~a" e)))

   (define tmp (make-temporary-file "stelis-reldigest-~a" 'directory))
   (define db (build-path tmp "t.duckdb"))

   ;; a relation with dlt-style bookkeeping columns and a couple of rows
   (ddl! db (string-append
             "CREATE SCHEMA s;"
             "CREATE TABLE s.r (_dlt_id VARCHAR, _dlt_load_id VARCHAR, k INTEGER, v VARCHAR);"
             "INSERT INTO s.r VALUES ('a','1',1,'x'),('b','1',2,'y'),('c','1',3,'z');"))

   (define d0 (relation-digest db '("s.r")))
   (test-true "digest of a readable relation is a string" (string? d0))

   ;; --- order independence: reinsert the same rows in a different order -------
   (ddl! db "DELETE FROM s.r;")
   (ddl! db "INSERT INTO s.r VALUES ('c','1',3,'z'),('a','1',1,'x'),('b','1',2,'y');")
   (test-equal? "row order does not change the digest"
                (relation-digest db '("s.r")) d0)

   ;; --- dlt bookkeeping is excluded: change only _dlt_* -> same digest --------
   (ddl! db "UPDATE s.r SET _dlt_load_id = '2', _dlt_id = _dlt_id || '!';")
   (test-equal? "dlt bookkeeping columns are excluded from the digest"
                (relation-digest db '("s.r")) d0)

   ;; --- sensitivity: change one real value -> digest changes ------------------
   (ddl! db "UPDATE s.r SET v = 'CHANGED' WHERE k = 2;")
   (define d1 (relation-digest db '("s.r")))
   (test-true "a real value change changes the digest" (not (equal? d1 d0)))

   ;; --- per-column digests (st-7vz): attribute-level refinement --------------
   ;; a fresh table so these are independent of s.r's mutation history above.
   (ddl! db (string-append
             "CREATE TABLE s.c (_dlt_id VARCHAR, k INTEGER, v VARCHAR);"
             "INSERT INTO s.c VALUES ('a',1,'x'),('b',2,'y'),('c',3,NULL);"))
   (define c0 (relation-columns db '("s.c")))
   (test-equal? "per-column parts + a distinguished .* row-count part, sorted, dlt dropped"
                (map car c0) '("s.c.*" "s.c.k" "s.c.v"))
   (test-equal? "the .* part carries count(*) (three rows)"
                (cdr (assoc "s.c.*" c0)) "3")
   (test-equal? "non-null count rides in each column's value (v has one NULL)"
                (cdr (assoc "s.c.v" c0)) (string-append
                                          (car (string-split (cdr (assoc "s.c.v" c0)) ":"))
                                          ":2"))
   (test-equal? "a fully-populated column counts every row"
                (cadr (string-split (cdr (assoc "s.c.k" c0)) ":")) "3")

   ;; order independence: reinsert the same rows in a different order
   (ddl! db "DELETE FROM s.c;")
   (ddl! db "INSERT INTO s.c VALUES ('c',3,NULL),('a',1,'x'),('b',2,'y');")
   (test-equal? "row order does not change per-column digests"
                (relation-columns db '("s.c")) c0)

   ;; sensitivity is LOCAL: changing v leaves k's column digest untouched
   (ddl! db "UPDATE s.c SET v = 'CHANGED' WHERE k = 2;")
   (define c1 (relation-columns db '("s.c")))
   (test-equal? "an untouched column keeps its digest"
                (assoc "s.c.k" c1) (assoc "s.c.k" c0))
   (test-true "the changed column's digest moves"
              (not (equal? (assoc "s.c.v" c1) (assoc "s.c.v" c0))))

   (test-false "an unreadable relation has no per-column digests"
               (relation-columns db '("s.nope")))

   ;; --- unreadable relation -> #f (caller treats as unresolvable) -------------
   (test-false "missing table digests to #f"
               (relation-digest db '("s.nope")))
   (test-false "malformed table name digests to #f"
               (relation-digest db '("not a table")))

   ;; --- end to end: the cache decision skips an unchanged relation ------------
   ;; A one-task graph consuming a db-relation. resolve (files) never matches;
   ;; resolve-relation supplies the DuckDB digest.
   (define g
     (build-graph
      (list (make-task 'xform 'transform #:inputs '(rel) #:outputs '(out)
                       #:invoke 'recipe))
      (list (make-artifact 'rel 'db-relation #:provenance 'upstream)
            (make-artifact 'out 'file))))
   (define cache-dir (build-path tmp "cache"))
   (define out-path (build-path tmp "out"))
   (display-to-file "built" out-path #:exists 'replace)
   (define (resolve a _export) (case a [(out) out-path] [else #f]))
   (define rr (lambda (a) (case a [(rel) (relation-digest db '("s.r"))] [else #f])))
   (define env (make-build-env resolve tmp cache-dir #:resolve-relation rr))

   (define snap (input-snapshot g 'xform (lambda (a) (resolve a tmp)) rr))
   (test-true "a db-relation input yields a snapshot, not unresolvable"
              (snapshot? snap))

   ;; store the current state, then a fresh decision must be a skip
   (cache-store! cache-dir 'xform snap (list out-path) (output-snapshot g 'xform env))
   (define-values (dec _s) (decision+snapshot g 'xform env))
   (test-eq? "unchanged relation -> cache skip" (decision-verdict dec) 'skip)

   ;; mutate the relation; the next decision must be a rerun naming the input
   (ddl! db "UPDATE s.r SET v = 'again' WHERE k = 1;")
   (define-values (dec2 _s2) (decision+snapshot g 'xform env))
   (test-eq? "changed relation -> rerun" (decision-verdict dec2) 'run)
   (test-equal? "rerun reason names the changed relation"
                (decision-reason dec2) 'input-changed)

   ;; --- A SQLite file (sqlite-db), as a task-written mirror is (salishsea decision 061) ---
   ;; Addressed by its rows, not its bytes: the same rows written into a fresh file, in
   ;; another order, digest the same; one changed row digests differently; no file is #f.
   (define (sqlite! file rows)
     (when (file-exists? file) (delete-file file))
     (define mem (build-path tmp "scratch.duckdb"))
     (when (file-exists? mem) (delete-file mem))
     (ddl! mem (string-append
                "ATTACH '" (path->string file) "' AS m (TYPE sqlite);"
                "CREATE TABLE m.bouts (id TEXT PRIMARY KEY, title TEXT, lon REAL);"
                "INSERT INTO m.bouts VALUES " rows ";")))
   (define sq (build-path tmp "mirror.sqlite"))
   (sqlite! sq "('b1', 'J pod', -122.5), ('b2', NULL, -123.25)")
   (define first-digest (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")))
   (test-true "a SQLite relation digests" (string? first-digest))
   (sqlite! sq "('b2', NULL, -123.25), ('b1', 'J pod', -122.5)")
   (test-equal? "the same rows in a fresh file, another order: the same digest"
                (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")) first-digest)
   (sqlite! sq "('b2', NULL, -123.25), ('b1', 'K pod', -122.5)")
   (test-false "one changed row: a different digest"
               (equal? (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")) first-digest))
   (test-equal? "its row count" (relation-row-count (sqlite-db sq "orcasound") '("orcasound.bouts")) 2)
   (test-equal? "its columns, each with a digest, and the row-count part"
                (map car (relation-columns (sqlite-db sq "orcasound") '("orcasound.bouts")))
                '("orcasound.bouts.*" "orcasound.bouts.id" "orcasound.bouts.lon" "orcasound.bouts.title"))
   (test-false "no file: unresolvable, as a missing DuckDB file is"
               (relation-digest (sqlite-db (build-path tmp "absent.sqlite") "orcasound") '("orcasound.bouts")))

   ;; --- A DuckDB file attached under an alias (duckdb-db), as salishsea's register is ---
   ;; Its tables sit in `main' and are named by the alias, as a SQLite mirror's are; the
   ;; same rows digest the same as they do in the SQLite file, so the two kinds agree.
   (define (duck! file rows)
     (when (file-exists? file) (delete-file file))
     (ddl! file (string-append
                 "CREATE TABLE bouts (id TEXT PRIMARY KEY, title TEXT, lon DOUBLE);"
                 "INSERT INTO bouts VALUES " rows ";")))
   (define dk (build-path tmp "register.duckdb"))
   (duck! dk "('b1', 'J pod', -122.5), ('b2', NULL, -123.25)")
   (define duck-digest (relation-digest (duckdb-db dk "register") '("register.bouts")))
   (test-true "an attached DuckDB relation digests" (string? duck-digest))
   (duck! dk "('b2', NULL, -123.25), ('b1', 'J pod', -122.5)")
   (test-equal? "the same rows in a fresh DuckDB file, another order: the same digest"
                (relation-digest (duckdb-db dk "register") '("register.bouts")) duck-digest)
   (test-equal? "its columns, named by the alias"
                (map car (relation-columns (duckdb-db dk "register") '("register.bouts")))
                '("register.bouts.*" "register.bouts.id" "register.bouts.lon" "register.bouts.title"))
   (test-false "no file: unresolvable"
               (relation-digest (duckdb-db (build-path tmp "absent.duckdb") "register") '("register.bouts")))

   ;; --- The batched observer (st-ml9.6) ----------------------------------------
   ;; The same answers the one-relation functions give — byte for byte, so recorded
   ;; history stays comparable — for every relation of a database at once, held until
   ;; a task writes the relation.
   (ddl! db (string-append
             "CREATE TABLE s.only_dlt (_dlt_id VARCHAR);"
             "INSERT INTO s.only_dlt VALUES ('a');"))
   (define rels
     (hash 'r '("s.r") 'c '("s.c") 'both '("s.r" "s.c") 'gone '("s.c" "s.nope")
           'dlt '("s.only_dlt") 'bad '("not a table")))
   (define-values (obs-digest obs-columns)
     (make-relation-observer (hash-keys rels) (lambda (_) db) (lambda (a) (hash-ref rels a))))
   (for ([(a tables) (in-hash rels)])
     (test-equal? (format "~a: the observer's digest is relation-digest's" a)
                  (obs-digest a) (relation-digest db tables))
     (test-equal? (format "~a: the observer's columns are relation-columns'" a)
                  (obs-columns a) (relation-columns db tables)))
   (define held (obs-digest 'r))
   (ddl! db "UPDATE s.r SET v = 'unseen' WHERE k = 1;")
   (test-equal? "a write no task made isn't seen: the answer is held"
                (obs-digest 'r) held)
   (note-written! '(c))
   (test-equal? "nor does writing another relation release it"
                (obs-digest 'r) held)
   (note-written! '(r))
   (test-equal? "once a task has written the relation, it is observed afresh"
                (obs-digest 'r) (relation-digest db '("s.r")))
   (test-false "and the answer moved" (equal? (obs-digest 'r) held))
   (test-equal? "a multi-table relation over it moves too"
                (obs-digest 'both) (relation-digest db '("s.r" "s.c")))

   (define-values (sq-digest sq-columns)
     (make-relation-observer '(bouts) (lambda (_) (sqlite-db sq "orcasound"))
                             (lambda (_) '("orcasound.bouts"))))
   (test-equal? "a SQLite relation, batched: relation-digest's digest"
                (sq-digest 'bouts) (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")))
   (test-equal? "and relation-columns' columns"
                (sq-columns 'bouts) (relation-columns (sqlite-db sq "orcasound") '("orcasound.bouts")))
   ;; A column named with a reserved word (the register's classification has `order'
   ;; and `class'): unquoted, the batch was a syntax error and every build fell back to
   ;; per-relation launches, answering the same — so only the batch itself shows it.
   (ddl! db (string-append
             "CREATE TABLE s.kw (\"order\" VARCHAR, \"class\" VARCHAR, k INTEGER);"
             "INSERT INTO s.kw VALUES ('Cetacea', 'Mammalia', 1);"))
   (test-true "the batch answers for a table whose columns are reserved words"
              (hash? (observe-tables db '("s.kw" "s.r"))))
   (test-equal? "and per relation, its columns are observed"
                (map car (relation-columns db '("s.kw")))
                '("s.kw.*" "s.kw.class" "s.kw.k" "s.kw.order"))
   (define-values (none-digest _nc)
     (make-relation-observer '(r) (lambda (_) #f) (lambda (_) '("s.r"))))
   (test-false "no database yet: no answer" (none-digest 'r))

   ;; --- A relation observed by a key (ADR 0016) -------------------------------------
   ;; Rows grouped by an expression, each group a (key -> "digest:count") part: the map a
   ;; keyed store has, so a fan-out over the relation can be rebuilt per key.
   (ddl! db (string-append
             "CREATE TABLE s.ev (id INTEGER, observed_at TIMESTAMPTZ, v VARCHAR);"
             "INSERT INTO s.ev VALUES (1, '2026-10-05 20:00:00+00', 'a'), (2, '2026-10-06 03:00:00+00', 'b'),"
             " (3, '2026-10-06 18:00:00+00', 'c');"))
   (define by-day "strftime(timezone('PST8PDT', observed_at), '%Y-%m-%d')")
   (define keys0 (relation-keys db "s.ev" by-day))
   (test-equal? "one part per key, sorted; rows 1 and 2 share a Pacific day"
                (map car keys0) '("2026-10-05" "2026-10-06"))
   (test-equal? "a part's count is its rows" (map (lambda (p) (cadr (string-split (cdr p) ":"))) keys0) '("2" "1"))
   (ddl! db "UPDATE s.ev SET v = 'z' WHERE id = 3;")
   (define keys1 (relation-keys db "s.ev" by-day))
   (test-equal? "a changed row moves its key's digest and no other's"
                (for/list ([a keys0] [b keys1]) (equal? (cdr a) (cdr b))) '(#t #f))
   (ddl! db "INSERT INTO s.ev VALUES (4, '2026-10-07 20:00:00+00', 'd');")
   (test-equal? "a new day is a new key" (map car (relation-keys db "s.ev" by-day)) '("2026-10-05" "2026-10-06" "2026-10-07"))
   (test-equal? "an empty relation has no keys" (relation-keys db "s.ev" "1 = 0 AND " ) #f)
   (ddl! db "DELETE FROM s.ev;")
   (test-equal? "no rows, no keys" (relation-keys db "s.ev" by-day) '())
   (test-false "a malformed table name is refused, not interpolated" (relation-keys db "s.ev; DROP" by-day))

   ;; --- A parquet file by a key (st-hdm) ----------------------------------------------
   ;; The same map over a file's rows, read the same way: one grouping, two sources.
   (ddl! db (string-append
             "CREATE TABLE s.occ (species VARCHAR, n INTEGER);"
             "INSERT INTO s.occ VALUES ('osmia lignaria', 1), ('osmia lignaria', 2), ('bombus mixtus', 1), (NULL, 9);"))
   (define pq (build-path tmp "it's occ.parquet"))
   (define (export! query)
     (ddl! db (format "COPY (~a) TO '~a' (FORMAT parquet);" query (string-replace (path->string pq) "'" "''"))))
   (export! "SELECT * FROM s.occ ORDER BY n")
   (define pq0 (parquet-keys pq "species"))
   (test-equal? "a file's keys are the ones the same rows have in a table"
                pq0 (relation-keys db "s.occ" "species"))
   (test-equal? "rows with no key are kept, under the empty one"
                (for/list ([p pq0]) (cons (car p) (cadr (string-split (cdr p) ":"))))
                '(("" . "1") ("bombus mixtus" . "1") ("osmia lignaria" . "2")))
   (export! "SELECT * FROM s.occ ORDER BY n DESC")
   (test-equal? "rows in another order move no key" (parquet-keys pq "species") pq0)
   (test-false "a file that is not there has no answer" (parquet-keys (build-path tmp "gone.parquet") "species"))
   (test-false "nor has a key the file does not carry" (parquet-keys pq "genus"))

   ;; --- Pending relations stay out of a batch they weren't asked about (st-3jv) ---
   ;; `c' and `kw' are about to be rewritten by a task still to run; asking about `r'
   ;; must not digest them along the way, or the answer taken now is held past the
   ;; rewrite's absence from the observer's view. Visible from outside as: a write no
   ;; task announced is SEEN on a pending relation (it was never held) and UNSEEN on
   ;; one the batch took.
   (ddl! db (string-append
             "CREATE TABLE s.p1 (k INTEGER, v VARCHAR); INSERT INTO s.p1 VALUES (1, 'a');"
             "CREATE TABLE s.p2 (k INTEGER, v VARCHAR); INSERT INTO s.p2 VALUES (1, 'a');"
             "CREATE TABLE s.held (k INTEGER, v VARCHAR); INSERT INTO s.held VALUES (1, 'a');"))
   (define prels (hash 'p1 '("s.p1") 'p2 '("s.p2") 'held '("s.held") 'r '("s.r")))
   (define pending (box '(p1 p2)))
   (define-values (pd _pc)
     (make-relation-observer (hash-keys prels) (lambda (_) db) (lambda (a) (hash-ref prels a))
                             #:pending? (lambda (a) (and (memq a (unbox pending)) #t))))
   (define held-before (pd 'held))
   (define p1-before (relation-digest db '("s.p1")))
   (ddl! db "UPDATE s.held SET v = 'z'; UPDATE s.p1 SET v = 'z';")
   (test-equal? "a relation the batch took is held across an unannounced write"
                (pd 'held) held-before)
   (test-false "a pending relation was not taken, so it is observed when asked"
               (equal? (pd 'p1) p1-before))
   ;; asking a pending relation directly brings the other pending ones along: p2 is
   ;; now held, as `held' was
   (define p2-held (relation-digest db '("s.p2")))
   (ddl! db "UPDATE s.p2 SET v = 'z';")
   (test-equal? "a pending relation asked directly batches its pending siblings"
                (pd 'p2) p2-held)
   ;; once the producer has written them (pending no more), a batch takes them again
   (set-box! pending '())
   (note-written! '(p1 p2))
   (ddl! db "UPDATE s.r SET v = 'again' WHERE k = 1;")
   (note-written! '(r))
   (void (pd 'r))
   (define p2-rebatched (relation-digest db '("s.p2")))
   (ddl! db "UPDATE s.p2 SET v = 'zz';")
   (test-equal? "no longer pending, it rode the next batch and is held across the write"
                (pd 'p2) p2-rebatched)

   ;; --- A SQLite file's observations, remembered by its bytes (st-mxr) ---------------
   ;; A fresh observer (a new process, as each build is) answers from the memo when the
   ;; file's bytes are the ones last observed, and scans again when they are not.
   (define memo (build-path tmp "memo"))
   (define (fresh-observer)
     (define-values (d _c)
       (make-relation-observer '(bouts) (lambda (_) (sqlite-db sq "orcasound"))
                               (lambda (_) '("orcasound.bouts"))))
     d)
   (sqlite! sq "('b1', 'J pod', -122.5), ('b2', NULL, -123.25)")
   (define direct (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")))
   (parameterize ([relation-memo-dir memo])
     (test-equal? "a miss: the scan's answer, the same as asking directly"
                  ((fresh-observer) 'bouts) direct)
     (define entry (build-path memo "orcasound.rktd"))
     (test-true "and the answer is remembered" (file-exists? entry))
     ;; Tamper with the remembered digest: only a hit can return the tampered value.
     (define d (call-with-input-file entry read))
     (call-with-output-file entry #:exists 'truncate
       (lambda (o) (write (list (car d) (list "orcasound.bouts" "TAMPERED" "2" (cadddr (cadr d)))) o)))
     (test-false "the same bytes, a fresh observer: answered from the memo, with no scan"
                 (equal? ((fresh-observer) 'bouts) direct))
     (sqlite! sq "('b1', 'K pod', -122.5), ('b2', NULL, -123.25)")
     (test-equal? "different bytes: the memo is passed over and the rows scanned"
                  ((fresh-observer) 'bouts)
                  (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")))
     (test-false "and the new answer replaced the old entry"
                 (equal? (car (call-with-input-file entry read)) (car d))))
   (test-equal? "with no memo directory, nothing is remembered or read"
                ((fresh-observer) 'bouts)
                (relation-digest (sqlite-db sq "orcasound") '("orcasound.bouts")))

   ;; --- An empty write-ahead log is no log (st-mxr.5) ---------------------------------
   (for ([db (list (sqlite-db sq "orcasound") (duckdb-db dk "register"))]
         [log (list (string-append (path->string sq) "-wal")
                    (string-append (path->string dk) ".wal"))])
     (define kind (attached-db-type db))
     (define (log! bytes) (call-with-output-file log #:exists 'truncate
                            (lambda (o) (write-bytes bytes o))))
     (when (file-exists? log) (delete-file log))
     (define without (attached-content-key db))
     (log! #"")
     (test-equal? (format "~a: an empty log gives the key of no log" kind)
                  (attached-content-key db) without)
     (log! #"committed rows")
     (test-false (format "~a: a log with something in it gives another key" kind)
                 (equal? (attached-content-key db) without))
     (delete-file log))

   ;; The real case: a SQLite file in write-ahead-log mode whose writer has closed has no
   ;; -wal, and DuckDB's scanner leaves an empty one behind, between the key taken before
   ;; the scan and the key taken after. Bytes 18 and 19 of a SQLite file's header are what
   ;; put it in that mode, so setting them needs no SQLite library.
   (define walled (build-path tmp "walled.sqlite"))
   (define walled-log (string-append (path->string walled) "-wal"))
   (sqlite! walled "('b1', 'J pod', -122.5)")
   (call-with-output-file walled #:exists 'update
     (lambda (o) (file-position o 18) (write-bytes (bytes 2 2) o)))
   (test-false "a closed writer leaves no log" (file-exists? walled-log))
   (define walled-memo (build-path tmp "walled-memo"))
   (define walled-entry (build-path walled-memo "orcasound.rktd"))
   (define (observe-walled!)
     (define-values (d _c)
       (make-relation-observer '(bouts) (lambda (_) (sqlite-db walled "orcasound"))
                               (lambda (_) '("orcasound.bouts"))))
     (parameterize ([relation-memo-dir walled-memo]) (d 'bouts)))
   (test-true "the first scan answers" (string? (observe-walled!)))
   (test-equal? "the scan left an empty log" (and (file-exists? walled-log) (file-size walled-log)) 0)
   (test-true "and its answer was stored all the same" (file-exists? walled-entry))

   ;; The check after the scan still holds: a `duckdb' that changes the file's bytes as it
   ;; finishes stands for a writer between the hash and the end of the scan.
   (unless (eq? 'windows (system-type))
     (define bin (build-path tmp "bin"))
     (make-directory bin)
     (define shim (build-path bin "duckdb"))
     (display-to-file (format "#!/bin/sh\n'~a' \"$@\"\nstatus=$?\nprintf x >> '~a'\nexit $status\n"
                              (path->string duckdb) (path->string walled))
                      shim)
     (file-or-directory-permissions shim #o755)
     (when (file-exists? walled-entry) (delete-file walled-entry))
     (define env (environment-variables-copy (current-environment-variables)))
     (environment-variables-set! env #"PATH" (path->bytes bin))
     (define size-before (file-size walled))
     (parameterize ([current-environment-variables env])
       (test-true "a scan the file changed under still answers" (string? (observe-walled!))))
     (test-true "the file did change" (> (file-size walled) size-before))
     (test-false "and nothing was stored" (file-exists? walled-entry)))

   ;; --- Columns only where they are wanted (st-mxr.6) ------------------------------
   ;; A relation the project records by key never has its columns read, so the batch
   ;; can leave them out. A `duckdb' that logs its arguments shows what it asked.
   (ddl! db (string-append
             "CREATE TABLE s.keyed (k INTEGER, secret_col VARCHAR); INSERT INTO s.keyed VALUES (1, 'a');"
             "CREATE TABLE s.plain (k INTEGER, seen_col VARCHAR); INSERT INTO s.plain VALUES (1, 'a');"))
   (define crels (hash 'keyed '("s.keyed") 'plain '("s.plain")))
   (define (observer relations database tables-by #:wanted? [wanted? (lambda (_) #t)])
     (make-relation-observer relations (lambda (_) database) (lambda (a) (hash-ref tables-by a))
                             #:columns-wanted? wanted?))
   (define (not-keyed a) (not (eq? a 'keyed)))
   (define-values (all-digest all-columns) (observer '(keyed plain) db crels))

   ;; run `thunk' with a logging duckdb first on PATH; its answer and the log
   (define (logged thunk)
     (define bin (make-temporary-file "bin-~a" 'directory tmp))
     (define log (build-path bin "log"))
     (display-to-file (format "#!/bin/sh\nprintf '%s\\n' \"$@\" >> '~a'\nexec '~a' \"$@\"\n"
                              (path->string log) (path->string duckdb))
                      (build-path bin "duckdb"))
     (file-or-directory-permissions (build-path bin "duckdb") #o755)
     (define env (environment-variables-copy (current-environment-variables)))
     (environment-variables-set! env #"PATH" (path->bytes bin))
     (define answer (parameterize ([current-environment-variables env]) (thunk)))
     (values answer (if (file-exists? log) (file->string log) "")))

   (unless (eq? 'windows (system-type))
     (define-values (some-digest some-columns) (observer '(keyed plain) db crels #:wanted? not-keyed))
     (define-values (answer batch-log) (logged (lambda () (some-digest 'keyed))))
     (test-equal? "unwanted columns: the digest is the default observer's" answer (all-digest 'keyed))
     (test-true "the batch digested the table" (string-contains? batch-log "'D|s.keyed|'"))
     (test-false "with no expression for its columns" (string-contains? batch-log "secret_col"))
     (test-true "while the other table's are there" (string-contains? batch-log "seen_col"))
     (define-values (_digest digest-log) (logged (lambda () (some-digest 'keyed))))
     (test-equal? "asking for the digest again launches nothing" digest-log "")
     (define-values (columns column-log) (logged (lambda () (some-columns 'keyed))))
     (test-equal? "asked for after all, the columns are the default observer's"
                  columns (all-columns 'keyed))
     (test-true "computed then" (string-contains? column-log "secret_col"))
     (define-values (_again again-log) (logged (lambda () (some-columns 'keyed))))
     (test-equal? "and held" again-log "")
     (test-equal? "a wanted relation: the same digest" (some-digest 'plain) (all-digest 'plain))
     (test-equal? "and columns" (some-columns 'plain) (all-columns 'plain))
     (ddl! db "UPDATE s.keyed SET secret_col = 'b';")
     (note-written! '(keyed))
     (test-equal? "a write releases columns computed on demand too"
                  (some-columns 'keyed) (relation-columns db '("s.keyed"))))

   ;; Two relations over one table: one wanting its columns is enough.
   (unless (eq? 'windows (system-type))
     (define shared (hash 'keyed '("s.keyed") 'also '("s.keyed")))
     (define-values (d c) (observer '(keyed also) db shared #:wanted? not-keyed))
     (define-values (_answer batch-log) (logged (lambda () (d 'keyed))))
     (test-true "a shared table's columns are in the batch" (string-contains? batch-log "secret_col"))
     (for ([a (in-list '(keyed also))])
       (define-values (columns log) (logged (lambda () (c a))))
       (test-equal? (format "~a: its columns are relation-columns'" a)
                    columns (relation-columns db '("s.keyed")))
       (test-equal? (format "~a: with no further launch" a) log "")
       (test-equal? (format "~a: and its digest is relation-digest's" a)
                    (d a) (relation-digest db '("s.keyed")))))

   ;; --- and in the memo, for an attached file of either kind -----------------------
   (sqlite! sq "('b1', 'J pod', -122.5)")
   (duck! dk "('b1', 'J pod', -122.5)")
   (for ([file (list (sqlite-db sq "orcasound") (duckdb-db dk "register"))]
         [table (list "orcasound.bouts" "register.bouts")])
     (define alias (attached-db-alias file))
     (define one (hash 'bouts (list table)))
     (define wanted-columns (relation-columns file (list table)))
     (define memo-dir (make-temporary-file "memo-~a" 'directory tmp))
     (define entry (build-path memo-dir (string-append alias ".rktd")))
     (define (held) (cdr (call-with-input-file entry read)))
     (parameterize ([relation-memo-dir memo-dir])
       (define-values (d1 _c1) (observer '(bouts) file one #:wanted? (lambda (_) #f)))
       (test-equal? (format "~a: digest without columns" alias)
                    (d1 'bouts) (relation-digest file (list table)))
       (test-equal? (format "~a: the entry leaves the columns off" alias) (length (car (held))) 3)
       ;; (b) the same bytes, columns now wanted: scanned for, not answered empty
       (define-values (_d2 c2) (observer '(bouts) file one))
       (test-equal? (format "~a: a hit without columns is a miss for them" alias)
                    (c2 'bouts) wanted-columns)
       (test-equal? (format "~a: and the entry now has them" alias) (length (car (held))) 4)
       ;; (a) an entry with columns, the shape written before, answers as it did
       (define d (call-with-input-file entry read))
       (call-with-output-file entry #:exists 'truncate
         (lambda (o) (write (list (car d) (list table "1:2" "1" '(("t.c" . "TAMPERED")))) o)))
       (define-values (_d3 c3) (observer '(bouts) file one))
       (test-equal? (format "~a: a four-part entry is a hit, columns and all" alias)
                    (c3 'bouts) (list (cons (string-append table ".*") "1") '("t.c" . "TAMPERED")))
       ;; (c) a later scan without columns (another table is new to the memo) keeps them
       (define-values (d4 _c4)
         (observer '(bouts gone) file (hash-set one 'gone (list (string-append alias ".nope")))
                   #:wanted? (lambda (_) #f)))
       (void (d4 'bouts))
       (test-equal? (format "~a: that scan rewrote the entry" alias) (length (held)) 2)
       (test-equal? (format "~a: and kept the columns it held" alias)
                    (cadddr (assoc table (held))) '(("t.c" . "TAMPERED")))))

   (delete-directory/files tmp)])
