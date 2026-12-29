#lang racket/base

;; Content-addressing for db-relation inputs (st-d5d).
;;
;; A file input is hashed by reading its bytes (cache.rkt). A db-relation input
;; has no file — it is a schema.table (or a few of them) inside the shared
;; beeatlas.duckdb. This module gives such a relation a content hash by asking
;; DuckDB for an order-independent digest of its rows, so input-addressing — and
;; therefore early cutoff (st-8ig) — reaches the pre-dbt graph, not just the file
;; edges around dbt-build.
;;
;; The digest is READ-ONLY metadata, not a transformation: it reads what a loader
;; already wrote and never changes it (Horizon 0 keeps transformations external).
;; It runs between tasks, when no loader/dbt holds the db's write lock.
;;
;; Shape (see st-d5d design):
;;   * per row: hash(to_json(row)) — DuckDB's 64-bit hash of the row's JSON (ROW-HASH
;;     below; md5_number_lower until st-0gc, ~2.5x slower on salishsea's largest
;;     relation). DuckDB does not promise hash() is stable across its versions, so an
;;     upgrade may move every digest once: every task reruns one build, the safe
;;     direction — a changed hash function can never make two different rows agree.
;;   * combined by sum(), which is order-INDEPENDENT (a+b = b+a): the digest is
;;     the same no matter what order DuckDB's (possibly parallel) scan returns
;;     rows in. sum treats the table as a MULTISET, so duplicate rows each count
;;     (bit_xor would cancel identical rows — wrong for ingested data).
;;   * dlt bookkeeping columns (_dlt_id, _dlt_load_id, ...) are EXCLUDED, so a
;;     re-ingest of identical logical content hashes identically and cutoff can
;;     fire. Exclusion is by prefix at query time (not a static EXCLUDE list,
;;     which hard-errors on a relation that happens to carry no _dlt columns).
;;   * a relation spanning several tables combines their per-table digests in
;;     sorted order — order-independent across the table set too.
;;
;; This is the row-coherent digest the cache decision consumes. Per-column
;; digests (the substrate for future attribute-level provenance) are a separate
;; slice; the single-table query is shaped so they can be added there.

(require racket/string
         racket/list
         racket/file
         racket/path
         file/sha1
         "duckdb.rkt"
         "written.rkt")

;; A column name, quoted. Names are already gated to plain identifiers, but a plain
;; identifier can still be a reserved word: the register's classification has columns
;; named `order' and `class', and unquoted they made the batched query a syntax error —
;; so every build fell back to ~four DuckDB launches per relation (the batch's whole
;; point, st-ml9.6), and those two columns went unobserved.
(define (quote-ident name) (string-append "\"" name "\""))

;; The one per-row (and per-value) hash every digest here sums: the row digest, the
;; per-column digests and the batched observation must agree byte for byte.
(define ROW-HASH "hash")

(provide relation-digest relation-columns relation-row-count
         relation-keys
         parquet-keys
         make-relation-observer
         observe-tables ; for its tests: the observer falls back silently when it fails
         attached-content-key ; for its tests: the key the memo files observations under
         relation-memo-dir
         (struct-out attached-db)
         sqlite-db
         duckdb-db)

;; A relation's database: a DuckDB file (a path, as always), or a file attached
;; read-only under `alias' (attached-db) so its tables are named "<alias>.<table>"
;; exactly as a DuckDB file's "<schema>.<table>" are. A SQLite file is attached so
;; (sqlite-db): its bytes move when its rows don't (page layout, free lists), so a mirror
;; written by a task is addressed by its rows, the same row-coherent digest as any
;; relation, never by the file (salishsea decision 061: each upstream source's mirror
;; is a SQLite file a boundary task writes, st-ml9.3). A DuckDB file is attached so too
;; (duckdb-db) when its tables are named by the file rather than by a schema in it:
;; salishsea's register, which a boundary writes beside the mirrors and replaces whole,
;; so a build reading it beside the ingest build never opens a file being written
;; (salish-vedj, st-mxr.1).
(struct attached-db (path alias type) #:transparent)
(define (sqlite-db path alias) (attached-db path alias 'sqlite))
(define (duckdb-db path alias) (attached-db path alias 'duckdb))

;; query-db : (or/c path-string attached-db) string -> (or/c string #f)
;; duckdb-query over either kind of database: an attached file is attached into a
;; transient in-memory DuckDB first. A missing file is #f, as a missing DuckDB file
;; already is.
(define (query-db db sql)
  (cond
    [(attached-db? db)
     (define file (attached-db-path db))
     (and (file-exists? file)
          (regexp-match? sql-identifier? (attached-db-alias db))
          (duckdb-query #f (string-append
                            "ATTACH '" (string-replace (if (path? file) (path->string file) file) "'" "''")
                            "' AS " (attached-db-alias db)
                            (if (eq? 'sqlite (attached-db-type db)) " (TYPE sqlite, READ_ONLY)" " (READ_ONLY)")
                            ";\n" sql)))]
    [else (duckdb-query db sql)]))

;; A qualified table name we are willing to interpolate into SQL (duckdb.rkt's
;; shared gate): the mapping in beeatlas.rkt is trusted, but a strict shape makes a
;; typo fail loudly rather than produce odd SQL.
(define qualified-name? sql-qualified-name?)

;; table-digest-subquery : string -> string
;; A scalar subquery yielding "<rows>:<sum-of-row-hashes>", stable ('0:0') for an
;; empty table (sum over no rows is NULL). starts_with(col,'_dlt_') drops dlt's
;; per-load bookkeeping. The inner SELECT projects the kept columns; to_json(x)
;; serialises each surviving row as one JSON string to hash.
(define (table-digest-subquery qualified)
  (string-append
   "(SELECT count(*)::VARCHAR || ':' || "
   "coalesce(sum(" ROW-HASH "(to_json(x)::VARCHAR))::VARCHAR, '0') "
   "FROM (SELECT COLUMNS(lambda c: NOT starts_with(c, '_dlt_')) FROM "
   qualified ") x)"))

;; relation-query : (listof string) -> string
;; The whole relation as one query: one "<table>=<digest>" row per table, sorted,
;; so the CLI output is already canonical and we can hash it directly.
(define (relation-query tables)
  (string-append
   "SELECT tbl || '=' || d FROM (\n"
   (string-join
    (for/list ([t (in-list tables)])
      (string-append "  SELECT '" t "' AS tbl, " (table-digest-subquery t) " AS d"))
    "\n  UNION ALL\n")
   "\n) ORDER BY tbl;"))

;; relation-digest : path-string (listof string) -> (or/c string #f)
;; The content hash of the logical relation made of `tables', or #f if it can't
;; be read (duckdb.rkt's #f-on-absence contract). Order-independent in rows (sum)
;; and in tables (ORDER BY tbl).
(define (relation-digest db tables)
  (and (pair? tables)
       (andmap (lambda (t) (regexp-match? qualified-name? t)) tables)
       (let ([out (query-db db (relation-query tables))])
         (and out (sha1 (open-input-string out))))))

;; --- Per-KEY digests (ADR 0016) ------------------------------------------------
;; A relation observed by a KEY the project declares: the rows grouped by a SQL
;; expression over the table's columns, each group's order-independent digest and
;; row count as ("<key>" -> "<digest>:<count>") — the per-key map a keyed STORE has
;; (cache.rkt's resolve-store-keys), so a fan-out 'dir declared store-keyed on the relation can be
;; rebuilt per key (rebuild-policy.rkt), pruned per key, and its identity checked
;; against the relation's keyset (fan-out-key.rkt). salishsea's build.occurrences by
;; Pacific day is the first: the day files, one per key, rewrote whole on every save.
;; The key expression is the project's hand copy of the consumer's own (the script
;; that writes the files groups the same way); the identity check is what catches
;; the two drifting apart. Like the per-column digests, this is an OBSERVATION, not
;; the skip signal: the row-coherent relation-digest stays the identity (st-d5d).
;; The key is `coalesce(k::VARCHAR, '')`: a NULL key is not a file name, and the
;; identity check reports the orphan rather than this failing to read.

;; relation-keys : (or/c path-string attached-db) string string
;;   -> (or/c (listof (cons string string)) #f)
;; Sorted ("<key>" -> "<digest>:<count>") pairs over `qualified' grouped by
;; `key-expr', or #f when the relation can't be read.
(define (relation-keys db qualified key-expr)
  (and (regexp-match? qualified-name? qualified)
       (let ([out (query-db db (keys-query qualified key-expr))])
         (and out (parse-tab-lines out)))))

;; parquet-keys : path-string string -> (or/c (listof (cons string string)) #f)
;; The same pairs over the rows of one parquet FILE (st-hdm): beeatlas's
;; occurrences.parquet by canonical_name, so its history says which species a build
;; changed. #f when the file is absent or can't be read. The key is an observation here
;; too: a derived file's identity stays its bytes (cache.rkt's input-hash).
(define (parquet-keys file key-expr)
  (define name (if (path? file) (path->string file) file))
  (and (file-exists? file)
       (let ([out (duckdb-query #f (keys-query (string-append "read_parquet('" (string-replace name "'" "''") "')")
                                               key-expr))])
         (and out (parse-tab-lines out)))))

;; keys-query : string string -> string — `source' is anything SQL can select from:
;; relation-keys' checked table name, or parquet-keys' read_parquet call.
(define (keys-query source key-expr)
  (string-append
   "SELECT coalesce(k::VARCHAR, '') || chr(9) || "
   "coalesce(sum(" ROW-HASH "(to_json(x)::VARCHAR))::VARCHAR, '0') || ':' || count(*)::VARCHAR
"
   "FROM (SELECT (" key-expr ") AS k, * FROM " source ") x GROUP BY k ORDER BY coalesce(k::VARCHAR, '');"))

;; Each line is "<key>\t<value>"; split on the FIRST tab (a key may carry spaces or
;; colons, never a tab). Blank lines (an empty relation) drop out -> '().
(define (parse-tab-lines out)
  (for*/list ([line (in-list (string-split out "\n"))]
              [trimmed (in-value (string-trim line #:left? #f))]
              #:unless (string=? "" trimmed)
              [tab (in-value (for/first ([c (in-string trimmed)] [i (in-naturals)]
                                         #:when (char=? c #\tab)) i))]
              #:when tab)
    (cons (substring trimmed 0 tab) (substring trimmed (add1 tab)))))

;; --- Per-column digests (st-7vz) ----------------------------------------------
;; The ATTRIBUTE-level refinement of relation-digest: each column's own
;; order-independent multiset digest plus its non-null count. Recorded as an
;; observation for downstream provenance queries ("which COLUMN changed?"); it is
;; NOT the skip signal — per-column multiset digests alone false-skip on a
;; cross-row value swap (two rows exchange a value: every column's multiset is
;; unchanged, yet the relation changed). The row-coherent `relation-digest' stays
;; the identity, exactly as st-d5d proved; this rides alongside it.
;;
;; A SEPARATE query from relation-digest — deliberately, so the proven combined
;; digest is never perturbed. Column enumeration comes from information_schema;
;; each column's value is the "<table>.<col>" part key, its content "<digest>:<count>"
;; so a change to EITHER the values or the null-count shows as a changed part.

;; relation-columns : path-string (listof string)
;;   -> (or/c (listof (cons string string)) #f)
;; Sorted ("<schema>.<table>.<column>" -> "<digest>:<count>") pairs across all
;; `tables', or #f if the relation can't be read. Order-independent (sum per
;; column, sorted part keys). Each table also contributes a distinguished
;; "<schema>.<table>.*" part whose value is its row COUNT — the metric the
;; integrity gate (st-0vz) reads across builds. "*" is not a legal column name,
;; so the row-count part never collides with a real column.
(define (relation-columns db tables)
  (and (pair? tables)
       (andmap (lambda (t) (regexp-match? qualified-name? t)) tables)
       (let loop ([ts tables] [acc '()])
         (cond
           [(null? ts) (sort acc string<? #:key car)]
           [else
            (define qualified (car ts))
            (define cols (table-columns db qualified))
            (define rows (and cols (table-rowcount db qualified)))
            (cond
              [(not cols) #f]   ; a table we couldn't read -> whole relation #f
              [(not rows) #f]   ; count(*) failed -> treat as unreadable
              [else
               (define col-out (and (pair? cols) (query-db db (columns-query qualified cols))))
               (cond
                 [(and (pair? cols) (not col-out)) #f]  ; columns unreadable
                 [else
                  (define rowpart (cons (string-append qualified ".*") rows))
                  (define colparts (if col-out (parse-column-lines col-out) '()))
                  (loop (cdr ts) (cons rowpart (append colparts acc)))])])]))))

;; table-rowcount : path-string string -> (or/c string #f)
;; A table's count(*) as a decimal string, or #f if unreadable — the integrity
;; gate's baseline metric, recorded per build alongside the per-column digests.
(define (table-rowcount db qualified)
  (define out (query-db db (string-append "SELECT count(*) FROM " qualified ";")))
  (and out (let ([s (string-trim out)])
             (and (regexp-match? #px"^[0-9]+$" s) s))))

;; relation-row-count : path-string (listof string) -> (or/c exact-nonnegative-integer #f)
;; The relation's total record count NOW (sum of count(*) over its tables), or #f
;; if any table can't be read. The integrity gate's live "current" reading, the
;; twin of the ".*" parts recorded in history — both built on table-rowcount, so
;; current and baseline are the same measurement.
(define (relation-row-count db tables)
  (and (pair? tables)
       (andmap (lambda (t) (regexp-match? qualified-name? t)) tables)
       (let ([counts (map (lambda (t) (table-rowcount db t)) tables)])
         (and (andmap values counts)
              (apply + (map string->number counts))))))

;; table-columns : path-string string -> (or/c (listof string) #f)
;; A table's provenance-eligible column names (non-dlt, safe to interpolate as a
;; bare identifier), sorted; #f when the table can't be read. information_schema
;; doesn't error on a missing table (unlike the digest query), so absence shows as
;; an EMPTY raw column list — and a real table always has ≥1 column, so empty ⇒
;; absent ⇒ #f, preserving relation-digest's #f-on-absence contract. Odd-named
;; columns (not a bare identifier) are dropped from the refinement — metadata, not
;; the correctness digest, so a rare exotic name costs a column here, never a build.
(define (table-columns db qualified)
  (define parts (string-split qualified "."))
  (define schema (car parts))
  (define table (cadr parts))
  ;; An attached file is a catalog whose tables sit in its `main' schema.
  (define where
    (if (attached-db? db)
        (string-append "table_catalog = '" schema "' AND table_schema = 'main'")
        (string-append "table_schema = '" schema "'")))
  (define sql
    (string-append
     "SELECT column_name FROM information_schema.columns "
     "WHERE " where " AND table_name = '" table "' "
     "ORDER BY column_name;"))
  (define out (query-db db sql))
  (and out
       (let ([all (map string-trim
                       (filter non-empty-string? (string-split out "\n")))])
         (and (pair? all)   ; empty ⇒ no such table ⇒ #f
              (filter (lambda (c) (and (not (string-prefix? c "_dlt_"))
                                       (regexp-match? sql-identifier? c)))
                      all)))))

;; columns-query : string (listof string) -> string
;; One "<table>.<col>=<digest>:<count>" row per column. Per column: the
;; order-independent sum of ROW-HASH row hashes (coalesced to '0' for an all-null
;; column) and count() (non-null count). Column names are pre-gated identifiers.
(define (columns-query qualified cols)
  (string-append
   "SELECT c || '=' || d || ':' || n FROM (\n"
   (string-join
    (for/list ([col (in-list cols)])
      (string-append
       "  SELECT '" qualified "." col "' AS c, "
       "coalesce(sum(" ROW-HASH "(to_json(" (quote-ident col) ")::VARCHAR))::VARCHAR, '0') AS d, "
       "count(" (quote-ident col) ")::VARCHAR AS n FROM " qualified))
    "\n  UNION ALL\n")
   "\n) ORDER BY c;"))

;; parse-column-lines : string -> (listof (cons string string))
;; "<part>=<digest>:<count>" lines -> (part . "<digest>:<count>") pairs. Split on
;; the FIRST '=' only (part keys are dotted identifiers, never contain '=').
(define (parse-column-lines out)
  (for/list ([line (in-list (string-split out "\n"))]
             #:when (non-empty-string? (string-trim line)))
    (define i (for/first ([ch (in-string line)] [k (in-naturals)] #:when (char=? ch #\=)) k))
    (cons (substring line 0 i) (substring line (add1 i)))))

;; --- Batched observation (st-ml9.6) -------------------------------------------
;; relation-digest and relation-columns cost a CLI launch per query, several per
;; table (the digest, the column list, the row count, the column digests), and each
;; launch opens the database file: on salishsea's Fly machine that was ~35 s of a
;; 68 s build that changed nothing, ~40 tables in a 330 MB snapshot. The observer
;; below answers the same two questions for every relation of one database in TWO
;; launches — the column lists, then every digest at once — and remembers the
;; answers until a task writes the relation (written.rkt).
;;
;; The values are the same strings the one-relation functions compute, assembled
;; from per-table pieces in the order those functions' SQL sorts them, so a
;; recorded history stays comparable across the change (pinned in
;; relation-digest-test). Anything the batch can't answer — a launch that fails, a
;; database not there yet — falls back to the one-relation functions, so the
;; observer never knows less than they did.

;; One table's observation: its digest "<rows>:<sum>", its row count, and its
;; per-column parts ("<table>.<column>" . "<digest>:<count>"). The parts are #f
;; when nobody wanted the table's columns, which is not the same as '(), the parts
;; of a table that has no column to digest. A table that isn't there is 'absent
;; instead of a table-obs.
(struct table-obs (digest rows columns))

;; batch-columns-query : db (listof string) -> string
;; "<table>|<column>" for every column of every table, in table-columns' order.
(define (batch-columns-query db tables)
  (define qualified
    (if (attached-db? db)
        "table_catalog || '.' || table_name"
        "table_schema || '.' || table_name"))
  (string-append
   "SELECT " qualified ", column_name FROM information_schema.columns WHERE "
   (if (attached-db? db) "table_schema = 'main' AND " "")
   qualified " IN ("
   (string-join (for/list ([t (in-list tables)]) (string-append "'" t "'")) ", ")
   ") ORDER BY 1, column_name;"))

;; batch-values-query : (listof (cons string (or/c (listof string) #f))) -> string
;; "D|<table>|<rows>:<sum>" per table, "N|<table>|<count>" per table, and
;; "C|<table>.<column>|<digest>:<count>" per column listed (none for a table paired
;; with #f): the expressions of table-digest-subquery, table-rowcount and
;; columns-query, unchanged.
;;
;; Capped, as salishsea's scripts are, for a 1 GB machine with Racket resident
;; beside it: uncapped, DuckDB scans the whole database with every core and keeps
;; what it read, 417 MB at peak over salishsea's 330 MB snapshot; at 128 MB and one
;; thread, 206 MB and 2.5 s. The aggregates are sums and counts, so the cap only
;; bounds the cache. Neither setting changes a value.
(define (batch-values-query table-cols)
  (string-append
   "SET memory_limit = '128MB'; SET threads = 1;\n"
   (string-join
    (append*
     (for/list ([tc (in-list table-cols)])
       (define t (car tc))
       (append
        (list (string-append "SELECT 'D|" t "|' || " (table-digest-subquery t))
              (string-append "SELECT 'N|" t "|' || count(*)::VARCHAR FROM " t))
        (for/list ([col (in-list (or (cdr tc) '()))])
          (string-append
           "SELECT 'C|" t "." col "|' || "
           "coalesce(sum(" ROW-HASH "(to_json(" (quote-ident col) ")::VARCHAR))::VARCHAR, '0') || ':' || "
           "count(" (quote-ident col) ")::VARCHAR FROM " t)))))
    "\nUNION ALL\n")
   ";"))

;; observe-tables : db (listof string) [(string -> boolean)]
;;   -> (or/c (hash string -> (or/c table-obs 'absent)) #f)
;; Every table's observation in two launches, or #f when either launch fails. A
;; table `columns?' answers #f for gets its digest and row count only (st-mxr.6).
(define (observe-tables db tables [columns? (lambda (_) #t)])
  (define col-out (query-db db (batch-columns-query db tables)))
  (and col-out
       (let* ([cols-of
               (for/fold ([h (hash)]) ([line (in-list (string-split col-out "\n"))]
                                       #:when (non-empty-string? (string-trim line)))
                 (define parts (string-split line "|"))
                 (hash-update h (car parts) (lambda (cs) (cons (cadr parts) cs)) '()))]
              ;; table-columns' filter, over its order (the CLI's ORDER BY column_name)
              [present
               (for/list ([t (in-list tables)] #:when (hash-has-key? cols-of t))
                 (cons t (and (columns? t)
                              (filter (lambda (c) (and (not (string-prefix? c "_dlt_"))
                                                       (regexp-match? sql-identifier? c)))
                                      (reverse (hash-ref cols-of t))))))]
              [val-out (if (null? present) "" (query-db db (batch-values-query present)))])
         (and val-out
              (let ([values-of
                     (for/hash ([line (in-list (string-split val-out "\n"))]
                                #:when (non-empty-string? (string-trim line)))
                       (define l (string-split line "|"))
                       (values (cons (car l) (cadr l)) (caddr l)))])
                (define (value kind key) (hash-ref values-of (cons kind key) #f))
                (define result
                  (for/hash ([t (in-list tables)])
                    (define cols (assoc t present))
                    (values
                     t
                     (if cols
                         (table-obs (value "D" t)
                                    (value "N" t)
                                    (and (cdr cols)
                                         (for/list ([c (in-list (cdr cols))])
                                           (define part (string-append t "." c))
                                           (cons part (value "C" part)))))
                         'absent))))
                ;; every value the query should have printed, or no answer at all
                (and (for/and ([o (in-hash-values result)])
                       (or (eq? o 'absent)
                           (and (table-obs-digest o) (table-obs-rows o)
                                (andmap cdr (or (table-obs-columns o) '())))))
                     result))))))

;; obs->digest : (listof string) (listof table-obs) -> string
;; relation-digest's value: the sha1 of relation-query's CLI output, one
;; "<table>=<digest>" line per table, sorted by table.
(define (obs->digest tables obs)
  (sha1 (open-input-string
         (apply string-append
                (for/list ([to (in-list (sort (map cons tables obs) string<? #:key car))])
                  (string-append (car to) "=" (table-obs-digest (cdr to)) "\n"))))))

;; obs->columns : (listof string) (listof table-obs) -> (listof (cons string string))
;; relation-columns' value: each table's row-count part and column parts, sorted.
(define (obs->columns tables obs)
  (sort (append*
         (for/list ([t (in-list tables)] [o (in-list obs)])
           (cons (cons (string-append t ".*") (table-obs-rows o)) (table-obs-columns o))))
        string<? #:key car))

;; --- Remembering an attached file's observations (st-mxr) ----------------------
;; A SQLite mirror whose bytes are the ones last observed holds the same rows, so its
;; tables' observations are the ones taken then, and so does an attached DuckDB file
;; (salishsea's register). Hashing the bytes is far cheaper than
;; DuckDB scanning the rows: on salishsea's Fly machine, 179 ms against 3.25 s for the
;; 100 MB iNaturalist mirror, which every save-scoped build digested afresh though only
;; the ingests write it and a save's build runs none of them. Nothing here changes an
;; answer: an observation is a function of the bytes, and this caches it by them.
;;
;; The key is the file's sha1 and, when there is one, its write-ahead log's (SQLite's
;; -wal file, DuckDB's .wal): committed rows can sit in the log while the main file
;; holds still (st-2k9: beeatlas's notes
;; store read as unchanged while its new rows were in the -wal). An empty log holds no
;; rows, so it gives the same key as no log at all (st-mxr.5). That matters for SQLite:
;; a writer that closes its last connection deletes the -wal file, and DuckDB's sqlite
;; scanner then creates an empty one when it opens the database and leaves it there.
;; While the two states had different keys, the first scan after a writer closed always
;; saw the key change under it, and never stored what it had read. The same rule is
;; applied to DuckDB's .wal, which likewise holds nothing to replay when it is empty.
;;
;; One entry per database, overwritten on a miss, so the memo never
;; grows. On a miss the bytes are hashed again after the scan, and the entry is stored
;; only if they still match: a writer between the hash and the scan would otherwise
;; file one state's observations under another state's key.
;;
;; Where the entries live is the caller's to say (main.rkt: the state dir's cache);
;; with no directory, nothing is remembered.
(define relation-memo-dir (make-parameter #f))

(define (attached-content-key db)
  (define f (attached-db-path db))
  (define wal (string-append (if (path? f) (path->string f) f)
                             (if (eq? 'sqlite (attached-db-type db)) "-wal" ".wal")))
  (with-handlers ([exn:fail:filesystem? (lambda (_) #f)])
    (and (file-exists? f)
         (string-append (call-with-input-file f sha1)
                        (if (and (file-exists? wal) (positive? (file-size wal)))
                            (string-append "+" (call-with-input-file wal sha1))
                            "")))))

(define (memo-file db)
  (define dir (relation-memo-dir))
  (and dir (build-path dir (string-append (attached-db-alias db) ".rktd"))))

;; the entry: (list key table-entry ...), where a table-entry is one of
;;   (list table digest rows ((part . value) ...))
;;   (list table digest rows)   ; the columns were not observed (st-mxr.6)
;;   (list table 'absent)
;; An entry written before st-mxr.6 always has the column list, so it reads as it
;; did. The columns are left off, not written as #f, so that an engine from before
;; st-mxr.6 reading a newer entry fails to parse it, which is a miss, rather than
;; reading #f as a list of parts.
(define (read-memo file key)
  (with-handlers ([(lambda (_) #t) (lambda (_) #f)])
    (and file (file-exists? file)
         (let ([d (call-with-input-file file read)])
           (and (pair? d) (equal? (car d) key)
                (for/hash ([e (in-list (cdr d))])
                  (values (car e)
                          (if (eq? (cadr e) 'absent)
                              'absent
                              (table-obs (cadr e) (caddr e)
                                         (and (pair? (cdddr e)) (cadddr e)))))))))))

(define (write-memo! file key result)
  (with-handlers ([exn:fail? void])   ; a memo that can't be written is a miss next time
    (make-directory* (path-only file))
    (call-with-atomic-output-file file
      (lambda (out _)
        (write (cons key
                     (for/list ([(t o) (in-hash result)])
                       (cond
                         [(eq? o 'absent) (list t 'absent)]
                         [(table-obs-columns o)
                          (list t (table-obs-digest o) (table-obs-rows o) (table-obs-columns o))]
                         [else (list t (table-obs-digest o) (table-obs-rows o))])))
               out)))))

;; observe-tables/memo : like observe-tables, remembering an attached file's answers.
;; What is held answers only if it has every table asked about, with columns for
;; each one whose columns are wanted now; otherwise all of them are scanned. A scan
;; that did not want a table's columns keeps the ones already held for the same
;; bytes, so the entry never loses them.
(define (observe-tables/memo db tables columns?)
  (define file (and (attached-db? db) (memo-file db)))
  (define key (and file (attached-content-key db)))
  (define held (and key (read-memo file key)))
  (define (answers? t)
    (define o (hash-ref held t #f))
    (and o (or (eq? o 'absent) (not (columns? t)) (table-obs-columns o)) #t))
  (cond
    [(and held (andmap answers? tables))
     (for/hash ([t (in-list tables)]) (values t (hash-ref held t)))]
    [else
     (define result (observe-tables db tables columns?))
     (when (and result key (equal? key (attached-content-key db)))
       ;; the same bytes: keep what was held for other tables too
       (write-memo! file key (for/fold ([h (or held (hash))]) ([(t o) (in-hash result)])
                               (define before (hash-ref h t #f))
                               (hash-set h t (if (and (table-obs? o) (not (table-obs-columns o))
                                                      (table-obs? before))
                                                 before
                                                 o)))))
     result]))

;; make-relation-observer :
;;   (listof symbol) (symbol -> (or/c db #f)) (symbol -> (or/c (listof string) #f))
;;   [#:pending? (symbol -> boolean)]
;;   [#:columns-wanted? (symbol -> boolean)]
;;   -> (values (symbol -> (or/c string #f))
;;              (symbol -> (or/c (listof (cons string string)) #f)))
;; A project's two relation resolvers (resolve-relation, resolve-relation-columns)
;; over the db-relation artifacts `relations', which `db-of' places in a database
;; and `tables-of' maps to tables. Asked about one relation, it observes every
;; relation of that database whose answer it doesn't hold, in one batch, and holds
;; each answer until a task writes that relation, or any relation sharing a table
;; with it: a write is to tables, and the task declares only its own artifact.
;;
;; `pending?' names relations a batch should leave out when asked about some OTHER
;; relation (st-3jv): those a task still to run in this process will rewrite, so an
;; answer taken now is thrown away minutes later. The caller knows which — the
;; project wires it to "produced by a 'boundary task that has not yet written it"
;; (a boundary always runs, model.rkt). A pending relation asked about DIRECTLY is
;; observed, and brings every other pending relation of its database into the
;; batch: if one is being asked before its producer ran, so will the rest be
;; (--explain, a target that leaves the boundary out), and the point of the batch
;; is to answer them in one launch rather than one each.
;;
;; `columns-wanted?' says whose columns a batch should digest (st-mxr.6). Every
;; relation's are wanted unless the project says otherwise. It can say no for a
;; relation it records by key, because the engine asks resolve-store-keys first
;; (cache.rkt's artifact-key-parts) and never reads that relation's columns. A
;; table gets column digests if any relation in the batch that uses it wants them.
;; The answer never changes what a resolver returns, only when the work is done:
;; asked for columns it did not observe, the second resolver computes them then,
;; with relation-columns, and holds them like any other answer.
(define (make-relation-observer relations db-of tables-of
                                #:pending? [pending? (lambda (_) #f)]
                                #:columns-wanted? [columns-wanted? (lambda (_) #t)])
  ;; artifact -> (vector generation digest columns), where columns is 'unobserved
  ;; until someone asks for those of a relation the batch digested without them
  (define memo (make-hasheq))
  ;; artifact -> the relations sharing a table with it, itself included
  (define overlaps (make-hasheq))
  (define (overlapping a)
    (hash-ref! overlaps a
               (lambda ()
                 (define mine (or (tables-of a) '()))
                 (cons a (for/list ([r (in-list relations)]
                                    #:when (and (not (eq? r a))
                                                (for/or ([t (in-list (or (tables-of r) '()))])
                                                  (member t mine))))
                           r)))))
  (define (generation a)
    (for/sum ([r (in-list (overlapping a))]) (write-generation r)))
  (define (current? a)
    (define m (hash-ref memo a #f))
    (and m (= (vector-ref m 0) (generation a))))
  (define (fill! a)
    (define db (db-of a))
    (when db
      (define include-pending? (pending? a))
      (define wanted
        (for/list ([r (in-list relations)]
                   #:when (and (not (current? r)) (equal? (db-of r) db) (tables-of r)
                               (or (eq? r a) include-pending? (not (pending? r)))))
          r))
      (define gens (for/list ([r (in-list wanted)]) (generation r)))
      (define all-tables (remove-duplicates (append* (map tables-of wanted))))
      (define ok-tables (filter (lambda (t) (regexp-match? qualified-name? t)) all-tables))
      (define column-tables
        (for*/hash ([r (in-list wanted)] #:when (columns-wanted? r)
                    [t (in-list (or (tables-of r) '()))])
          (values t #t)))
      (define batch
        (and (pair? ok-tables)
             (observe-tables/memo db ok-tables (lambda (t) (hash-ref column-tables t #f)))))
      (for ([r (in-list wanted)] [g (in-list gens)])
        (define tables (tables-of r))
        (define obs (and batch (pair? tables)
                         (for/list ([t (in-list tables)]) (hash-ref batch t #f))))
        (cond
          [(and obs (andmap table-obs? obs))
           (hash-set! memo r (vector g (obs->digest tables obs)
                                     (if (andmap table-obs-columns obs)
                                         (obs->columns tables obs)
                                         'unobserved)))]
          [(and obs (andmap values obs))
           ;; a table isn't there: what the one-relation functions answer then
           (hash-set! memo r (vector g #f #f))]
          [else
           (hash-set! memo r (vector g (relation-digest db tables)
                                     (if (columns-wanted? r)
                                         (relation-columns db tables)
                                         'unobserved)))]))))
  (define (lookup a i)
    (unless (current? a) (fill! a))
    (define m (hash-ref memo a #f))
    (and m (current? a) (vector-ref m i)))
  (define (lookup-columns a)
    (define columns (lookup a 2))
    (cond
      [(eq? columns 'unobserved)
       (define observed (relation-columns (db-of a) (tables-of a)))
       (vector-set! (hash-ref memo a) 2 observed)
       observed]
      [else columns]))
  (values (lambda (a) (lookup a 1))
          lookup-columns))
