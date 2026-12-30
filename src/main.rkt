#lang racket/base

;; CLI entry point.
;;
;;   racket src/main.rkt occurrences.db                    ; print the plan
;;   racket src/main.rkt --commands occurrences.db         ; dry-run: print commands
;;   racket src/main.rkt --explain occurrences.db          ; why would each task run/skip?
;;   racket src/main.rkt --why occurrences.db              ; why is it stale? (transitive;
;;   racket src/main.rkt --why dbt-build                   ;  a task or an artifact) — PROSPECTIVE
;;   racket src/main.rkt --explain --last                  ; what did the last build do?
;;   racket src/main.rkt --run generate-sqlite             ; execute one TASK
;;   racket src/main.rkt --build occurrences.db            ; execute the whole plan
;;   racket src/main.rkt --build --reuse-dir-hashes notes  ; ...not reading directory files `stat' says are unchanged
;;   racket src/main.rkt --build --all --export-dir DIR    ; build EVERY target (the run.py replacement)
;;   racket src/main.rkt --build --from dbt-build occurrences.db   ; ...a suffix
;;   racket src/main.rkt --build --from notes-harvest --export-dir DIR notes  ; CRUD: targeted notes into a served dir
;;   racket src/main.rkt --build --report-dir R notes      ; ...and write its number and moved keys under R
;;   racket src/main.rkt --history                         ; list every recorded build
;;   racket src/main.rkt --history species-maps            ; one artifact's hash timeline
;;   racket src/main.rkt --history species-maps:genus/Bombus.svg  ; why ONE KEY last moved — RETROSPECTIVE
;;   racket src/main.rkt --moved-keys notes                ; which keys moved in the LAST build (machine-readable)

(require racket/cmdline
         racket/pretty
         racket/set
         racket/list
         racket/file
         racket/format
         racket/path
         racket/runtime-path
         racket/string
         "model.rkt"
         "project.rkt"
         "cache.rkt"
         "dir-hash-store.rkt"
         "exec.rkt"
         "explain.rkt"
         "provenance-datalog.rkt"
         "trace.rkt"
         "peak-memory.rkt"   ; per-task and build memory peaks (st-1hi.1)
         "history.rkt"
         "delta.rkt"
         "delta-explain.rkt"
         "build-report.rkt"
         "key-blame.rkt"
         "rebuild-policy.rkt"
         "dir-extent.rkt"
         "blockstore.rkt"
         (only-in "relation-digest.rkt" relation-memo-dir)
         (only-in "dasl.rkt" cid? cid->string)
         "determinism.rkt"
         (only-in "edge-verify.rkt" verify-edges export-dir-artifact?)
         (only-in "build-log.rkt" build-log-html)
         "read-trace.rkt"
         "build.rkt")

(define mode (make-parameter 'plan))      ; 'plan | 'commands | 'explain | 'why | 'run | 'trace-reads | 'build | 'verify | 'verify-edges | 'history | 'moved-keys | 'block
(define from-task (make-parameter #f))    ; with --build/--verify: bound to a suffix
(define downstream-task (make-parameter #f)) ; with --build/--commands/--explain/--why: a task and its consumers
(define last? (make-parameter #f))        ; with --explain: read the last-build trace
(define export-dir-arg (make-parameter #f)) ; --export-dir: an explicit output destination
(define all? (make-parameter #f))           ; --all: build the whole graph (replaces run.py)
(define mark-publish-args (make-parameter #f)) ; --mark-publish: (build epoch outcome stage path)
(define report-dir (make-parameter #f))     ; --report-dir: with --build, where to write its report (st-3un)
(define reuse-dir-hashes (make-parameter #f)) ; --reuse-dir-hashes: with --build (st-mxr.10)
(define first-names (make-parameter '()))   ; --first: artifacts or tasks to build before the rest (st-8it)
;; --build's exit when it yielded to a waiting build (st-mxr.1.1, ADR 0018): the
;; caller should take the lock again and rerun. Distinct from 1 (a task failed or
;; was blocked: partial success, nothing to rerun) and from the shell's 75
;; (EX_TEMPFAIL, the lock was held and the caller skipped).
(define EXIT-YIELDED 3)
(define project-arg (make-parameter #f)) ; --project: the graph's module path (st-ab3); required since st-6lr

(define name
  (command-line
   #:program "stelis"
   #:once-any
   [("--commands") "dry-run: print the exact hermetic command per task (runs nothing)"
                   (mode 'commands)]
   [("--explain") "print why each task in TARGET's plan would run or be skipped"
                  (mode 'explain)]
   [("--why") "why is NAME (a task or artifact) stale? the transitive chain, via Datalog (prospective)"
              (mode 'why)]
   [("--run") "execute the named TASK as a subprocess (output to a scratch dir)"
              (mode 'run)]
   [("--trace-reads") "run TASK with the read probe and classify every file it actually opened against its declared edge — does it read anything nobody declared? (st-25h; blind to reads inside a C extension)"
                      (mode 'trace-reads)]
   [("--build") "execute the plan for TARGET in dependency order (partial success)"
                (mode 'build)]
   [("--verify") "build TARGET twice and compare hashes (determinism harness)"
                 (mode 'verify)]
   [("--verify-edges") "re-run the covered tasks with ONLY their declared inputs: are those inputs sufficient, and are the declared outputs complete? (needs a reference build)"
                       (mode 'verify-edges)]
   [("--history") "read the recorded history: all builds, one artifact's hash timeline, or — as ARTIFACT:KEY — why that one key last moved"
                  (mode 'history)]
   [("--moved-keys") "print the keys of ARTIFACT that moved in the LAST build, one per line (for a caller that rebuilds per key)"
                     (mode 'moved-keys)]
   [("--block") "print the stored block named by CID as a readable datum (state is content-addressed and binary; this is the way back out)"
                (mode 'block)]
   [("--render-log") "render the recorded history as a self-contained HTML page (the operator build log, st-9rf); also refreshed after every --build"
                     (mode 'render-log)]
   [("--last-build") "print the last recorded build as `<number> <epoch>` (machine-readable, for a publish path capturing which build is ITS, st-8x1)"
                     (mode 'last-build)]
   [("--mark-publish") build epoch outcome stage path
                       ("record a publish receipt for BUILD (joined by its EPOCH; refuses a"
                        "mismatch or a double-mark), then re-render the build log."
                        "OUTCOME: published|not-published · STAGE: how far the run got ·"
                        "PATH: nightly|note (st-8x1)")
                       (mode 'mark-publish)
                       (mark-publish-args (list build epoch outcome stage path))]
   #:once-each
   [("--project") proj "REQUIRED: the path of the module that provides the graph as `project', kept in the project's own repository (ADR 0020): beeatlas's is stelis/beeatlas.rkt in beeatlas, salishsea's stelis/salishsea.rkt and stelis/salishsea-ingest.rkt in salishsea-io. Its build state is its own: a state dir holding another project's builds is refused"
                  (project-arg proj)]
   [("--from") ft "scope --build/--commands/--explain/--why/--verify to the plan suffix at FT"
               (from-task (string->symbol ft))]
   [("--downstream") dt "scope --build/--commands/--explain/--why to DT and the tasks that transitively consume its outputs — what a change to DT's outputs can move (a save-triggered build re-reads one source and re-derives from it, leaving the other sources' ingests to their own schedule)"
                     (downstream-task (string->symbol dt))]
   [("--last") "with --explain: report what the last real --build decided and did"
               (last? #t)]
   [("--export-dir") dir "with --build/--run: write outputs to DIR (an explicit, served destination — e.g. a CRUD rebuild into the site's data dir) instead of the scratch dir"
                     (export-dir-arg dir)]
   [("--all") "with --build/--commands/--explain: the WHOLE graph (every task, topo-ordered) — the run.py replacement; no <target> needed"
              (all? #t)]
   [("--report-dir") dir "with --build: write DIR/build (`<number> <epoch>`, as --last-build prints it) and DIR/moved-keys (TARGET's moved keys, as --moved-keys prints them; absent = no basis), so the caller needs no second launch to ask (st-3un)"
                     (report-dir dir)]
   [("--reuse-dir-hashes") "with --build: for a file of a directory artifact whose size, modification time, change time, inode and device are unchanged since its content hash was taken, use that hash instead of reading the file (ADR 0005). Pass it only where a build without it also runs regularly"
                           (reuse-dir-hashes #t)]
   #:multi
   [("--first") nm ("put the tasks NM needs first in the plan, then the rest: NM is an artifact or a task,"
                    "and may be given more than once: the order of the flags is the order of the tiers,"
                    "each name's tasks not already placed, then the rest. In a build that runs one task"
                    "at a time, the first NM's files then land as early as they can (salishsea's day"
                    "files before its page tasks, st-8it)."
                    "Changes the ORDER only, never which tasks run; but --from's suffix follows the order")
                (first-names (append (first-names) (list (string->symbol nm))))]
   #:args names
   (cond
     [(null? names) #f]
     [(null? (cdr names)) (string->symbol (car names))]
     [else (error 'stelis "expects at most one <name>, given: ~a"
                  (string-join names " "))])))

;; every mode needs the positional name except: reading back persisted state
;; (--explain --last, --history), and --all (the whole graph — no target).
(unless (or name (all?) (and (eq? (mode) 'explain) (last?)) (eq? (mode) 'history)
            (eq? (mode) 'verify-edges) (eq? (mode) 'render-log)
            (eq? (mode) 'last-build) (eq? (mode) 'mark-publish))
  (error 'stelis "expects a <name> (a target artifact, or a task for --run/--why)"))
(when (and (report-dir) (not (eq? (mode) 'build)))
  (error 'stelis "--report-dir is for --build only"))
(when (and (reuse-dir-hashes) (not (eq? (mode) 'build)))
  (error 'stelis "--reuse-dir-hashes is for --build only"))

;; --- the project (st-ml9.1) ------------------------------------------------------
;; Everything below is written against P, never against a project by name. Every
;; project's graph lives in its own repository (ADR 0020) and is named by the path
;; of its module, which provides `project': a project value built against the
;; engine, required by collection (stelis/model and the rest,
;; scripts/link-collection.sh). salishsea's graphs left for salishsea-io (st-ty7)
;; and beeatlas's for beeatlas (st-jh0, st-6lr), so this engine registers none.
;;
;; Only the selected project is loaded, by dynamic-require (st-5jg): a project
;; module is a graph plus everything that authors it, and loading another's costs
;; memory on a small machine for nothing.
(define P
  (let ([arg (project-arg)])
    (cond
      [(not arg)
       (error 'stelis "--project is required: the path of the module that provides the graph as `project' (beeatlas: stelis/beeatlas.rkt in its repository; ADR 0020)")]
      [(not (regexp-match? #rx"[/\\]|[.]rkt$" arg))
       (error 'stelis "--project ~a: this engine registers no projects by name; name the module that provides the graph, e.g. --project ~~/dev/beeatlas/stelis/beeatlas.rkt (ADR 0020)" arg)]
      [else
       (define file (path->complete-path (string->path arg)))
       (unless (file-exists? file)
         (error 'stelis "--project ~a: no such module" file))
       (define v (dynamic-require file 'project
                                  (lambda ()
                                    (error 'stelis "--project ~a: the module provides no `project'" file))))
       (unless (project? v)
         (error 'stelis "--project ~a: `project' is not a project value (see project.rkt's make-project)" file))
       v])))
(define G (project-graph P))
(define RT (project-runtimes P))
(define (artifact-path a dir) ((project-path P) a dir))
(define (source-date-epoch) ((project-source-date-epoch P)))

;; block->datum : any -> any
;; A decoded block, rendered for reading: maps become alists SORTED by key (a hash
;; prints in no useful order, and the whole point of the format is that one value
;; has one spelling), and a CID link prints as its `b` string rather than a struct.
(define (block->datum v)
  (cond
    [(hash? v) (for/list ([p (in-list (sort (hash->list v) string<? #:key car))])
                 (cons (car p) (block->datum (cdr p))))]
    [(list? v) (map block->datum v)]
    [(cid? v) (cid->string v)]
    [else v]))

;; short-hash : (or/c string #f) -> string — a hash's first 10 chars for display
(define (short-hash h)
  (cond [(not h) "?"]
        [(<= (string-length h) 10) h]
        [else (string-append (substring h 0 10) "…")]))

;; show-keys : string (listof string) -> void — a labelled key list, capped so a
;; wide fan-out doesn't flood the terminal; the cap is REPORTED, never silent.
(define (show-keys label names)
  (unless (null? names)
    (define shown (if (> (length names) 8) (take names 8) names))
    (define extra (- (length names) (length shown)))
    (printf "             ~a: ~a~a\n" label (string-join shown ", ")
            (if (> extra 0) (format ", …(+~a more)" extra) ""))))

;; a stelis-controlled output destination (explicit, no hidden copies). --export-dir
;; overrides the scratch default so a CRUD rebuild can land in the served data dir.
(define (scratch-out-path)
  (if (export-dir-arg)
      (path->complete-path (export-dir-arg))
      (build-path (find-system-path 'temp-dir) "stelis-out")))
(define (scratch-out) (define out (scratch-out-path)) (make-directory* out) out)

;; Build STATE — the observation history, its graph snapshots, and the
;; input-addressed cache (st-7wu). This belongs to the PROJECT being built, not to
;; the engine checkout that happens to be cwd: history.rkt and cache.rkt are already
;; parameterized on a state dir, and this was the last constant holding the two
;; together. STELIS_STATE_DIR relocates them as a unit, which is what lets an engine
;; checkout be updated or replaced without touching a project's record of itself.
;;
;; The default stays cwd-relative deliberately. `.stelis/` is NOT uniformly derived:
;; the cache is disposable, but the observation history is append-only and not
;; reconstructible, and history.rkt treats a missing history as a legal first run —
;; so changing where we look by default would start a silent, empty timeline rather
;; than fail. Relocation is an operator action (mv the dir, set the env), never a
;; side effect of upgrading the engine.
(define stelis-state-env
  (let ([env (getenv "STELIS_STATE_DIR")])
    (and env (not (string=? env "")) env)))
(define stelis-state
  (if stelis-state-env (string->path stelis-state-env) (project-default-state-dir P)))
(define stelis-cache (build-path stelis-state "cache"))
;; st-mxr: a SQLite mirror's observations, remembered by its bytes, live in the cache:
;; disposable like the rest of it, since losing one costs a scan and changes no answer.
(relation-memo-dir (build-path stelis-cache "relations"))

;; An empty state dir is INDISTINGUISHABLE from a never-built one — history.rkt
;; treats a missing history as a legal first run, by design. That is fine while the
;; default is the only location, and misleading the moment a history is relocated:
;; the reader is told "run --build first" when the builds exist, elsewhere. A
;; relocated deployment sets STELIS_STATE_DIR in its pipeline, but an INTERACTIVE
;; shell on the same host does not inherit it, which is exactly where this bites.
;; So whenever we report nothing found, say which of the two dirs we resolved and
;; how — never just that it was empty.
(define (state-dir-note)
  (if stelis-state-env
      (format "  (STELIS_STATE_DIR=~a)\n" stelis-state-env)
      (string-append
       (format "  STELIS_STATE_DIR is unset, so this is ~a's default state dir~a.\n"
               (project-name P) (default-state-dir-qualifier))
       "  If the history was relocated, point at it:\n"
       (format "    STELIS_STATE_DIR=<dir> racket src/main.rkt --project ~a --history\n"
               (project-name P)))))

;; beeatlas's default is cwd-relative (st-7f4); a newer project's lives in its own
;; checkout. Only the first can silently change meaning with the shell's cwd, so
;; only it says so.
(define (default-state-dir-qualifier)
  (if (relative-path? (project-default-state-dir P))
      (format ", relative to the current directory (~a)" (current-directory))
      ""))

;; --- one state dir, one project (st-z1c) -----------------------------------------
;; Refuse, before anything reads or appends, a state dir whose history records
;; another project's builds. Reading across two timelines answers --history and
;; --why confidently and wrongly; appending interleaves them for good. Separate dirs
;; are the convention and this is what makes breaking it loud.
(let ([foreign (history-foreign-projects stelis-state (project-name P))])
  (unless (null? foreign)
    (eprintf "~a holds builds of ~a, not ~a — refusing to read or extend another project's history.\n"
             (path->string stelis-state)
             (string-join (map symbol->string foreign) ", ")
             (project-name P))
    (eprintf "  Each project needs its own state dir.\n~a" (state-dir-note))
    (exit 1)))

;; --- Where the prospective answer comes from (st-5rl) --------------------------
;;
;; The note above fires only when a RETROSPECTIVE mode finds nothing. --why and
;; --explain never find nothing: they answer out of the cache dir and the beeatlas
;; checkout, and when either is wrong they produce a confident answer about a build
;; that never happened. Pointed at an empty state dir, --why reports every task as
;; never-built and every gate TOKEN as unaddressable (a token is addressed by its
;; gate's recorded input address, st-ysf) — which reads exactly like an engine that
;; has stopped hashing its inputs. That misreading cost a month and a 15x-coarse
;; county layer (beeatlas-xwh), so these modes now say what they read, always and
;; not only when something looks wrong. An answer's provenance is part of the answer.

;; Entries in the cache dir, and how many are tasks of THIS graph. The second number
;; is the one that matters, and it is why this isn't a plain file count: a populated
;; dir belonging to some OTHER graph would read as healthy and answer confidently,
;; which is the same failure as an empty one wearing a disguise. Zero-for-this-graph
;; is the condition to shout about, not zero-overall. (The distinction earns its keep
;; once a second graph exists, st-z1c — until then the two numbers agree.)
(define (cache-entry-counts)
  (cond
    [(not (directory-exists? stelis-cache)) (values 0 0)]
    [else
     (define names
       (for/list ([p (in-list (directory-list stelis-cache))]
                  #:when (regexp-match? #px"\\.rktd$" (path->string p)))
         (string->symbol (path->string (path-replace-extension p #"")))))
     (values (length names)
             (for/sum ([n (in-list names)]
                       #:when (hash-ref (graph-tasks G) n #f))
               1))]))

;; Printed at the top of --why and --explain. Two facts, because two env vars can
;; independently send this off the rails and neither failure is visible in the
;; output otherwise.
;; print-databases! : -> void — one line per database the project reads.
(define (print-databases!)
  (for ([b (in-list (project-databases P))])
    (printf "Reading ~a\n"
            (db-binding-description b (file-exists? (db-binding-path b))))))

;; refuse-ambiguous-databases! : string -> void
;; The modes that EXECUTE tasks — where a wrong database yields wrong artifacts or
;; a wrong verdict, not a wrong printout — refuse a strict binding's fallback when
;; the fallback exists (st-az9). Read-only modes keep it: that is where local-dev
;; convenience lives, and the banner names the file there instead.
(define (refuse-ambiguous-databases! flag)
  (for ([b (in-list (project-databases P))])
    (define why (db-binding-refusal b (file-exists? (db-binding-path b)) flag))
    (when why
      (eprintf "stelis: ~a\n" why)
      (exit 2))))

(define (print-context-banner!)
  ;; A checkout defaults to the author's laptop path, so on any other host an unset
  ;; BEEATLAS_DIR (or the project's equivalent) makes every code file "missing" and
  ;; every task unaddressable — naming /Users/... paths that obviously aren't there,
  ;; but only if you look.
  (unless (directory-exists? (project-checkout P))
    (printf "WARNING: no ~a checkout at ~a — every task will report its code\n\
         as missing. Set ~a.\n\n"
            (project-name P) (project-checkout P) (project-checkout-env P)))
  (define-values (total mine) (cache-entry-counts))
  (cond
    [(zero? mine)
     (printf "Reading build state: ~a — ~a.\n" stelis-cache
             (if (zero? total)
                 "EMPTY (no task entries)"
                 (format "~a entr~a, NONE of them a task in this graph"
                         total (if (= total 1) "y" "ies"))))
     (printf "  Every task will report as never-built and every gate token as not\n")
     (printf "  content-addressable. That is a fact about this dir, not about the\n")
     (printf "  engine.\n")
     (unless stelis-state-env
       (printf "  STELIS_STATE_DIR is unset, so that is ~a's default state dir~a.\n"
               (project-name P) (default-state-dir-qualifier))
       (printf "  If the build state lives elsewhere:\n")
       (printf "    STELIS_STATE_DIR=<dir> racket src/main.rkt --project ~a ...\n"
               (project-name P)))
     (newline)]
    [else
     (printf "Reading build state: ~a (~a task entr~a)\n"
             stelis-cache mine (if (= mine 1) "y" "ies"))])
  ;; The OTHER dir the answer depends on. Outputs resolve under the export dir, so
  ;; every 'output-missing and 'output-stale verdict is a claim about it — and
  ;; without --export-dir that is a scratch dir under /tmp, whose leftovers from an
  ;; earlier interactive run answer just as confidently as a real build's would. I
  ;; walked into this twice while adding st-zh2: five outputs reported stale that
  ;; were byte-identical to their recorded digests in the dir I THOUGHT I was asking
  ;; about. (Note $EXPORT_DIR is not consulted here — the flag is, so exporting the
  ;; variable the way the nightly does changes nothing.)
  ;; And the database(s) every relation digest and record count is a claim about
  ;; (st-az9). The fourth load-bearing path, and the one beeatlas's nightly got
  ;; wrong without a word: its gate read the checkout's stale copy while the
  ;; pipeline after it read the serving one.
  (print-databases!)
  (cond
    [(export-dir-arg)
     (printf "Resolving outputs in: ~a\n\n" (scratch-out-path))]
    [else
     (printf "Resolving outputs in: ~a — a SCRATCH dir, not a build's export dir.\n"
             (scratch-out-path))
     (printf "  Whether an output is missing or stale is a fact about that dir. To\n")
     (printf "  ask about a real one: --export-dir <dir>\n\n")]))

;; the one build environment every cache-aware mode shares. resolve-relation
;; content-addresses db-relation inputs via DuckDB (st-d5d), so early cutoff
;; reaches the pre-dbt graph and not only the file edges around dbt-build.
(define (project-env export-dir cache-dir #:dir-hash-store [dir-hash-store #f])
  (make-build-env (project-path P) export-dir cache-dir
                  #:resolve-relation (project-resolve-relation P)
                  #:resolve-relation-columns (project-resolve-relation-columns P)
                  #:resolve-store-keys (project-resolve-store-keys P)
                  ;; st-top: recipe hashes cover the resolved argv +
                  ;; named code files, so script/pin edits invalidate
                  #:runtimes RT
                  #:dir-hash-store dir-hash-store
                  ;; st-hdm: a 'dir artifact holding ANOTHER artifact's output
                  ;; counts only its own files. Derived from the graph, so a new
                  ;; producer carves itself out and cannot be forgotten — the
                  ;; alternative, a declared exclusion list, is a hand-kept mirror
                  ;; of other producers' extents whose failure mode is silent.
                  #:resolve-dir-exclusions
                  (make-dir-exclusions G (lambda (a) (artifact-path a export-dir)))
                  ;; st-jkl: the RESOLVED interpreter behind a runtime that
                  ;; declares an identity probe (node), observed through its own
                  ;; launch prefix and memoized once per env. Lazy — pure modes
                  ;; that never snapshot a node task never launch it.
                  #:resolve-runtime-identity
                  (make-runtime-identity-resolver RT)))

(define benv (project-env (scratch-out-path) stelis-cache))

;; ADR 0004 (st-3mi): the deterministic build clock injected into every executed
;; task's hermetic env, so outputs that stamp a build time stay byte-stable.
;; Computed per exec (not at top level) so pure planning modes never shell git.
(define (task-env out)
  (list (cons "EXPORT_DIR" (path->string out))
        (cons "SOURCE_DATE_EPOCH" (source-date-epoch))))


;; verify-seeds (st-dtq): the (src . basename) files to copy into a --verify
;; suffix's fresh build dir. The suffix's EXTERNAL input artifacts — those not
;; produced by any task in the suffix — resolved in `ref-dir' (a populated
;; EXPORT_DIR) and existing on disk. Post-dbt exporters read all their file inputs
;; from EXPORT_DIR (Pitfall 5), so seeding by basename lands them where the fresh
;; build's scripts look; inputs at fixed absolute paths (sandbox marts, raw files)
;; resolve outside ref-dir and are read in place, so they need no seeding.
(define (verify-seeds g to-run ref-dir)
  (define in-suffix (list->set to-run))
  (define produced
    (for*/set ([t (in-list to-run)]
               [o (in-list (task-outputs (hash-ref (graph-tasks g) t)))])
      o))
  (define externals
    (remove-duplicates
     (for*/list ([t (in-list to-run)]
                 [i (in-list (task-inputs (hash-ref (graph-tasks g) t)))]
                 #:unless (set-member? produced i))
       i)))
  (for*/list ([a (in-list externals)]
              [p (in-value (artifact-path a ref-dir))]
              #:when (and (path? p) (file-exists? p)
                          ;; only EXPORT_DIR-relative inputs need seeding
                          (equal? (path-only p) (path->directory-path ref-dir))))
    (cons p (path->string (file-name-from-path p)))))

;; plan-for : (values (listof symbol) set) — the plan for this invocation. With
;; --all it is the WHOLE graph (every task, topo-ordered; nothing pruned) — the
;; run.py replacement. Otherwise the target's minimal-upstream plan.
(define (plan-for)
  (if (all?)
      (values (topo-sort G
                         (list->set (hash-keys (graph-tasks G)))
                         #:first (first-tiers))
              (set))
      (plan G name #:first (first-tiers))))

;; first-tiers : -> (listof (setof symbol)) — the tasks each --first puts ahead of
;; the rest, in the order the flags were given (st-8it, st-mxr.3)
(define (first-tiers) (first-tasks G (first-names)))

;; Restrict a plan to the suffix beginning at --from, or to --downstream's task and
;; its transitive consumers, when given. Used by --build (what runs), --commands
;; (what the dry run previews), --explain and --why, so the preview always mirrors
;; the execution scope. The two differ: --from keeps the plan's ORDER from a task on
;; (a CRUD rebuild of a known tail, beeatlas's notes), --downstream keeps the
;; plan's REACH from a task on (salishsea's save-triggered build: the snapshot and
;; what depends on it, not the ingests that happen to be ordered after it).
(define (plan-suffix ordered)
  (cond
    [(and (from-task) (downstream-task))
     (error 'stelis "--from and --downstream are two scopes; give one")]
    [(from-task)
     (or (member (from-task) ordered)
         (error 'stelis "--from ~a is not in the plan for ~a" (from-task) name))]
    [(downstream-task)
     (unless (memq (downstream-task) ordered)
       (error 'stelis "--downstream ~a is not in the plan for ~a" (downstream-task) name))
     (define keep (downstream-tasks G (downstream-task)))
     (filter (lambda (t) (set-member? keep t)) ordered)]
    [else ordered]))

;; The scope clause for a plan's headline: ", from X" or ", downstream of X".
(define (scope-note)
  (string-append
   (cond
     [(from-task) (format ", from ~a" (from-task))]
     [(downstream-task) (format ", downstream of ~a" (downstream-task))]
     [else ""])
   (if (null? (first-names))
       ""
       (format ", ~a first" (string-join (map symbol->string (first-names)) ", ")))))

;; --- the operator build log (st-9rf) -----------------------------------------
;; Render the history as ONE self-contained HTML page under the state dir. A pure
;; projection — same history, same bytes — so it can run anytime (--render-log)
;; and is refreshed after every --build, POST-append: the page describes the build
;; that just finished, records and all, which is why it is engine-side and not a
;; graph node (see build-log.rkt's header). The nightly copies it to the served
;; tree at /build-log.html; these rewrites relativize the absolute local paths in
;; decision details before they sit on a public URL. $HOME last and longest-first
;; (build-log.rkt sorts), so a repo under $HOME reads as the repo, not "~/dev/…".
(define-runtime-path engine-src-dir ".")
(define (build-log-rewrites)
  (define (dir-prefix p) (regexp-replace #rx"/*$" (~a p) "/"))
  (list (cons (dir-prefix (project-checkout P)) (format "~a/" (project-name P)))
        (cons (dir-prefix (simplify-path engine-src-dir)) "stelis/src/")
        (cons (dir-prefix (find-system-path 'home-dir)) "~/")))
;; What a history-reading answer must add once retention has dropped builds: the
;; history starts later than build #1, so "first recorded" means "first since then".
(define (horizon-note)
  (define pruned (history-pruned-count stelis-state))
  (if (positive? pruned)
      (format " (Builds #1–#~a expired under this project's retention; the record starts at #~a.)"
              pruned (add1 pruned))
      ""))

;; No mode here loads the history whole (st-6gv): each reads from the end of the
;; log to the builds it needs (history-tail, history-last, history-find), or folds
;; over it one build at a time (history-fold, the timelines). On salishsea's Fly
;; machine the log at retention is ~200 MB of text, which as Racket strings would
;; not fit beside the site it serves; a full load was an OOM kill (--last-build,
;; 2026-10-02; --history days, 2026-10-04).
;;
;; The page shows the last BUILD-LOG-SHOWN builds, so only theirs are loaded, plus
;; the older build holding each keyed artifact's latest earlier map — a delta's
;; basis (history-tail's #:basis?). How many builds the history holds is the last
;; one's number less the pruned count: numbers are contiguous by construction.
(define BUILD-LOG-SHOWN 30)
(define (write-build-log!)
  (define out-file (build-path stelis-state "build-log.html"))
  (define pruned (history-pruned-count stelis-state))
  (define builds (history-tail stelis-state BUILD-LOG-SHOWN #:basis? #t))
  (define recorded (if (pair? builds) (- (build-record-number (last builds)) pruned) 0))
  (make-directory* stelis-state)
  (call-with-output-file out-file #:exists 'replace
    (lambda (o) (write-string (build-log-html builds
                                              #:limit BUILD-LOG-SHOWN
                                              #:recorded recorded
                                              #:first-number (add1 pruned)
                                              #:rewrites (build-log-rewrites)
                                              #:receipts (publish-receipts-load stelis-state))
                              o)))
  (printf "build log: ~a (~a build~a)\n"
          out-file recorded (if (= 1 recorded) "" "s")))

;; Before any mode runs a task: refuse an ambiguous database, and say which one
;; this run reads — a build's log is where the next person will look (st-az9).
(define EXECUTING-MODES
  (hash 'build "--build" 'run "--run" 'trace-reads "--trace-reads"
        'verify "--verify" 'verify-edges "--verify-edges"))
(let ([flag (hash-ref EXECUTING-MODES (mode) #f)])
  (when flag
    (refuse-ambiguous-databases! flag)
    (print-databases!)))

(cond
  ;; --- what did the last real build decide and do? -----------------------
  ;; Reads history's tail; nothing is re-fingerprinted (the world may have moved
  ;; on since). Needs no positional name — the build record knows its target.
  [(and (eq? (mode) 'explain) (last?))
   (define bld (history-last stelis-state))
   (cond
     [(not bld)
      (printf "No usable build history under ~a/ — run --build first.\n~a"
              (path->string stelis-state) (state-dir-note))
      (exit 1)]
     [else
      (define records (build-record-records bld))
      (printf "Last build — target ~a, ~a task(s):\n"
              (build-record-target bld) (length records))
      (printf "  ✓ ran · ≡ cached · ✗ failed · ⊘ skipped · ⏸ yielded\n\n")
      (for ([r (in-list records)] [i (in-naturals 1)])
        (define why
          (cond
            [(eq? 'skipped (trace-record-outcome r))
             (format "blocked by ~a"
                     (string-join (map symbol->string (trace-record-blockers r)) ", "))]
            [(eq? 'yielded (trace-record-outcome r))
             "yielded — another build asked for the lock; left for the rerun"]
            [(trace-record-decision r) (decision->string (trace-record-decision r))]
            [else "(caching was off)"]))
        ;; what the rerun did. Two receipts can ride a run: a probing boundary's
        ;; own source report (st-8bj) and the generic output-cutoff delta (st-8ig).
        (define sr (trace-record-source-report r))
        (define delta (trace-record-delta r))
        ;; the cutoff receipt as a clause, or #f — reused below.
        (define delta-clause
          (cond
            [(not delta) #f]
            [(eq? 'identical (output-delta-status delta))
             "outputs identical — early cutoff, downstream saw unchanged inputs"]
            [else
             (format "outputs changed: ~a"
                     (string-join (map symbol->string (output-delta-details delta)) ", "))]))
        (define note
          (cond
            ;; the source report is the LOADER's account of its source; the delta is
            ;; the engine's observation of the outputs. Both are shown, whatever the
            ;; report says: a loader that reports "unchanged" or "unreachable" is
            ;; not thereby known to have left its outputs alone. This line once
            ;; showed the report alone in those cases, and so hid beeatlas's ecdysis
            ;; reloading every row on nights it reported "unchanged" (st-as0).
            [sr (format " → reran; ~a~a" (source-report->string sr)
                        (if delta-clause (format "; ~a" delta-clause) ""))]
            [delta-clause (format " → reran; ~a" delta-clause)]
            [else ""]))
        (printf "~a~a. ~a ~a\n     ~a~a\n"
                (if (< i 10) " " "") i
                (outcome-glyph (trace-record-outcome r)) (trace-record-task r)
                why note))])]

  ;; --- read one block back out -------------------------------------------
  ;; State is content-addressed and binary now (ADR 0010), so it needs a way back
  ;; out: `--block <cid>` prints any stored block — a graph snapshot, a keyed
  ;; artifact's map — as a readable datum. Inspectability was the price of the
  ;; format change, and this is what buys it back.
  [(eq? (mode) 'block)
   (define v (block-ref stelis-state (symbol->string name)))
   (cond
     [(not v)
      (eprintf "No block ~a under ~a/ — absent, unreadable, or not addressed by that CID.\n"
               name (path->string stelis-state))
      (exit 1)]
     [else (pretty-print (block->datum v))])]

  ;; --- the operator build log, on demand (st-9rf) ------------------------
  ;; An empty history still writes an honest empty page — the nightly must
  ;; never fail over its own reporting.
  [(eq? (mode) 'render-log)
   (write-build-log!)]

  ;; --- which build was just appended? (st-8x1) ---------------------------
  ;; `<number> <epoch>` on stdout, for a publish path capturing which build is
  ;; ITS: the caller compares the epoch against the SOURCE_DATE_EPOCH it
  ;; exported for the run — a match proves the tail is this run's build, a
  ;; mismatch means the run died before appending and nothing should be marked.
  [(eq? (mode) 'last-build)
   (define bld (history-last stelis-state #:keyed 'none))
   (unless bld
     (eprintf "no builds recorded under ~a\n" (path->string stelis-state))
     (exit 1))
   (printf "~a ~a\n" (build-record-number bld) (build-record-epoch bld))]

  ;; --- record a publish receipt (st-8x1) ---------------------------------
  ;; The publish path reporting back. Refusals are LOUD (exit 1): the caller
  ;; guards with `|| true`, and a refused mark degrades to a missing badge —
  ;; never a wrong one. The receipt names its build positively (number AND
  ;; epoch), so a stale capture, a renumbered history, or a double report all
  ;; fail the match here instead of mislabeling a build.
  [(eq? (mode) 'mark-publish)
   (define args (mark-publish-args))
   (define b (string->number (first args)))
   (define epoch (second args))
   (define outcome (string->symbol (third args)))
   (define stage (fourth args))
   (define path (string->symbol (fifth args)))
   (unless (memq outcome '(published not-published))
     (error 'stelis "--mark-publish OUTCOME must be published|not-published, given: ~a"
            (third args)))
   (unless (memq path '(nightly note))
     (error 'stelis "--mark-publish PATH must be nightly|note, given: ~a" (fifth args)))
   (define marked (and (exact-positive-integer? b) (history-find stelis-state b)))
   (unless marked
     (define last-number (history-last-number stelis-state))
     (define pruned (history-pruned-count stelis-state))
     (error 'stelis "--mark-publish: no build #~a (history has ~a~a)" (first args)
            (if last-number (format "#~a–#~a" (add1 pruned) last-number) "none")
            (if (positive? pruned) "; earlier ones expired" "")))
   (define actual-epoch (build-record-epoch marked))
   (unless (equal? epoch actual-epoch)
     (error 'stelis
            "--mark-publish: build #~a's epoch is ~a, not ~a — refusing to mark a build this receipt does not name"
            b actual-epoch epoch))
   (when (for/or ([r (in-list (publish-receipts-load stelis-state))])
           (and (equal? b (hash-ref r 'build #f))
                (equal? epoch (hash-ref r 'build-epoch #f))))
     (error 'stelis "--mark-publish: build #~a already has a receipt — refusing to double-mark" b))
   (publish-receipt-append! stelis-state b epoch outcome stage path)
   (printf "publish receipt: build #~a ~a (~a, via ~a)\n" b outcome stage path)
   (write-build-log!)]

  ;; --- why does ONE KEY of a keyed artifact look the way it does? ---------
  ;; `--history <artifact>:<key>` (st-nbu) — provenance that reaches a KEY, not
  ;; just a node. Split on the FIRST colon: no task or artifact name in the graph
  ;; carries one, while keys are relative paths that freely carry `/` and `.`.
  ;;
  ;; IT LIVES UNDER --history, NOT --why, because the tense is what divides this
  ;; CLI's two provenance families. --why / --explain are PROSPECTIVE: they
  ;; fingerprint the world now and report what WOULD run. --history is
  ;; RETROSPECTIVE: it reads what was recorded. This question — "why does this
  ;; published file say what it says?" — is retrospective, and the two answers
  ;; genuinely differ the moment anything has changed since the last build. Asking
  ;; it through --why would have made one flag mean two tenses depending on
  ;; whether its argument had a colon in it.
  ;;
  ;; The key may be EMPTY: `--history occurrences.parquet:` asks about the rows that
  ;; carry no key, which a keyed relation or file records under "" (relation-digest.rkt).
  ;;
  ;; So the progression is one flag deep to shallow: `--history` (every build),
  ;; `--history A` (A's timeline), `--history A:K` (why THAT key last moved).
  [(and (eq? (mode) 'history) name
        (regexp-match #rx"^([^:]+):(.*)$" (symbol->string name)))
   => (lambda (m)
        (define art (string->symbol (cadr m)))
        (define key (caddr m))
        ;; A name that isn't in the graph is a typo, and must not reach the walk —
        ;; there it is indistinguishable from a real artifact never built.
        (unless (hash-ref (graph-artifacts G) art #f)
          (eprintf "~a — no artifact by that name in the graph.\n" art)
          (exit 1))
        (unless (history-last-number stelis-state)
          (eprintf "~a — no build history under ~a/; nothing to explain.\n~a"
                   art (path->string stelis-state) (state-dir-note))
          (exit 1))
        ;; one read per artifact, not one per node: history-key-observations
        ;; walks the whole log, and the chain revisits artifacts.
        (define cache (make-hash))
        (define (kobs-of a)
          (hash-ref! cache a (lambda () (history-key-observations stelis-state a))))
        (define node (key-blame-tree art key kobs-of))
        (case node
          [(no-timeline)
           (printf "~a has no per-key observations — nothing to ask about a key.\n" art)
           (printf "  (not a keyed artifact, or never built. Try `--history ~a`.)\n" art)
           (exit 1)]
          [(unknown-key)
           (printf "~a — no key `~a` in ~a's recorded timeline.\n" art key art)
           (printf "  (`--history ~a` lists the keys it has carried.)\n" art)
           (exit 1)]
          [(never-moved)
           (printf "~a:~a has never moved — present since ~a's first recorded observation, unchanged since.~a\n"
                   art key art (horizon-note))]
          [else
           (printf "~a:~a — why this key last moved, from the observation history.\n" art key)
           (printf "  (`--why ~a` asks the other tense: what would rebuild it now.)\n\n" art)
           (print-key-blame node short-hash)]))]

  ;; --- browse the build history ------------------------------------------
  ;; No name: the list of builds (append order — for BROWSING, not freshness).
  ;; A name: that artifact's content-hash timeline, marking where it changed.
  [(eq? (mode) 'history)
   (cond
     [(not (history-last-number stelis-state))
      (printf "No build history under ~a/ — run --build first.\n~a"
              (path->string stelis-state) (state-dir-note))
      (exit 1)]
     [(not name)
      ;; one line per build, from a fold that keeps the line's facts and lets the
      ;; build go: number, target, graph, task count, epoch
      (define lines
        (reverse
         (history-fold stelis-state
                       (lambda (b acc)
                         (cons (vector (build-record-number b) (build-record-target b)
                                       (build-record-graph-hash b)
                                       (length (build-record-records b))
                                       (build-record-epoch b))
                               acc))
                       '())))
      (printf "Build history — ~a build(s), in append order~a:\n\n" (length lines)
              (let ([pruned (history-pruned-count stelis-state)])
                (if (positive? pruned)
                    (format " (#1–#~a expired under the project's retention)" pruned)
                    "")))
      (for ([b (in-list lines)] [prev (in-list (cons #f lines))])
        (define i (vector-ref b 0))
        (define h (vector-ref b 2))
        ;; topology drift: flag a build whose graph differs from the one before
        (define drift (and prev (not (equal? h (vector-ref prev 2)))))
        (printf "~a~a. ~a   graph ~a~a   ~a task(s)   epoch ~a\n"
                (if (< i 10) " " "") i
                (vector-ref b 1) (short-hash h)
                (if drift " (topology changed)" "")
                (vector-ref b 3)
                (vector-ref b 4)))]
     [else
      (define obs (history-observations stelis-state name))
      (define kind (let ([a (hash-ref (graph-artifacts G) name #f)])
                     (and a (artifact-kind a))))
      ;; A relation's parts are its columns, unless the project keys it (ADR 0016,
      ;; st-wn4): then they are keys. Read off the map itself rather than asked of
      ;; the project, which would mean reading the database: a column map always
      ;; carries relation-digest's "<table>.*" row-count part, a keyed map never does.
      ;; The headings take the newest map's noun.
      (define (noun-of parts)
        (if (and (eq? kind 'db-relation)
                 (for/or ([p (in-list parts)]) (string-suffix? (car p) ".*")))
            "column"
            "key"))
      (define noun (if (eq? kind 'db-relation) "column" "key"))
      ;; The per-key story STREAMS (st-6gv): each map is diffed against the one
      ;; before it as the log is read, and what is held is a printer per build
      ;; closing over the moved keys — not the maps. A keyed artifact's whole
      ;; timeline is every map it ever had, which for salishsea's days/ at
      ;; retention is thousands of maps of thousands of keys.
      (define key-story
        (history-key-fold
         stelis-state name
         (lambda (o st)
           ;; st : (vector prev-keys count printers), prev-keys a list, #f before
           ;; the first point, or 'unreadable after a point that could not be read
           (define prev (vector-ref st 0))
           (define cur (key-observation-keys o))
           (define b (key-observation-build o))
           (when (list? cur) (set! noun (noun-of cur)))
           (define noun-here noun)
           (define printer
             (cond
               [(not (list? cur))
                (lambda () (printf "  build ~a  ? observation unreadable — a block is missing\n" b))]
               [(not prev)
                (define n (length cur))
                (define by (trace-record-task (key-observation-record o)))
                (lambda () (printf "  build ~a  ✦ ~a ~a(s) first seen   (by ~a)\n" b n noun-here by))]
               [(eq? prev 'unreadable)
                (define n (length cur))
                (lambda () (printf "  build ~a  ~a ~a(s); the observation before it is unreadable, so no diff\n" b n noun-here))]
               [else
                (define-values (added removed changed) (diff-key-maps prev cur))
                (define n (length cur))
                (cond
                  [(and (null? added) (null? removed) (null? changed))
                   (lambda () (printf "  build ~a  ≡ rebuilt, all ~a ~a(s) identical\n" b n noun-here))]
                  [else
                   (lambda ()
                     (printf "  build ~a  ± ~a changed, +~a added, -~a removed\n"
                             b (length changed) (length added) (length removed))
                     (show-keys "changed" changed)
                     (show-keys "added" added)
                     (show-keys "removed" removed))])]))
           (vector (if (list? cur) cur 'unreadable)
                   (add1 (vector-ref st 1))
                   (cons printer (vector-ref st 2))))
         (vector #f 0 '())))
      (define key-count (vector-ref key-story 1))
      (cond
        [(null? obs)
         (printf "~a — no observations in the history.\n" name)
         (printf "  (an external input, a never-built or always-cached artifact, or a typo)\n")
         (exit 1)]
        ;; a fan-out 'dir OR a db-relation: refine each ± into WHICH parts moved —
        ;; keys (paths) for a dir (st-6dv), columns for a relation (st-7vz)
        [(positive? key-count)
         (define source (case kind
                          [(db-relation) "db-relation"]
                          [(file)        "file recorded by key"]
                          [else          "fan-out 'dir"]))
         (printf "~a — ~a observation(s), per ~a (~a):\n" name key-count noun source)
         (printf "  ✦ first seen · ≡ unchanged · ± ~as changed/added/removed\n\n" noun)
         (for ([print! (in-list (reverse (vector-ref key-story 2)))]) (print!))]
        [else
         (printf "~a — ~a observation(s), in build order:\n" name (length obs))
         (printf "  ✦ first seen · ≡ rebuilt to identical content · ± changed\n\n")
         (for ([o (in-list obs)] [prev (in-list (cons #f obs))])
           (define h (observation-hash o))
           (define glyph
             (cond [(not prev) "✦"]
                   [(equal? h (observation-hash prev)) "≡"]
                   [else "±"]))
           (printf "  build ~a  ~a ~a   (by ~a)\n"
                   (observation-build o) glyph (short-hash h)
                   (trace-record-task (observation-record o))))])])]

  ;; --- which keys moved in the last build? (machine-readable) -------------
  ;; --history's per-key timeline, reduced to the one question a per-key REBUILDER
  ;; asks: of this keyed artifact, which members did the build I just ran move? The
  ;; answer goes on stdout as bare keys, one per line, and nothing else — so a shell
  ;; can feed it straight to a targeted consumer. Everything else is stderr.
  ;;
  ;; This is the read side of the same seam --explain/--why decorate prospectively
  ;; (delta-explain.rkt) and #:rebuild-keys-of drives internally (st-pd1): a keyed
  ;; input's delta already steers a targeted rebuild INSIDE the engine, and this
  ;; exposes the same fact to a targeted step OUTSIDE it — beeatlas's scoped 11ty
  ;; render (beeatlas-4oa), whose key set must agree with the harvest's or a note
  ;; publish bakes the wrong page.
  ;;
  ;; EXIT CODES ARE THE CONTRACT, because "nothing moved" and "I cannot tell you"
  ;; are opposite instructions to a caller who will otherwise do a partial rebuild:
  ;;   0 + keys   — these moved
  ;;   0 + silence — nothing moved (the producer cache-skipped, or re-produced
  ;;                 byte-identical content). A targeted rebuild of zero keys is
  ;;                 correct and is the point of early cutoff.
  ;;   1 + reason — no basis for an answer, or a derived file, whose keys can stand
  ;;                still while it changes (keys-cover-changes?). The caller must fall
  ;;                back to a FULL rebuild, never to the empty set.
  [(eq? (mode) 'moved-keys)
   (define last-number (history-last-number stelis-state))
   (unless last-number
     (eprintf "~a — no build history under ~a/; cannot say what moved.\n~a"
              name (path->string stelis-state) (state-dir-note))
     (exit 1))
   ;; A name that isn't in the graph is a typo, and must never reach the delta —
   ;; there it would be indistinguishable from a real artifact with no timeline.
   ;; Both refuse, but only here can we say WHICH mistake it was.
   (unless (hash-ref (graph-artifacts G) name #f)
     (eprintf "~a — no artifact by that name in the graph.\n" name)
     (exit 1))
   ;; the delta at the last build is its map against the one before
   (define d (key-delta-at stelis-state name last-number))
   (cond
     [(eq? d 'not-produced)
      ;; Silence on stdout is the answer. Say why on stderr so an operator running
      ;; this by hand isn't left wondering whether it worked.
      (eprintf "~a — not re-produced by the last build (~a); no keys moved.\n"
               name last-number)
      (exit 0)]
     [(eq? d 'no-basis)
      (eprintf "~a — first recorded production (build ~a): every key is new, which is not a delta. Rebuild in full.~a\n"
               name last-number (horizon-note))
      (exit 1)]
     [(not (keys-cover-changes? G name))
      (eprintf "~a — ~a, but a derived file can also change by the order of its rows, which no key shows. Rebuild in full.\n"
               name (key-delta->string d))
      (exit 1)]
     [else
      (for ([k (in-list (key-delta-moved d))]) (displayln k))
      (eprintf "~a — ~a (build ~a vs ~a)\n"
               name (key-delta->string d) (key-delta-to-build d) (key-delta-from-build d))
      (exit 0)])]

  ;; --- execute a single task ---------------------------------------------
  [(eq? (mode) 'run)
   (define out (scratch-out))
   (printf "Running ~a  (EXPORT_DIR=~a)\n" name out)
   (define code (run-task G name RT
                          #:env (task-env out)))
   (printf "\n~a ~a — exit ~a\n" (if (zero? code) "✓" "✗") name code)
   (define db (build-path out "occurrences.db"))
   (when (and (eq? name 'generate-sqlite) (file-exists? db))
     (printf "  wrote ~a (~a bytes)\n" db (file-size db)))
   (exit code)]

  ;; --- run one task under the read probe ---------------------------------
  ;; st-25h: --verify-edges asks whether the declared inputs are SUFFICIENT by
  ;; withholding them, which structurally cannot reach the fixed-path (ambient)
  ;; inputs — the sandbox, the seeds, the registers — because withholding those
  ;; would mean mutating real files. This asks the complementary question by
  ;; OBSERVATION: run the task normally and classify everything it opened.
  [(eq? (mode) 'trace-reads)
   (define out (scratch-out))
   ;; The log must NOT land in EXPORT_DIR: that directory's contents are
   ;; content-addressed, and a 'dir output's digest would move because we
   ;; observed it. Tracing has to be invisible to the thing it observes.
   (define log (build-path (make-temporary-directory) (format "~a.trace" name)))

   ;; The whole declared edge, resolved. Reading the graph is read-trace.rkt's
   ;; job; this clause keeps only the IO — the resolver, the run, the report.
   (define edge
     (resolve-task-edge G name (lambda (a) (env-resolve benv a))))

   (printf "Tracing ~a  (EXPORT_DIR=~a)\n\n" name out)
   (define exit-code
     (run-task G name RT
               #:env (trace-env log (task-env out))
               #:label name))
   (printf "\n~a ~a — exit ~a\n\n" (if (zero? exit-code) "✓" "✗") name exit-code)

   (define-values (reads remarks swept?) (parse-trace-log log))
   ;; Two different silences, and conflating them misdiagnoses one of them. A
   ;; probe that never installed leaves no remarks at all (wrong runtime, no
   ;; sitecustomize on the path); an installed probe that observed nothing says
   ;; so, and THAT is a real answer about the task. Only the first is an error.
   (define installed? (or (not (null? remarks)) swept?))
   (when (and (null? reads) (not installed?))
     (eprintf "! no trace log was written — the probe did not install (is this a Python runtime?).\n")
     (exit 1))
   (when (null? reads)
     (eprintf "! the probe installed but observed no reads at all. That is an answer, not a\n")
     (eprintf "  failure: this task opened nothing outside the interpreter's own installation.\n")
     (for ([r (in-list remarks)]) (eprintf "  probe: ~a\n" r)))
   (define rep (build-trace-report name reads remarks swept? edge))
   (display (trace-report->string rep))
   ;; Exit non-zero on a finding, for the same reason --verify-edges does: a
   ;; check whose exit code is always 0 is a check nobody notices. A caller that
   ;; wants it advisory says `|| true' itself — policy at the caller.
   (exit (if (null? (trace-report-undeclared rep)) 0 1))]

  ;; --- execute an ordered plan (partial success) -------------------------
  [(eq? (mode) 'build)
   ;; st-3un: cleared first, so a build that stops anywhere short of its history
   ;; line leaves no report, which the caller reads as "nothing to mark, no basis"
   (when (report-dir) (clear-build-report! (report-dir)))
   (define-values (ordered pruned) (plan-for))
   (define to-run (plan-suffix ordered))
   ;; st-mxr.10: only a --build keeps the content hashes of directory artifacts'
   ;; files, and only with --reuse-dir-hashes does it use them instead of reading.
   ;; The other modes' env (benv) has no store, so they neither read nor write it.
   (define hash-store
     (make-dir-hash-store (build-path stelis-cache "dir-hashes")
                          #:reuse? (reuse-dir-hashes)))
   (define env
     (project-env (scratch-out-path) stelis-cache #:dir-hash-store hash-store))
   ;; st-6qc: refuse to build a plan whose file/dir outputs can't be verified.
   (check-output-paths-resolvable G to-run env)
   ;; st-hdm: and refuse if two 'dir artifacts claim the same root. Nesting is how
   ;; a carve-out is expressed; an exact collision means neither carves out the
   ;; other, so both would content-address the same bytes while both claimed to
   ;; produce them.
   (check-dir-extents G (lambda (a) (artifact-path a (scratch-out-path))))
   (define out (scratch-out))
   (printf "Building ~a — ~a task(s)~a  (EXPORT_DIR=~a)\n"
           (or name "the whole graph") (length to-run)
           (scope-note)
           out)
   (when (reuse-dir-hashes)
     (if (dir-hash-store-reuses? hash-store)
         (printf "Reusing stored content hashes for unchanged files of directory artifacts (--reuse-dir-hashes)\n")
         (printf "--reuse-dir-hashes: the kernel's boot id cannot be read here, so every file is read\n")))
   ;; st-mxr.1.1 (ADR 0018): a build that wants the lock this one holds asks for it
   ;; by creating this file; run-plan looks for it before each task's decision and
   ;; yields the rest of the plan. The engine never takes the lock itself — the
   ;; caller does — so the request is the whole protocol: the waiter creates it,
   ;; blocks on the lock, and removes it once it holds the lock. Honoring it removes
   ;; it too, so a request nobody is waiting on costs one yielded build, not every one.
   (define yield-file (build-path stelis-state "yield"))
   ;; build-timing: the bookkeeping after the last task, which no task's line covers.
   (define after-ms (make-hasheq))
   (define (after! phase thunk)
     (define t0 (current-inexact-monotonic-milliseconds))
     (begin0 (thunk)
             (hash-set! after-ms phase (- (current-inexact-monotonic-milliseconds) t0))))
   ;; build.rkt (st-0x1): the partial-task check, run-plan with its partial and
   ;; incremental hooks, and the history's record of the build — the same code the
   ;; property tests drive.
   (define-values (status records pruned-builds pruned-blocks)
     (build-plan! P G to-run RT
                  #:env (task-env out)
                  #:context env
                  #:state-dir stelis-state
                  #:target (or name 'all)
                  #:source-epoch (source-date-epoch)
                  #:yield? (lambda () (file-exists? yield-file))
                  #:timed after!))
   (define yielded (for/sum ([v (in-hash-values status)] #:when (eq? v 'yielded)) 1))
   (when (positive? yielded)
     (when (file-exists? yield-file) (delete-file yield-file))
     (printf "\n⏸ yielded with ~a task(s) left: another build asked for the lock. This build is recorded as far as it got; its caller reruns it (exit ~a).\n"
             yielded EXIT-YIELDED))
   (when (positive? pruned-builds)
     (let ([keep (project-history-retention P)])
       (printf "history: ~a build~a older than ~a days expired, ~a block~a removed\n"
               pruned-builds (if (= 1 pruned-builds) "" "s") (quotient keep 86400)
               pruned-blocks (if (= 1 pruned-blocks) "" "s"))))
   ;; A yielded build writes no report: it is not an answer about the target (the
   ;; target may be among the tasks left), and the caller's rerun writes its own.
   ;; A missing report is the cautious answer by design (st-3un).
   (when (and (report-dir) (zero? yielded))
     (write-build-report! (report-dir) stelis-state
                          (and name (hash-ref (graph-artifacts G) name #f) name)
                          #:keys-cover? (and name (keys-cover-changes? G name))))
   ;; st-9rf: refresh the operator build log AFTER the append, so the page
   ;; describes the build that just finished — records and all, failures
   ;; included (partial success is exactly what an operator page is for).
   (when (project-build-log-after-build? P)
     (after! 'build-log write-build-log!))
   (printf "⏱ after the tasks: ~a\n"
           (string-join
            (for/list ([phase (in-list '(history pruning build-log))]
                       #:when (hash-ref after-ms phase #f))
              (format "~a ~a s" phase (real->decimal-string (/ (hash-ref after-ms phase) 1000.0) 1)))
            " · "))
   (when (dir-hash-store-reuses? hash-store)
     (define reused (dir-hash-store-reused hash-store))
     (define read (dir-hash-store-read hash-store))
     (printf "⏱ files of directory artifacts: ~a stored hash~a reused, ~a file~a read\n"
             reused (if (= 1 reused) "" "es") read (if (= 1 read) "" "s")))
   ;; On a shared CPU what a build costs is CPU time, not wall time: the engine's
   ;; own, and every task process's (Racket reports reaped subprocesses' separately).
   (printf "⏱ CPU: engine ~a s · tasks ~a s\n"
           (real->decimal-string (/ (current-process-milliseconds) 1000.0) 1)
           (real->decimal-string (/ (current-process-milliseconds 'subprocesses) 1000.0) 1))
   ;; st-1hi.1: memory is what a machine is sized by, so say which task set this
   ;; build's peak, and the engine's own. The largest process the engine started
   ;; includes what no task line covers, such as the DuckDB launches that digest
   ;; relations while deciding.
   (let* ([top (for/fold ([best #f]) ([r (in-list records)] #:when (trace-record-peak r))
                 (if (or (not best)
                         (> (peak-kb (trace-record-peak r)) (peak-kb (trace-record-peak best))))
                     r best))]
          [mb (lambda (kb) (format "~a MB" (quotient (+ kb 512) 1024)))]
          [self (rusage-max-kb 'self)]
          [children (rusage-max-kb 'children)]
          [parts (filter values
                         (list (and top (format "largest task ~a, ~a" (trace-record-task top)
                                                (peak->string (trace-record-peak top))))
                               (and self (format "engine peak ~a" (mb self)))
                               (and children (positive? children)
                                    (format "largest process started ~a" (mb children)))))])
     (when (pair? parts) (printf "⏱ memory: ~a\n" (string-join parts " · "))))
   (define (tally s) (for/sum ([v (in-hash-values status)] #:when (eq? v s)) 1))
   (printf "\n— ~a ok · ~a cached · ~a failed · ~a skipped~a —\n"
           (tally 'ok) (tally 'cached) (tally 'failed) (tally 'skipped)
           (if (zero? yielded) "" (format " · ~a yielded" yielded)))
   (define db (build-path out "occurrences.db"))
   (when (file-exists? db) (printf "  ~a (~a bytes)\n" db (file-size db)))
   (exit (cond
           [(positive? yielded) EXIT-YIELDED]
           [(for/or ([v (in-hash-values status)]) (memq v '(failed skipped))) 1]
           [else 0]))]

  ;; --- determinism: build twice, compare hashes --------------------------
  [(eq? (mode) 'verify)
   ;; st-6qc: same guard as --build — the plan verify will run must have
   ;; verifiable file/dir outputs.
   (define-values (ordered _pruned) (plan G name #:first (first-tiers)))
   (define to-run (plan-suffix ordered))
   (check-output-paths-resolvable G to-run benv)
   ;; st-dtq (1): compare the TARGET's on-disk file/dir, not a hardcoded
   ;; occurrences.db. The basename is stable across export-dirs, so any resolvable
   ;; target (a file, or a 'dir tree — st-cly) gives it.
   (define target-path (artifact-path name (scratch-out-path)))
   (unless (path? target-path)
     (error 'stelis "--verify ~a: target has no resolvable path to compare" name))
   ;; A target that does NOT live under the export dir (the app bundle, st-hdm:
   ;; the site build writes it to _site/assets and EXPORT_DIR does not steer it)
   ;; must be compared where it actually is. Passing the basename would send the
   ;; harness looking inside the throwaway build dir, where nothing was written.
   (define export-relative?
     (let ([root (path->string (scratch-out-path))]
           [tgt  (path->string target-path)])
       (and (>= (string-length tgt) (string-length root))
            (string=? root (substring tgt 0 (string-length root))))))
   (define out-file
     (if export-relative?
         (path->string (file-name-from-path target-path))
         (path->string target-path)))
   ;; st-dtq (2): a --from suffix builds into a fresh dir that lacks the @export
   ;; inputs its scripts read from EXPORT_DIR. Seed each build with the suffix's
   ;; EXTERNAL inputs (produced outside the suffix), taken from the populated
   ;; scratch dir a prior --build/--run left behind — holding upstream fixed so we
   ;; measure the suffix's own determinism. (Full-plan --verify needs no seeding.)
   (define seed (verify-seeds G to-run (scratch-out-path)))
   ;; each build gets its own env, with its cache INSIDE that build's throwaway
   ;; dir — an in-process node needs an env to resolve paths at all (st-ozp), and
   ;; a shared cache would let build 2 skip and make the comparison vacuous.
   (exit (if (verify-determinism G name RT
                                 #:from (from-task)
                                 #:seed seed
                                 #:out-file out-file
                                 #:make-context
                                 (lambda (dir) (project-env dir (build-path dir ".cache")))
                                 #:extra-env
                                 (list (cons "SOURCE_DATE_EPOCH"
                                             (source-date-epoch))))
             0 1))]

  ;; --- do the declared edges match what the tasks actually do? -------------
  ;; st-8an. The other checks (build-graph's leaf/edge-name guards,
  ;; check-dir-extents) ask whether the graph is COHERENT. This is the only one
  ;; that asks whether it is TRUE: re-run each covered task in an EXPORT_DIR
  ;; seeded with ONLY its declared inputs, and see whether it still succeeds and
  ;; writes exactly what it said it would.
  ;;
  ;; Needs a reference build to seed from, so it is a POST-BUILD check — the
  ;; nightly is its intended home. Exits non-zero when an edge is wrong; a caller
  ;; that wants it advisory says so itself (`|| true`), because an exit code that
  ;; is always 0 is a check nobody notices.
  [(eq? (mode) 'verify-edges)
   (when name
     (error 'stelis "--verify-edges takes no <name>; it runs the covered task set"))
   (define reference (or (and (export-dir-arg) (string->path (export-dir-arg)))
                         (scratch-out-path)))
   (unless (directory-exists? reference)
     (error 'stelis
            (string-append
             "--verify-edges: no reference build at ~a\n"
             "  This check re-runs tasks against the @export copies a real build leaves\n"
             "  behind, so it has nothing to seed from. Run a build first, or point at\n"
             "  one with --export-dir.")
            reference))
   ;; Name what is NOT covered, in the same breath as the result. A harness over a
   ;; curated subset reads as coverage it does not have unless it says otherwise
   ;; (the cap is the project's edge-verify-tasks — for beeatlas, see
   ;; beeatlas-edge-verify-tasks's comment for why it is narrow).
   (define covered (list->seteq (project-edge-verify-tasks P)))
   (define candidates
     (sort (for/list ([(tn t) (in-hash (graph-tasks G))]
                      #:when (recipe? (task-invoke t))
                      #:when (for/or ([o (in-list (task-outputs t))])
                               (export-dir-artifact?
                                artifact-path o))
                      #:unless (set-member? covered tn))
       tn)
           symbol<?))
   (define clean? (verify-edges G (project-edge-verify-tasks P)
                                RT artifact-path reference))
   (unless (null? candidates)
     (printf "\nNOT COVERED — ~a task(s) this harness could verify but does not:\n  ~a\n"
             (length candidates) (string-join (map symbol->string candidates) " "))
     (printf "  Widen ~a's edge-verify-tasks by verifying one, not by adding a name.\n"
             (project-name P)))
   (exit (if clean? 0 1))]

  ;; --- why is NAME stale? (a task or an artifact) -------------------------
  ;; The subject scopes its own plan: an artifact's plan is its minimal
  ;; upstream, and the question is asked of its producer task; a task's plan
  ;; is the union of its outputs' upstream cones (so a multi-output task is
  ;; covered whole, not through an arbitrary first output).
  [(eq? (mode) 'why)
   (define-values (subject-task targets)
     (cond
       [(hash-ref (graph-tasks G) name #f)
        => (lambda (t)
             (when (null? (task-outputs t))
               (error 'stelis "--why ~a: task has no outputs to scope a plan by" name))
             (values name (task-outputs t)))]
       [(producer-of G name)
        => (lambda (p) (values p (list name)))]
       [(hash-ref (graph-artifacts G) name #f)
        (error 'stelis "--why ~a: an external input — no producing task, nothing to rebuild"
               name)]
       ;; a colon says they meant the per-key question, which lives on --history:
       ;; --why is the prospective family, --history the retrospective one. Say so
       ;; rather than letting it read as a typo.
       [(regexp-match #rx"^([^:]+):(.+)$" (symbol->string name))
        => (lambda (m)
             (error 'stelis
                    "--why ~a: a KEY is a retrospective question — try `--history ~a`"
                    name name))]
       [else
        (error 'stelis "--why ~a: no task or artifact by that name in the graph" name)]))
   (define required
     (for/fold ([s (set)]) ([a (in-list targets)])
       (set-union s (required-tasks G a))))
   (define to-run (plan-suffix (topo-sort G required #:first (first-tiers))))
   (unless (memq subject-task to-run)
     (error 'stelis "--why ~a: task ~a is not in the scope~a"
            name subject-task (scope-note)))
   (define exps (plan-explanations G to-run benv))
   (define thy (explanations->theory G exps))
   (define dec-of (for/hash ([e (in-list exps)])
                    (values (explanation-task e) (explanation-decision e))))
   (print-context-banner!)
   (unless (eq? subject-task name)
     (printf "~a is produced by ~a — asking about that task.\n\n" name subject-task))
   (if (datalog-stale? thy subject-task)
       (print-why-tree thy subject-task (lambda (t) (hash-ref dec-of t))
                       (make-reason->string G benv stelis-state))
       (printf "~a is NOT stale — ~a\n"
               subject-task (decision->string (hash-ref dec-of subject-task))))]

  ;; --- plan / dry-run for a target artifact ------------------------------
  [else
   (define-values (ordered pruned) (plan-for))
   (printf "Target: ~a\n\n" (or name "the whole graph (--all)"))
   (cond
     [(eq? (mode) 'explain)
      (print-context-banner!)
      (define to-run (plan-suffix ordered))
      (printf "Explain — ~a task(s)~a, in build order:\n"
              (length to-run) (scope-note))
      (printf "  ≡ skips · ≈ conditional (upstream reruns) · ▶ runs\n\n")
      (print-explanations (plan-explanations G to-run benv)
                          (make-reason->string G benv stelis-state))]
     [(eq? (mode) 'commands)
      (define to-run (plan-suffix ordered))
      (printf "Dry run — ~a command(s)~a, in build order (nothing executed):\n"
              (length to-run) (scope-note))
      (printf "  ≡ cached · ≈ conditional (upstream reruns) · ▶ would run\n\n")
      (print-plan-commands G to-run RT #:context benv)]
     [else
      (printf "Minimal upstream — ~a task(s)~a, in build order:\n"
              (length ordered)
              (if (null? (first-names))
                  ""
                  (format ", ~a first" (string-join (map symbol->string (first-names)) ", "))))
      (for ([t (in-list ordered)] [i (in-naturals 1)])
        (printf "  ~a. ~a  [~a]\n" i t (task-kind (hash-ref (graph-tasks G) t))))])
   (printf "\nPruned — ~a task(s) not upstream of ~a:\n  ~a\n"
           (set-count pruned) (or name "the target") (sort (set->list pruned) symbol<?))])
