#lang racket/base

;; Declared fan-out key (st-tul, st-5jt): upgrade a 'dir output from opaque to a
;; verified data-dependent SET.
;;
;; A 'dir artifact's tree digest (tree-digest.rkt) proves the directory is present
;; and content-stable, but says nothing about whether it holds the RIGHT set of
;; files. A producer can declare that its directory fans out over one or more
;; columns of a named input relation — place-maps writes one <slug>.svg per place,
;; species-maps one genus/<G>.svg per genus and one subgenus/<G>/<S>.svg per
;; (genus, subgenus) pair — as a list of `fan-out' BRANCHES on the artifact's
;; keyed-by field. This module checks the invariant those declarations assert.
;;
;; A branch's key can be COMPOSITE: its template carries N "{}" placeholders and
;; its `keys' names N columns, so the key is an N-tuple (a list of strings). Keys
;; are read from JSON-array files (read-json) or parquet files (DuckDB), chosen by
;; the resolved input's extension — verbatim column values, no transform (a key
;; that is a FUNCTION of a column, e.g. feeds' slugify, needs the emitted-manifest
;; approach in st-q6i, not this).
;;
;; SOUNDNESS is gated; COMPLETENESS is reported. The real exporters FILTER (only
;; species with occurrence_count>0 get a per-species map), so a produced-files set
;; is a strict SUBSET of the unfiltered key column — an `==' check would false-alarm.
;; What always holds, and what actually catches bugs, is:
;;   * SOUNDNESS  {file keys} ⊆ {input keys}: every produced file corresponds to a
;;     real key of a declared input. An ORPHAN (a file whose key-tuple isn't in any
;;     input, or that no branch's template even explains) is a stale/misrouted
;;     output — the failure this gates on.
;;   * COMPLETENESS {input keys} \ {file keys}: input keys with no file. Under
;;     data-dependent filtering these are expected (the filtered-out entities), so
;;     they are REPORTED, not failed.
;; EXCEPTION: a store-keyed dir (below) gates BOTH directions — its key source is
;; already filtered to exactly the expected fileset, so incompleteness is a defect
;; there, folded into orphans the way verify-manifest folds missing files in.
;;
;; H2 reuse: the same keyed-by declaration is what promotes each key to an
;; independently-stale artifact (delta propagation) later — one artifact / one
;; producer / one rebuild here, no dynamic graph nodes.

(require racket/set
         racket/list
         racket/string
         json
         "model.rkt"
         "tree-digest.rkt"   ; dir-relpaths — the shared directory-walk primitive
         "duckdb.rkt")       ; duckdb-query — parquet column extraction

(provide (struct-out fan-out)
         (struct-out manifest-key)
         (struct-out store-keyed)
         (struct-out fan-out-verdict)
         fan-out-verdict-sound?
         template-arity
         template-fill
         file->key
         classify-fan-out
         classify-manifest-files
         json-column-keys
         parquet-column-keys
         column-keys
         dir-relpaths
         verify-fan-out-key
         verify-manifest
         verify-store-keyed
         verify-fan-out-keys)

;; A fan-out BRANCH: the files whose relative path matches `template' are keyed by
;; the columns `key-columns' (a list of column NAMES) of input artifact `input'.
;; `template' is a filename pattern with one "{}" per key column, e.g. "{}.svg"
;; keyed by ("slug"), or "subgenus/{}/{}.svg" keyed by ("genus" "subgenus"). The
;; key a file encodes is a value TUPLE with one element per column. One 'dir may
;; declare several branches.
(struct fan-out (input key-columns template) #:transparent)

;; A MANIFEST-keyed fan-out (st-q6i), for a dir whose filenames are a TRANSFORM of
;; the source column (feeds writes collector-<slugify(recorded_by)>.xml with slug
;; collision-dedup) — reproducing that transform in Racket would reimplement
;; exporter logic. Instead the exporter EMITS a manifest inside the dir that maps
;; each produced file to its verbatim source value, and we check that against the
;; real column. (feeds/index.json already is this manifest — no beeatlas change.)
;;   manifest    : dir-relative path of the manifest JSON array (e.g. "index.json")
;;   file-field  : entry field naming the produced file, dir-relative ("filename")
;;   key-field   : entry field with the VERBATIM source value ("filter_value")
;;   type-field  : entry field selecting which source ("filter_type")
;;   sources     : (listof (list type-value relation column)) — the DISTINCT column
;;                 (in the shared duckdb) a given type's values must come from
;;   singletons  : dir-relative paths always allowed un-keyed ("index.json" itself,
;;                 "determinations.xml")
(struct manifest-key (manifest file-field key-field type-field sources singletons)
  #:transparent)

;; A STORE-keyed IDENTITY fan-out (st-243): a dir whose files are one-per-key of a
;; keyed STORE input — notes/ holds exactly <canonical_name>.json per key of the
;; notes store. The keys come through the same resolve-store-keys read the cache's
;; input address uses (st-2k9, notes-store-keys) — ONE definition of "the store's
;; keyset", never a second SQL path — and that read is already scoped to what the
;; producer emits (approved notes ⋈ users), so unlike `fan-out' branches there is
;; no filtering slack: the keyset IS the expected fileset, and both an orphan file
;; (a retracted key's un-pruned leftover) and a missing key (a harvest that
;; skipped one) fail sound?. This is what makes a MERGED dir after a partial
;; rebuild (st-pd1) trustworthy: the identity holds or the gate names the file.
;;   input    : the store artifact (e.g. 'notes-store.db)
;;   template : filename pattern with exactly one "{}" (keys are scalar strings)
(struct store-keyed (input template) #:transparent)

;; The outcome of checking one 'dir's declared fan-out.
;;   sound-files: count of produced files that ARE explained — a branch template
;;                matches AND the encoded key-tuple is in that branch's input
;;                relation (i.e. total produced files minus the orphans)
;;   orphans    : (listof string) relative file paths that FAIL soundness — either
;;                no branch template matches, or the key-tuple isn't in the input
;;   incomplete : (listof (cons input-sym (listof string))) input key-tuples with no
;;                produced file (reported; expected under filtering)
(struct fan-out-verdict (dir sound-files orphans incomplete) #:transparent)

;; sound? iff no orphan files — the gated property.
(define (fan-out-verdict-sound? v) (null? (fan-out-verdict-orphans v)))

;; --- pure core: templates and key-tuples ------------------------------------

;; template-arity : string -> exact-nonnegative-integer
;; How many "{}" placeholders the template carries (= the branch's column count).
(define (template-arity template)
  (sub1 (length (string-split template "{}" #:trim? #f))))

;; template->rx : string -> pregexp
;; An anchored regex with one non-empty capture group per "{}", literals quoted.
;; "subgenus/{}/{}.svg" -> #px"^subgenus/(.+?)/(.+?)\\.svg$".
(define (template->rx template)
  (define lits (string-split template "{}" #:trim? #f))
  (when (< (length lits) 2)
    (error 'template->rx "template has no {} placeholder: ~a" template))
  (pregexp (string-append "^" (string-join (map regexp-quote lits) "(.+?)") "$")))

;; template-fill : string (listof string) -> string
;; Substitute a key-tuple into a template — the inverse of file->key.
;; "{}.json" + ("Bombus fervidus") -> "Bombus fervidus.json".
(define (template-fill template tup)
  (define lits (string-split template "{}" #:trim? #f))
  (unless (= (length tup) (sub1 (length lits)))
    (error 'template-fill "tuple ~a does not fit template ~s" tup template))
  (apply string-append (car lits) (append-map list tup (cdr lits))))

;; file->key : string string -> (or/c (listof string) #f)
;; The key-TUPLE a relative file path encodes under `template' (one element per
;; "{}"), or #f if the path doesn't match. The inverse of substituting a tuple in.
(define (file->key template relpath)
  (define m (regexp-match (template->rx template) relpath))
  (and m (cdr m)))   ; drop the whole-match; the groups are the tuple

;; classify-fan-out : (setof tuple) (setof tuple) -> (values (listof tuple) (listof tuple))
;; Single-branch set comparison: file-keys vs input-keys -> (orphans, incomplete),
;; each sorted. orphans = file tuples with no input tuple (soundness failures);
;; incomplete = input tuples with no file (reported). Filesystem-free, unit-tested.
(define (classify-fan-out file-keys input-keys)
  (values (sort (set->list (set-subtract file-keys input-keys)) tuple<?)
          (sort (set->list (set-subtract input-keys file-keys)) tuple<?)))

;; tuple<? : (listof string) (listof string) -> boolean
;; A genuine total order on string tuples (element-wise lexicographic; a shorter
;; prefix precedes its extensions), for stable output regardless of set order.
(define (tuple<? a b)
  (cond
    [(null? a) (pair? b)]
    [(null? b) #f]
    [(string=? (car a) (car b)) (tuple<? (cdr a) (cdr b))]
    [else (string<? (car a) (car b))]))

;; --- IO: reading a branch's input key-tuples --------------------------------

;; column-keys : path-string (listof string) -> (setof (listof string))
;; The set of DISTINCT `cols' tuples in the input at `path', dispatched by
;; extension: a JSON array-of-objects (read-json) or a parquet file (DuckDB).
;; Tuples with any missing/empty component are dropped (they key no file). Paths are
;; normalised to a string ONCE here; the readers take it as given.
(define (column-keys path cols)
  (define p (if (path? path) (path->string path) path))
  (cond
    [(string-suffix? p ".json")    (json-column-keys p cols)]
    [(string-suffix? p ".parquet") (parquet-column-keys p cols)]
    [else (error 'column-keys "unsupported key-source (need .json or .parquet): ~a" p)]))

;; json-column-keys : path-string (listof string) -> (setof (listof string))
;; DISTINCT `cols' tuples across a JSON ARRAY-of-objects file. A row missing any
;; column (or with an empty/null value there) is skipped. Values are stringified so
;; numeric columns compare against filename-derived keys.
(define (json-column-keys path cols)
  (define data (call-with-input-file path read-json))
  (unless (list? data)
    (error 'json-column-keys "~a is not a JSON array" path))
  (define syms (map string->symbol cols))
  (for/set ([e (in-list data)]
            #:when (and (hash? e) (andmap (lambda (s) (present? (hash-ref e s #f))) syms)))
    (map (lambda (s) (key->string (hash-ref e s))) syms)))

;; sql-key-text : string -> string
;; How this module reads a key column: as TEXT, with ABSENCE unambiguous. Every
;; DuckDB read here goes through it, because every one of them then applies the same
;; drop-rule — "a component that is the empty string keys no file" — and that rule
;; alone is not enough (st-ubo). The CLI's -list output renders SQL NULL as the
;; literal text "NULL" (checked on 1.5.5, 2.0.0 and 2.0.1), NOT as empty, so a NULL in a key column
;; arrives as a phantom key named "NULL" that the drop-rule waves through.
;;
;; Coalescing in SQL makes absence the empty string the drop-rule already
;; understands, and keeps a row whose column genuinely holds the STRING "NULL"
;; distinguishable from one that holds nothing — the bare form collapses the two.
;; The CAST is what makes it work on a NUMERIC key column: DuckDB resolves
;; coalesce(<int>, '') by converting '' to INT32 and errors out.
;;
;; The CAST's RENDERING is therefore part of the contract, not an implementation
;; detail: a key column's expected text is whatever DuckDB spells it as, and it
;; has to agree with the exporter's filename. Every key column in use today is
;; VARCHAR or INTEGER, where the spelling is unambiguous; a DOUBLE, DECIMAL, or
;; TIMESTAMP key would put a version-sensitive spelling on both sides of that
;; comparison and needs its own thought before it is declared.
;;
;; json-column-keys' `present?' is the same rule on the Racket side of the same
;; drop; it cannot share this shape (Racket values, not SQL) but must never
;; disagree with it.
(define (sql-key-text col) (string-append "coalesce(CAST(" col " AS VARCHAR),'')"))

;; parquet-column-keys : path-string (listof string) -> (setof (listof string))
;; DISTINCT `cols' tuples in a parquet file, read via DuckDB (-list output: rows on
;; newlines, columns on '|'). Rows with an empty component are dropped — see
;; sql-key-text for why the SQL, not that filter, is what makes a NULL empty. Raises
;; if the file cannot be read: a harness precondition, not a defect. Columns are
;; gated on duckdb.rkt's sql-identifier? before interpolation.
(define (parquet-column-keys src cols)
  (unless (andmap (lambda (c) (regexp-match? sql-identifier? c)) cols)
    (error 'parquet-column-keys "not a plain column name: ~a" cols))
  (define sql (string-append "SELECT DISTINCT "
                             (string-join (map sql-key-text cols) ", ")
                             " FROM read_parquet('" src "')"))
  (define out (duckdb-query #f sql))
  (unless out (error 'parquet-column-keys "could not read ~a via duckdb" src))
  (for/set ([line (in-list (string-split out "\n"))]
            #:do [(define tup (string-split line "|" #:trim? #f))]
            #:when (and (= (length tup) (length cols))
                        (andmap (lambda (s) (not (string=? s ""))) tup)))
    tup))

;; A column value that keys no file: absent (#f from hash-ref), JSON null, or the
;; empty string. json-null is checked explicitly because read-json decodes null to the
;; SYMBOL 'null, which is TRUTHY — without this a null column read as the key "null",
;; the JSON-side twin of st-ubo's "NULL" phantom on the parquet side.
(define (present? v)
  (and v
       (not (eq? v (json-null)))
       (not (and (string? v) (string=? v "")))))
(define (key->string v) (if (string? v) v (format "~a" v)))

;; --- driver -----------------------------------------------------------------

;; verify-fan-out-key : (listof fan-out) path-string (symbol -> path?/#f) -> fan-out-verdict
;; Check a built directory `dir' against its declared branches. `resolve' maps a
;; branch's input artifact to its on-disk path (the reference the tree was built
;; into). A file is EXPLAINED if ANY branch's template matches it AND the key-tuple
;; it encodes is in that branch's input relation; a file no branch explains is an
;; orphan. (A greedy first-template-match would misfile "genus/<g>.svg" onto the
;; catch-all "{}.svg" per-species branch — so every branch gets a look.)
(define (verify-fan-out-key branches dir resolve)
  (for ([b (in-list branches)])
    (unless (= (length (fan-out-key-columns b)) (template-arity (fan-out-template b)))
      (error 'verify-fan-out-key "branch ~a: ~a columns but ~a {} in template ~s"
             (fan-out-input b) (length (fan-out-key-columns b))
             (template-arity (fan-out-template b)) (fan-out-template b))))
  ;; input key-tuples per branch (parallel to `branches')
  (define branch-keys
    (for/list ([b (in-list branches)])
      (column-keys (resolve (fan-out-input b)) (fan-out-key-columns b))))
  (define relpaths (dir-relpaths dir))
  ;; matched identity carries the branch's key COLUMNS too, so two branches sharing
  ;; an input don't cross-credit each other.
  (define matched (mutable-set))          ; (list input keys tuple) an input tuple a file covered
  (define orphans '())
  (for ([rel (in-list relpaths)])
    (define explanations
      (for/list ([b (in-list branches)] [ks (in-list branch-keys)]
                 #:do [(define tup (file->key (fan-out-template b) rel))]
                 #:when (and tup (set-member? ks tup)))
        (list (fan-out-input b) (fan-out-key-columns b) tup)))
    (cond
      [(null? explanations) (set! orphans (cons rel orphans))]
      [else (for ([e (in-list explanations)]) (set-add! matched e))]))
  ;; completeness: input key-tuples not covered by any produced file, per branch
  (define incomplete
    (append*
     (for/list ([b (in-list branches)] [ks (in-list branch-keys)])
       (for/list ([tup (in-list (sort (set->list ks) tuple<?))]
                  #:unless (set-member? matched (list (fan-out-input b) (fan-out-key-columns b) tup)))
         (cons (fan-out-input b) tup)))))
  ;; sound-files = produced files that were explained = all files minus orphans.
  (fan-out-verdict dir (- (length relpaths) (length orphans))
                   (sort orphans string<?) incomplete))

;; --- manifest-driven verification (st-q6i) ----------------------------------

;; classify-manifest-files : (listof string) (setof string) -> (values (listof string) (listof string))
;; PURE: produced relpaths vs the DECLARED set (manifest filenames ∪ singletons) ->
;; (orphans, missing), each sorted. orphans = on disk but neither indexed nor a
;; singleton; missing = declared but not on disk. Filesystem-free, unit-tested.
(define (classify-manifest-files relpaths declared)
  (values (sort (set->list (set-subtract (list->set relpaths) declared)) string<?)
          (sort (set->list (set-subtract declared (list->set relpaths))) string<?)))

;; verify-manifest : manifest-key path-string path-string -> fan-out-verdict
;; Check a manifest-keyed dir against its emitted manifest AND the source columns.
;; SOUND iff: every on-disk file is indexed-or-a-singleton (no orphans), every
;; indexed/singleton file is on disk (no missing), and every entry's verbatim
;; key-value is a real DISTINCT value of its source column (via `db`). Completeness:
;; source-column values with no feed, reported. Any discrepancy lands in `orphans'
;; so the shared sound? gate applies.
(define (verify-manifest mk dir db)
  (define (fld name e) (hash-ref e (string->symbol name) #f))
  (define entries
    (let ([data (call-with-input-file (build-path dir (manifest-key-manifest mk)) read-json)])
      (unless (list? data) (error 'verify-manifest "~a is not a JSON array" (manifest-key-manifest mk)))
      data))
  (define relpaths (dir-relpaths dir))
  (define declared
    (set-union (list->set (filter values (map (lambda (e) (fld (manifest-key-file-field mk) e)) entries)))
               (list->set (manifest-key-singletons mk))))
  (define-values (file-orphans missing) (classify-manifest-files relpaths declared))
  ;; source column values per type, cached; gated like relation-digest's table names.
  (define type->src (for/hash ([s (in-list (manifest-key-sources mk))])
                      (values (car s) (cdr s))))          ; type -> (list relation column)
  (define cache (make-hash))
  ;; This set is read by BOTH arms below, which is why its NULL handling matters more
  ;; here than at the column-keys readers (st-ubo). There a phantom key only ADDED to
  ;; the expected set, so the worst case was a spurious completeness entry. Here arm
  ;; (b) calls an entry unsound UNLESS its key is a member — so a phantom "NULL" lets
  ;; an entry keyed "NULL" PASS a gate it should fail. A false negative on soundness,
  ;; not report noise.
  (define (distinct-of relation column)
    (hash-ref! cache (cons relation column)
      (lambda ()
        (unless (and (regexp-match? sql-qualified-name? relation) (regexp-match? sql-identifier? column))
          (error 'verify-manifest "unsafe source ~a.~a" relation column))
        (define out (duckdb-query db (string-append "SELECT DISTINCT " (sql-key-text column)
                                                   " FROM " relation)))
        (unless out (error 'verify-manifest "could not read ~a.~a via duckdb" relation column))
        (list->set (filter (lambda (s) (not (string=? s ""))) (string-split out "\n"))))))
  ;; (b) each entry's key-value must be a real value of its type's source column
  (define bad
    (for/list ([e (in-list entries)]
               #:do [(define ty (fld (manifest-key-type-field mk) e))
                     (define kv (fld (manifest-key-key-field mk) e))
                     (define src (hash-ref type->src ty #f))]
               #:unless (and src kv
                             (set-member? (distinct-of (car src) (cadr src)) (key->string kv)))
               [fn (in-value (fld (manifest-key-file-field mk) e))]
               #:when fn)
      fn))
  ;; completeness: source-column values used by no entry, per source
  (define used
    (for/fold ([h (hash)]) ([e (in-list entries)])
      (define ty (fld (manifest-key-type-field mk) e))
      (hash-update h ty (lambda (s) (set-add s (key->string (fld (manifest-key-key-field mk) e)))) (set))))
  (define incomplete
    (append*
     (for/list ([s (in-list (manifest-key-sources mk))])
       (define ty (car s))
       (define vals (distinct-of (cadr s) (caddr s)))
       (define seen (hash-ref used ty (set)))
       (for/list ([v (in-list (sort (set->list vals) string<?))] #:unless (set-member? seen v))
         (cons ty v)))))
  (define orphans (sort (append file-orphans
                                (map (lambda (m) (string-append "missing:" m)) missing)
                                (map (lambda (b) (string-append "unsound:" b)) bad))
                        string<?))
  (fan-out-verdict dir (- (length relpaths) (length file-orphans) (length bad))
                   orphans incomplete))

;; --- store-keyed identity verification (st-243) ------------------------------

;; verify-store-keyed : store-keyed path-string
;;                      (symbol -> (or/c (listof (cons string string)) #f))
;;                      -> fan-out-verdict
;; Check a store-keyed dir against the store's live keyset (via the caller's
;; resolve-store-keys — the st-2k9 seam). IDENTITY gates: a file the template
;; doesn't explain or whose key isn't in the store is an orphan; a store key with
;; no file lands in orphans as "missing:<file>" (the verify-manifest precedent),
;; so the shared sound? gate covers both directions. An unreadable store raises —
;; the gate cannot vouch for what it cannot see.
(define (verify-store-keyed sk dir resolve-store-keys)
  (define template (store-keyed-template sk))
  (unless (= 1 (template-arity template))
    (error 'verify-store-keyed "store keys are scalar; template needs exactly one {}: ~s"
           template))
  (define pairs (and resolve-store-keys (resolve-store-keys (store-keyed-input sk))))
  (unless pairs
    (error 'verify-store-keyed "could not read the ~a keyset" (store-keyed-input sk)))
  (define input-keys (for/set ([kv (in-list pairs)]) (list (car kv))))
  (define rel+key
    (for/list ([rel (in-list (dir-relpaths dir))])
      (cons rel (file->key template rel))))
  (define orphan-files
    (for/list ([rk (in-list rel+key)]
               #:unless (and (cdr rk) (set-member? input-keys (cdr rk))))
      (car rk)))
  (define file-keys (for/set ([rk (in-list rel+key)] #:when (cdr rk)) (cdr rk)))
  (define missing
    (for/list ([tup (in-list (sort (set->list (set-subtract input-keys file-keys)) tuple<?))])
      (string-append "missing:" (template-fill template tup))))
  (fan-out-verdict dir (- (length rel+key) (length orphan-files))
                   (sort (append orphan-files missing) string<?) '()))

;; verify-fan-out-keys : graph (listof symbol) (symbol -> path?/#f) path-string
;;                       [#:db (or/c path-string #f)]
;;                       [#:resolve-store-keys (or/c (symbol -> any) #f)] -> boolean
;; For each keyed 'dir output of the given tasks, verify its fan-out against the
;; reference build and print a report. A manifest-key dir is checked by
;; verify-manifest (needs #:db, the shared duckdb); a store-keyed dir by
;; verify-store-keyed (needs #:resolve-store-keys, the st-2k9 store read); fan-out
;; branches by verify-fan-out-key. Returns #t iff every keyed dir is SOUND (no
;; orphans).
(define (verify-fan-out-keys g tasks resolve reference-dir #:db [db #f]
                             #:resolve-store-keys [resolve-store-keys #f])
  (printf "Fan-out-key verification — reference ~a\n\n" reference-dir)
  (define keyed
    (for*/list ([name (in-list tasks)]
                [t (in-value (hash-ref (graph-tasks g) name))]
                [o (in-list (task-outputs t))]
                [a (in-value (hash-ref (graph-artifacts g) o #f))]
                #:when (and a (artifact-keyed-by a)))
      (list name o (artifact-keyed-by a))))
  (cond
    [(null? keyed)
     (printf "  (no keyed 'dir outputs among these tasks)\n")
     #t]
    [else
     (define verdicts
       (for/list ([entry (in-list keyed)])
         (define-values (name out keyed-by) (apply values entry))
         (define dir (resolve out reference-dir))
         (define v (cond
                     [(manifest-key? keyed-by) (verify-manifest keyed-by dir db)]
                     [(store-keyed? keyed-by)
                      (verify-store-keyed keyed-by dir resolve-store-keys)]
                     [else (verify-fan-out-key keyed-by dir
                                               (lambda (a) (resolve a reference-dir)))]))
         (printf "~a ~a → ~a/\n"
                 (if (fan-out-verdict-sound? v) "✓" "✗") name out)
         (printf "    sound    : ~a\n"
                 (if (fan-out-verdict-sound? v)
                     (format "~a files, all keyed to a declared input" (fan-out-verdict-sound-files v))
                     (format "ORPHANS ~a — file(s) with no matching input key"
                             (string-join (fan-out-verdict-orphans v) ", "))))
         (printf "    complete : ~a\n"
                 (let ([n (length (fan-out-verdict-incomplete v))])
                   (if (zero? n) "every input key has a file"
                       (format "~a input key(s) with no file (filtered out — reported, not failed)" n))))
         v))
     (define all-sound? (andmap fan-out-verdict-sound? verdicts))
     (printf "\n~a ~a/~a keyed dirs verify sound\n"
             (if all-sound? "✓" "✗")
             (count fan-out-verdict-sound? verdicts) (length verdicts))
     all-sound?]))
