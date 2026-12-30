#lang racket/base

;; Execution recipes and hermetic runtimes (slice 2 / st-d44.2).
;;
;; A task's reserved `invoke' slot (model.rkt) holds a `recipe': which hermetic
;; runtime to launch it in, plus the task-specific argv tail. The runtime itself
;; (the interpreter/env pin) is declared once and referenced by name, so the
;; interpreter pin (uv/3.14, beeatlas's .nvmrc node) is explicit metadata rather
;; than buried in a command string.
;;
;; 2a resolves recipes to commands and PRINTs them (a dry run); 2b (`run-task',
;; below) executes a recipe as a subprocess.

(require racket/list
         racket/string
         racket/system
         racket/file
         racket/path
         racket/port
         json
         "model.rkt"
         "cache.rkt"
         "trace.rkt"
         "written.rkt"
         "peak-memory.rkt"
         (only-in "fan-out-key.rkt" store-keyed? verify-store-keyed
                  fan-out-verdict-sound? fan-out-verdict-orphans))

(provide runtime runtime? runtime-name runtime-launch ; re-provided from model.rkt
         runtime-label runtime-identity
         (struct-out standalone-probe)
         make-runtime-identity-resolver
         recipe recipe? recipe-runtime recipe-args recipe-code ; (st-top: types
         derivation derivation? derivation-label     ;  moved there for cache.rkt;
         derivation-run derivation-code              ;  st-ozp likewise)
         (struct-out rule-check)
         (struct-out check-context)
         recipe->argv
         shell-quote
         print-plan-commands
         run-task
         prune-keys!
         blockers-of
         run-plan)

;; shell-quote : string -> string
;; POSIX single-quote an argv element so the printed dry-run command is
;; copy-paste runnable. (Execution in 2b uses argv directly and needs no quoting;
;; this is for honest display only.)
(define (shell-quote s)
  (if (regexp-match? #px"^[A-Za-z0-9_./:=-]+$" s)
      s
      (string-append "'" (string-replace s "'" "'\\''") "'")))

;; The `runtime' and `recipe' TYPES now live in model.rkt (st-top: the cache
;; layer content-addresses a recipe's code files, and exec.rkt requires cache.rkt,
;; so the types had to sit below both). Re-provided above; behavior stays here.

;; make-runtime-identity-resolver : (or/c (hash symbol -> runtime) #f)
;;   -> (symbol -> (or/c string #f))
;; The IO half of the runtime-identity observation (st-jkl) — the closure
;; injected as build-env's #:resolve-runtime-identity. Runs a runtime's declared
;; identity probe THROUGH its own launch prefix (so nvm sourcing, cwd, and the
;; warn-and-proceed fallback all apply — the probe sees exactly the interpreter
;; the tasks would get) and returns the trimmed stdout, or #f when the runtime
;; declares no probe or the probe fails to launch or exits non-zero. #f flows to
;; input-snapshot's 'inputs-unresolvable arm: a conservative forced run, never a
;; refusal — planning modes must stay total on hosts that cannot launch the
;; interpreter, and the task then fails at exec exactly where it does today.
;;
;; Memoized per resolver (= per build-env, in practice per process): sourcing
;; nvm costs real time, and N node tasks should pay it once, not N times. A #f
;; is memoized too — a host broken at snapshot time stays broken for the rest of
;; the plan, and retrying per task would turn one slow failure into N.
(define (make-runtime-identity-resolver runtimes)
  (define seen (make-hash))
  (lambda (name)
    (hash-ref! seen name
      (lambda ()
        (define rt (and runtimes (hash-ref runtimes name #f)))
        (define probe (and rt (runtime-identity rt)))
        (and probe
             (let* ([argv (if (standalone-probe? probe)
                              ;; full argv, INSTEAD of the launch (st-kbi): the
                              ;; launch prefix provisions, and planning must not
                              (standalone-probe-argv probe)
                              (append (runtime-launch rt) probe))]
                    [exe (find-executable-path (car argv))]
                    [out (open-output-string)])
               (and exe
                    (parameterize ([current-output-port out]
                                   [current-error-port (open-output-nowhere)]
                                   [current-input-port (open-input-string "")])
                      (zero? (apply system*/exit-code exe (cdr argv))))
                    (let ([v (string-trim (get-output-string out))])
                      (and (non-empty-string? v) v)))))))))

;; The `derivation' TYPE (st-ozp) — the third invoke variant — also lives in
;; model.rkt, for the same reason `recipe' does (cache.rkt content-addresses its
;; code). Re-provided above; its dispatch is in print-plan-commands and run-plan.
;;
;; An IN-PROCESS node (st-0vz): the "second Datalog application" runs a rule-set
;; as a build node instead of shelling out. Its invoke is a `rule-check' whose
;; `run' evaluates the rule (e.g. a Datalog data-quality check) in Racket and
;; returns a verdict. A #f verdict FAILS the node — so, positioned as a 'gate, it
;; blocks its downstream via the ordinary partial-success flow (blockers-of),
;; exactly like a subprocess gate that exits non-zero. This is the modality the
;; whole data-quality-Datalog line needs; the integrity gate is its first rule.
;;   label : string — short display tag (e.g. "integrity")
;;   run   : (check-context -> (values boolean string)) — verdict + a human note
(struct rule-check (label run) #:transparent)

;; What a rule node sees when it runs: the graph and its own task name, the
;; build-env (resolve-relation etc. — the current data), and the state-dir (where
;; the history it compares against lives). A rule reasons over data + memory; this
;; is the handle to both, kept off build-env so that value doesn't grow again.
(struct check-context (graph task env state-dir) #:transparent)

;; print-plan-commands : graph (listof symbol) (hash symbol->runtime)
;;   [#:context (or/c build-env? #f)] -> void
;; Dry run: print the exact ordered shell commands a plan would execute. Executes
;; nothing. When a build-env is supplied, annotate each task's predicted
;; disposition:
;;   ≡ cached      inputs unchanged AND no upstream reruns -> it will be skipped
;;   ≈ conditional currently a cache hit, but an upstream WILL rerun, so its
;;                 inputs may change: unknowable until that upstream actually runs
;;   ▶ would run   a genuine miss (or not content-addressable, e.g. ingestion/dbt)
;; Only the materialised frontier can be predicted exactly; the ≈ marks where
;; foreknowledge runs out (see the input-addressed vs early-cutoff distinction).
(define (print-plan-commands g ordered runtimes #:context [env #f])
  (define will-run (make-hash)) ; tasks predicted to run; seeds the frontier walk
  (define (upstream-runs? name)
    (pair? (producers-of-inputs g name (lambda (p) (hash-ref will-run p #f)))))
  (for ([name (in-list ordered)] [i (in-naturals 1)])
    (define t (hash-ref (graph-tasks g) name))
    (define rec (task-invoke t))
    (define hit?
      (and env (eq? 'skip (decision-verdict (task-decision g name env)))))
    (define cached?      (and hit? (not (upstream-runs? name))))
    (define conditional? (and hit? (upstream-runs? name)))
    (unless cached? (hash-set! will-run name #t)) ; conditional + miss both may run
    (define tag
      (cond [(not env)      ""]
            [cached?        "  ≡ cached"]
            [conditional?   "  ≈ conditional"]
            [else           "  ▶ would run"]))
    (cond
      [(rule-check? rec)
       (printf "~a. ~a  [rule: ~a]~a\n     (in-process rule — no command)\n"
               (~i i) name (rule-check-label rec) tag)]
      [(derivation? rec)
       (printf "~a. ~a  [derivation: ~a]~a\n     (in-process derivation — no command)\n"
               (~i i) name (derivation-label rec) tag)]
      [rec
       (define rt (hash-ref runtimes (recipe-runtime rec)))
       (printf "~a. ~a  [~a]~a\n     ~a\n"
               (~i i) name (runtime-label rt) tag
               (string-join (map shell-quote (recipe->argv rec runtimes)) " "))]
      [else
       (printf "~a. ~a  [no recipe]~a\n" (~i i) name tag)])))

;; right-pad a small index for tidy columns
(define (~i i) (let ([s (number->string i)]) (if (< i 10) (string-append " " s) s)))

;; run-task : graph symbol (hash symbol->runtime)
;;            #:env (listof (cons string string)) -> exact-integer
;; Execute a single task's recipe as a subprocess, inheriting stdio (basic
;; streaming; a proper streaming layer is st-d44.5). Returns the exit code.
;;
;; Extra env vars are injected into a COPY of the environment, so Stelis's own
;; environment is never mutated — the subprocess is the only thing that sees them.
;; (This is where secret injection will hook in later; for now it carries things
;; like EXPORT_DIR to steer output to an explicit destination.)
;; With #:label, the child's stdout/stderr are captured and each line re-emitted
;; prefixed with the label (streaming per-task observability, st-d44.5) — so in a
;; multi-task build you can tell which task produced which line. Without a label,
;; the child inherits our stdio directly (simplest; used by single --run).
;; #:rebuild-keys, when a non-empty list, requests a PARTIAL rebuild (st-pd1): the
;; keys are injected as STELIS_REBUILD_KEYS (newline-separated, since a key like a
;; canonical_name contains spaces). An exporter that honors the var emits only
;; those keys into the existing EXPORT_DIR (merge in place); one that ignores it
;; rebuilds fully — so this is an opt-in HINT, never a correctness dependency.
;; #:changed-inputs, when a list of artifact names, tells the task WHICH of its
;; declared inputs changed since its last recorded run (ADR 0015), as
;; STELIS_CHANGED_INPUTS (newline-separated). The contract it states: every other
;; input still has the content address that run read it at, and the outputs are as
;; that run left them (run-plan checks both before setting it), so the task may recompute only
;; the partition that reads a named input and replace that partition in place. The
;; same hint discipline: a task that ignores the variable recomputes everything.
(define (run-task g name runtimes #:env [extra-env '()] #:label [label #f]
                  #:rebuild-keys [rebuild-keys #f]
                  #:changed-inputs [changed-inputs #f]
                  #:on-peak [on-peak void])
  (define rec (task-invoke (hash-ref (graph-tasks g) name)))
  (unless rec (error 'run-task "task ~a has no recipe" name))
  (define argv (recipe->argv rec runtimes))
  (define exe (or (find-executable-path (car argv))
                  (error 'run-task "executable not found on PATH: ~a" (car argv))))
  ;; a list (even empty — a pure-retraction rebuild) requests partial mode; #f is a
  ;; full rebuild (the var stays unset).
  (define env*
    (let* ([e extra-env]
           [e (if (list? rebuild-keys)
                  (cons (cons "STELIS_REBUILD_KEYS" (string-join rebuild-keys "\n")) e)
                  e)]
           [e (if (list? changed-inputs)
                  (cons (cons "STELIS_CHANGED_INPUTS"
                              (string-join (map symbol->string changed-inputs) "\n"))
                        e)
                  e)])
      e))
  (flush-output) ; our buffered banner must land before the child's direct fd writes
  ;; Whatever the outcome, the task may have written its outputs, so a cached
  ;; observation of any of them is stale from here (written.rkt, st-ml9.6).
  (dynamic-wind
   void
   (lambda ()
     (parameterize ([current-environment-variables
                     (environment-variables-copy (current-environment-variables))])
       (for ([kv (in-list env*)])
         (putenv (car kv) (cdr kv)))
       (if label
           (run/streaming exe (cdr argv) label on-peak)
           (apply system*/exit-code exe (cdr argv)))))
   (lambda () (note-written! (task-outputs (hash-ref (graph-tasks g) name))))))

;; run/streaming : path (listof string) symbol (-> (or/c peak? #f) any) -> exact-integer
;; Run the command, prefixing each captured output line with `label'. stdout and
;; stderr are pumped by separate threads (so a chatty stream can't deadlock the
;; other), each line flushed as it arrives for real-time streaming. The process
;; tree's peak memory is measured while it runs (st-1hi.1) and handed to ON-PEAK.
(define (run/streaming exe args label on-peak)
  (define-values (sp out in err) (apply subprocess #f #f #f exe args))
  (close-output-port in) ; these tasks read no stdin
  (define prefix (format "  ~a │ " label))
  (define (pump port sink)
    (thread
     (lambda ()
       (let loop ()
         (define line (read-line port 'any)) ; 'any: also split dbt's \r progress
         (unless (eof-object? line)
           (fprintf sink "~a~a\n" prefix line)
           (flush-output sink)
           (loop))))))
  (define t-out (pump out (current-output-port)))
  (define t-err (pump err (current-error-port)))
  (define-values (status pk)
    (measure-subprocess sp (lambda () (subprocess-wait sp) (subprocess-status sp))))
  (on-peak pk)
  (thread-wait t-out)
  (thread-wait t-err)
  ;; The pumps read to end-of-file, but reaching it does not close a pipe: without
  ;; these, every task run leaves two descriptors open (st-ovu).
  (close-input-port out)
  (close-input-port err)
  status)

;; prune-keys! : path-string (listof string) -> void
;; The engine's half of a partial rebuild's RETRACTION (st-pd1): delete the files
;; for `removed' keys (relative paths under `dir'). An exporter told "rebuild keys
;; X" can't know key Z was removed, so the engine removes Z's file itself. Missing
;; files are a no-op (idempotent); other keys' files are untouched (the merge).
(define (prune-keys! dir removed)
  (for ([rel (in-list removed)])
    (define p (build-path dir rel))
    (when (file-exists? p) (delete-file p))))

;; keyed-dir-outputs : graph symbol build-env? -> (listof path-string)
;; The task's 'dir outputs that already exist on disk — where a partial rebuild
;; merges into and where retracted keys are pruned. Existence is all this asks;
;; whether the dir is a sound merge BASIS is prior-complete-build?'s question
;; (asked before the run — after a partial run the merged dir necessarily
;; differs from the receipt, and pruning must still find it).
(define (keyed-dir-outputs g name env)
  (for*/list ([out (in-list (task-outputs (hash-ref (graph-tasks g) name)))]
              [a (in-value (hash-ref (graph-artifacts g) out #f))]
              #:when (and a (eq? 'dir (artifact-kind a)))
              [p (in-value (and env (env-resolve env out)))]
              #:when (and p (directory-exists? p)))
    p))

;; prior-complete-build? : graph symbol build-env? -> boolean
;; The partial-rebuild precondition (st-243): a partial rebuild MERGES into the
;; task's existing 'dir output(s), so what's on disk must be a prior COMPLETE
;; build. Directory-exists is not that — an interrupted run or a hand-touched
;; tree also "exists", and merging a few keys into one silently yields an
;; incomplete set. The proof is the cache receipt: every 'dir output's CURRENT
;; tree digest must equal the digest the last clean run recorded
;; (cache-store!'s output-hashes). "Current" means made from each file's content as
;; read now, except in a build given --reuse-dir-hashes, where a file that `stat'
;; says has not changed counts with its stored hash (ADR 0005's 2026-12-29
;; amendment). No receipt, missing dir, or drifted content
;; -> #f, and the caller falls back to a full rebuild.
(define (prior-complete-build? g name env)
  (define dirs
    (for*/list ([out (in-list (task-outputs (hash-ref (graph-tasks g) name)))]
                [a (in-value (hash-ref (graph-artifacts g) out #f))]
                #:when (and a (eq? 'dir (artifact-kind a))))
      out))
  (and (pair? dirs)
       (let ([entry (read-cache-entry (build-env-cache-dir env) name)])
         (and entry
              (let ([recorded (hash-ref entry 'output-hashes '())]
                    [fresh (output-snapshot g name env)])
                (for/and ([out (in-list dirs)])
                  (define rec (assq out recorded))
                  (and rec (equal? rec (assq out fresh)))))))))

;; --- Ordered plan execution with partial success ----------------------------

;; blockers-of : graph symbol (hash symbol->symbol) -> (listof symbol)
;; The in-plan producers of `name's inputs that already finished with a non-'ok
;; status. Empty => the task may run. Pure — this is the partial-success core:
;; a failure blocks only its dependents, never independent tasks. Producers not
;; present in `status' are assumed already satisfied (e.g. skipped by --from).
(define (blockers-of g name status)
  (producers-of-inputs
   g name
   (lambda (p) (and (hash-has-key? status p)
                    (memq (hash-ref status p) '(failed skipped)))))) ; 'ok/'cached fine

;; boundary-receipt-path : build-env symbol -> path
;; Where a 'boundary loader is told (via STELIS_BOUNDARY_RECEIPT) to write its
;; source report (st-8bj). Under the derived, disposable cache dir — one file per
;; task, so concurrent boundaries never collide and a run's own report is isolated.
(define (boundary-receipt-path env name)
  (build-path (build-env-cache-dir env) "boundary" (format "~a.json" name)))

;; read-boundary-receipt : path -> (or/c source-report? #f)
;; The loader's report, parsed from the receipt it wrote, or #f when it wrote none
;; (re-ingested, or a loader that doesn't probe) or wrote something unparseable
;; (conservative: a malformed receipt is treated as "said nothing", never an error —
;; a boundary always runs regardless, so a bad receipt only costs the annotation).
;; Shape: {"unchanged": bool, "records": int|null, "since": string|null}. `unchanged'
;; is REQUIRED and must be a boolean (a receipt lacking it is malformed → #f); a
;; report present but not unchanged is a changed-source report (the loader ran and
;; re-ingested but chose to quantify it).
;; Third arm (st-ml9.9): {"unreachable": true, "error": string|null} — the loader
;; could not reach its source and left its outputs as they were. `unreachable'
;; takes precedence over `unchanged' when both are present, because a loader that
;; failed to fetch has NOT established the source is unchanged, whatever else it
;; wrote. The error text is capped: it rides every trace line and the build log.
;; Fourth arm (st-8wt): {"refused": true, "error": string|null} — the loader
;; reached its source, was offered a new version, and refused it by its own rule,
;; keeping what it held. Checked before `unreachable': a loader that refused did
;; reach its source, so a receipt claiming both is a refusal with a confused
;; loader, and the more specific claim stands.
(define RECEIPT-ERROR-CAP 300)
(define (read-boundary-receipt path)
  (define (capped-error j)
    (define err (hash-ref j 'error #f))
    (if (and (string? err) (> (string-length err) 0))
        (if (> (string-length err) RECEIPT-ERROR-CAP)
            (string-append (substring err 0 RECEIPT-ERROR-CAP) "…")
            err)
        "no error text given"))
  (and (file-exists? path)
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (define j (call-with-input-file path read-json))
         (and (hash? j)
              (cond
                [(eq? #t (hash-ref j 'refused #f))
                 (source-report #f #f #f (capped-error j) #t)]
                [(eq? #t (hash-ref j 'unreachable #f))
                 (source-report #f #f #f (capped-error j))]
                [(and (hash-has-key? j 'unchanged) (boolean? (hash-ref j 'unchanged)))
                 (define records (hash-ref j 'records #f))
                 (define since (hash-ref j 'since #f))
                 (source-report (hash-ref j 'unchanged)
                                (and (exact-nonnegative-integer? records) records)
                                (and (string? since) since))]
                [else #f])))))

;; timing->string : (hash symbol -> milliseconds) (or/c peak? #f) -> string
;; One task's phases, in the order they happen, each to a tenth of a second, and
;; the memory it took at its peak while running (st-1hi.1):
;; "deciding 0.4 s · running 2.1 s · observing 1.3 s · peak 412 MB". Deciding
;; includes settling whether a run may be partial. A phase that
;; didn't happen (a cached task neither runs nor is observed) is left out.
(define (timing->string timing [pk #f])
  (string-join
   (append
    (for/list ([phase (in-list '(deciding running observing))]
               #:when (hash-ref timing phase #f))
      (format "~a ~a s" phase (real->decimal-string (/ (hash-ref timing phase) 1000.0) 1)))
    (if pk (list (peak->string pk)) '()))
   " · "))

;; run-plan : graph (listof symbol) (hash symbol->runtime)
;;            #:env (listof (cons string string)) #:context (or/c build-env? #f)
;;            -> (values (hash symbol->symbol) (listof trace-record?))
;; Run tasks in the given (topological) order. A task whose in-plan producers all
;; succeeded runs; otherwise it is skipped (partial success). Returns each task's
;; final status ('ok | 'cached | 'failed | 'skipped | 'yielded), plus a trace-record
;; per task in build order, for the build trace (st-yg7.4).
;; With a #:context build-env, a task whose decision verdict is 'skip (inputs
;; unchanged, outputs present) is SKIPPED as 'cached. Tasks whose inputs aren't
;; fully content-addressable always run — their decision says why.
;; Early cutoff (st-8ig) needs no machinery here beyond observing it: each
;; task's decision is taken AFTER its upstreams ran, so a rerun that rebuilds
;; to identical content leaves downstream input hashes unchanged and they skip
;; as 'cached. What this loop adds is the receipt — after a run, the rebuilt
;; outputs are hashed and compared against the previous entry (the delta on
;; the trace record), so the cutoff point can be named, not just enjoyed.
;; #:rebuild-keys-of maps a task name to (rebuild-keys . removed-keys) to run it as
;; a PARTIAL rebuild (st-pd1), or #f for a normal full rebuild. The caller (which
;; owns the delta machinery) decides; the executor just honors it — injecting the
;; rebuild keys and, after a clean run, pruning the removed keys from the merged
;; 'dir output(s). Partial mode additionally requires prior-complete-build?
;; (st-243): the on-disk 'dir(s) must MATCH the last clean run's receipt, not
;; merely exist — anything else falls back to a full rebuild, and says so.
;; #:incremental? says which tasks are told their changed inputs (ADR 0015): one
;; that is, whose decision was 'input-changed and whose recorded outputs are intact
;; (recorded-outputs-intact?), runs with STELIS_CHANGED_INPUTS naming the inputs
;; the decision named; any other reason to run — code, recipe, a missing or stale
;; output, no receipt — is a full recompute, and the task is told nothing.
;; #:yield? is asked before each task's decision (st-mxr.1.1, ADR 0018): once it
;; answers true, that task and every one after it is YIELDED — recorded with
;; outcome 'yielded, no decision and no observation, nothing written — and the
;; plan ends. Another build is waiting for the lock this one holds, and between
;; two tasks is the one place it can be let go: every shared object (the snapshot
;; database, a directory mid-swap, the receipts) is quiescent there. The caller
;; owns the lock and reruns the yielded build afterwards; the engine only stops.
(define (run-plan g ordered runtimes
                  #:env [extra-env '()]
                  #:context [env #f]
                  #:state-dir [state-dir #f]
                  #:rebuild-keys-of [rebuild-keys-of (lambda (_) #f)]
                  #:incremental? [incremental? (lambda (_) #f)]
                  #:yield? [yield? (lambda () #f)])
  (define status (make-hash))
  (define records '())
  ;; a build starts with no held dir observations: between builds anything may write
  (note-build-start!)
  (reset-dir-observations!)
  ;; sticky: once asked to yield, the rest of the plan is yielded without asking again
  (define yielded? #f)
  (for ([name (in-list ordered)])
    (define t (hash-ref (graph-tasks g) name))
    (define blockers (blockers-of g name status))
    (unless yielded? (set! yielded? (and (yield?) #t)))
    ;; Where this task's wall time went (build-timing): deciding whether it runs
    ;; (addressing its inputs) and how much of it (st-mxr.7: a partial rebuild's
    ;; keys and merge basis), running it, and observing what it produced. Printed
    ;; with each task, so the build's own costs are visible beside its tasks'.
    (define timing (make-hasheq))
    (define (timed! phase thunk)
      (define t0 (current-inexact-monotonic-milliseconds))
      (begin0 (thunk)
              (hash-update! timing phase
                            (lambda (ms) (+ ms (- (current-inexact-monotonic-milliseconds) t0)))
                            0.0)))
    ;; the pre-run decision (recorded even for blocked tasks) and, when the
    ;; task is content-addressable, the snapshot to store after a clean run
    (define-values (dec snap)
      (timed! 'deciding
              (lambda () (if (and env (not yielded?)) (decision+snapshot g name env) (values #f #f)))))
    (define delta #f)
    ;; the observation (st-sds): each derived output's content hash after a run,
    ;; recorded on the trace so history projects an artifact→hash timeline. '()
    ;; unless the task actually (re)produced its outputs this build. The per-key
    ;; layer (st-6dv) rides alongside: (path→hash) pairs for each 'dir output.
    (define output-hashes '())
    (define output-key-hashes '())
    ;; the ingestion-boundary CRUD-snapshot (st-2k9): keyed STORE inputs this task
    ;; consumed, recorded when it actually ran (see the run branch). '() otherwise.
    (define input-key-hashes '())
    ;; a 'boundary loader's own source report (st-8bj), read from the receipt it
    ;; wrote after the run. #f unless this is a probing boundary that reported.
    ;; (Named `boundary-report', not `source-report', so it doesn't shadow the
    ;; struct constructor for the rest of the loop body.)
    (define boundary-report #f)
    ;; how much memory the task took at its peak while it ran (st-1hi.1); #f for
    ;; a task that did not run, or where nothing could be measured
    (define task-peak #f)
    ;; the previous entry, read BEFORE cache-store! overwrites it — the
    ;; comparison basis for the output delta. Read up front (cheap, and before
    ;; anything can run) so every producing arm shares one basis.
    (define prior (and env (not yielded?) (read-cache-entry (build-env-cache-dir env) name)))
    ;; observe-outputs! : -> void
    ;; The post-run bookkeeping every node that PRODUCED artifacts owes — whether
    ;; it shelled out or derived in-process (st-ozp). Hash the outputs at both
    ;; granularities (st-sds/st-6dv), snapshot keyed store inputs (st-2k9), write
    ;; the cache receipt, then compute and report the early-cutoff delta (st-8ig).
    ;; Going through here is what earns a new node kind cutoff, history, and
    ;; observations for free — a rule-check, having no file outputs, does not.
    (define (observe-outputs!) (timed! 'observing observe-outputs/untimed!))
    (define (observe-outputs/untimed!)
      (define-values (out-hashes out-keys) (output-snapshot+keys g name env))
      (set! output-hashes out-hashes)
      (set! output-key-hashes out-keys)
      ;; snapshot the store input's per-key map at the same point the outputs
      ;; are observed — the store is read-only during the build, so this is its
      ;; state for this build (st-2k9).
      (set! input-key-hashes (input-store-snapshot g name env))
      (cache-store! (build-env-cache-dir env) name snap
                    (env-output-paths env t) out-hashes)
      (set! delta (compare-outputs prior out-hashes))
      (when delta
        (case (output-delta-status delta)
          [(identical)
           (printf "  ≡ outputs identical to last build — early cutoff: downstream sees unchanged inputs\n")]
          [(changed)
           (printf "  ± outputs changed: ~a\n"
                   (string-join (map symbol->string (output-delta-details delta)) ", "))])))
    (define outcome
      (cond
        [yielded?
         (printf "\n⏸ ~a — yielded (another build is waiting for the lock)\n" name)
         'yielded]
        [(pair? blockers)
         (printf "\n⊘ ~a — skipped (blocked by ~a)\n"
                 name (string-join (map symbol->string blockers) ", "))
         'skipped]
        [(and dec (eq? 'skip (decision-verdict dec)))
         (printf "\n≡ ~a — cached (inputs unchanged)\n" name)
         'cached]
        ;; an in-process rule node (st-0vz): evaluate the rule, no subprocess.
        ;; A gate producing a token has no file outputs to hash, but we still
        ;; store its input snapshot so an unchanged relation cache-skips the
        ;; check next build (an unchanged relation cannot be anomalous vs. its
        ;; own last observation).
        [(rule-check? (task-invoke t))
         (define rc (task-invoke t))
         (printf "\n▶ ~a  [rule: ~a]\n" name (rule-check-label rc))
         (flush-output)
         (define-values (ok+note pk)
           (timed! 'running
                   (lambda ()
                     (measure-in-process
                      (lambda ()
                        (call-with-values
                         (lambda () ((rule-check-run rc) (check-context g name env state-dir)))
                         list))))))
         (set! task-peak pk)
         (define ok? (car ok+note))
         (define note (cadr ok+note))
         (printf "~a ~a — ~a\n" (if ok? "✓" "✗") name note)
         (when (and ok? env)
           (cache-store! (build-env-cache-dir env) name snap
                         (env-output-paths env t) '()))
         (if ok? 'ok 'failed)]
        ;; an in-process DERIVATION (st-ozp): the rule runs here and WRITES the
        ;; task's outputs, so unlike a rule-check it goes through the full
        ;; producing-node bookkeeping — its artifact is observed, receipted, and
        ;; cutoff-compared exactly like a subprocess's would be. The engine does
        ;; not care that the transform happens to live inside it.
        [(derivation? (task-invoke t))
         (define d (task-invoke t))
         (printf "\n▶ ~a  [derivation: ~a]\n" name (derivation-label d))
         (flush-output)
         (define-values (ok+note pk)
           (timed! 'running
                   (lambda ()
                     (measure-in-process
                      (lambda ()
                        (dynamic-wind
                         void
                         (lambda ()
                           (call-with-values
                            (lambda () ((derivation-run d) (check-context g name env state-dir)))
                            list))
                         (lambda () (note-written! (task-outputs t)))))))))
         (set! task-peak pk)
         (define ok? (car ok+note))
         (define note (cadr ok+note))
         (printf "~a ~a — ~a\n" (if ok? "✓" "✗") name note)
         (when (and ok? env) (observe-outputs!))
         (if ok? 'ok 'failed)]
        [else
         (define rt (hash-ref runtimes (recipe-runtime (task-invoke t))))
         (printf "\n▶ ~a  [~a]\n" name (runtime-label rt))
         ;; flushed now, as run-task flushes at launch: what follows can take seconds
         (flush-output)
         ;; partial rebuild (st-pd1): the caller's (rebuild . removed) for this task,
         ;; or #f for a full rebuild. Only honored on a verified merge basis (st-243).
         ;; Both calls read files (the second hashes every file of the 'dir
         ;; outputs), so they count as deciding (st-mxr.7).
         (define rk-wanted (timed! 'deciding (lambda () (and env (rebuild-keys-of name)))))
         (define rk (and rk-wanted
                         (timed! 'deciding (lambda () (prior-complete-build? g name env)))
                         rk-wanted))
         (cond
           [rk
            (printf "  ⇒ partial: rebuilding ~a key(s)~a\n"
                    (length (car rk))
                    (if (pair? (cdr rk)) (format ", pruning ~a" (length (cdr rk))) ""))]
           [rk-wanted
            (printf "  ⇒ full rebuild: prior 'dir output missing or ≠ its last receipt\n")])
         ;; changed inputs (ADR 0015): named only when the run is FOR changed inputs
         ;; and the outputs are the last clean run's; the decision's details are the
         ;; sorted names of the inputs whose address moved.
         (define ci-wanted (and env dec (incremental? name)
                                (eq? (decision-reason dec) 'input-changed)))
         (define changed-inputs
           (and ci-wanted (recorded-outputs-intact? g name env) (decision-details dec)))
         (cond
           [changed-inputs
            (printf "  ⇒ incremental: ~a input(s) changed: ~a\n"
                    (length changed-inputs) (string-join (map symbol->string changed-inputs) ", "))]
           [ci-wanted
            (printf "  ⇒ full recompute: an output is missing or ≠ its last receipt\n")])
         ;; a probing boundary (st-8bj) may report its source unchanged instead of
         ;; re-ingesting. Hand it a fresh receipt path via env and clear any stale
         ;; one first, so we never misread a prior run's report as this run's.
         (define receipt (and env (eq? (task-kind t) 'boundary)
                              (boundary-receipt-path env name)))
         (when receipt
           (delete-directory/files receipt #:must-exist? #f)
           (make-directory* (path-only receipt)))
         (define run-env
           (if receipt
               (cons (cons "STELIS_BOUNDARY_RECEIPT" (path->string receipt)) extra-env)
               extra-env))
         (define code (timed! 'running
                              (lambda ()
                                (run-task g name runtimes #:env run-env #:label name
                                          #:changed-inputs changed-inputs
                                          #:rebuild-keys (and rk (car rk))
                                          #:on-peak (lambda (pk) (set! task-peak pk))))))
         (define ok? (zero? code))
         (printf "~a ~a — exit ~a\n" (if ok? "✓" "✗") name code)
         ;; the loader's source report (st-8bj), read whether or not there are
         ;; hashable outputs — a short-circuited boundary leaves outputs untouched,
         ;; so output-delta alone can't tell "reran, unchanged bytes" from "probed,
         ;; source unchanged, skipped ingestion". Read on any clean run (a receipt is
         ;; only ever there for a probing boundary).
         (when (and ok? receipt)
           (set! boundary-report (read-boundary-receipt receipt))
           ;; a terse live headline, in the same register as the early-cutoff line
           ;; above; the quantified detail (records/since) rides the trace and shows
           ;; in --explain --last, so it is not re-derived here (no divergent prose).
           ;; The plain arms say what the loader reported, not what it did (st-as0).
           (when boundary-report
             (printf "  ~a ~a\n"
                     (if (source-report-error boundary-report) "⚠" "↺")
                     (cond
                       [(source-report-refused? boundary-report)
                        "source changed, but refused by the loader — kept the last good copy"]
                       [(source-report-error boundary-report)
                        "source unreachable — kept the last good copy"]
                       [(source-report-unchanged? boundary-report)
                        "loader reports its source unchanged"]
                       [else "loader reports its source changed"]))))
         (when (and ok? env)
           ;; retract removed keys from the merged 'dir(s) before observing, so the
           ;; recorded per-key map reflects the pruned set.
           (when rk
             (for ([d (in-list (keyed-dir-outputs g name env))])
               (prune-keys! d (cdr rk)))))
         ;; A store-keyed 'dir is held to its keyset after every run (st-243's gate,
         ;; run here since st-6d2.2): its files must be exactly the keys of the
         ;; input it is keyed on. The key the engine computes and the grouping the
         ;; task writes by are two copies of one rule, and this is what catches them
         ;; drifting apart. After a PARTIAL run a mismatch is a failure — the keys
         ;; the engine named and pruned were the wrong ones, and the directory is now
         ;; neither the old set nor the new; after a full run the set is at least the
         ;; task's own, so the mismatch is reported and the run stands.
         (define unsound
           (and ok? env
                (for*/list ([out (in-list (task-outputs t))]
                            [a (in-value (hash-ref (graph-artifacts g) out #f))]
                            #:when (and a (eq? 'dir (artifact-kind a)) (store-keyed? (artifact-keyed-by a)))
                            [dir (in-value (env-resolve env out))]
                            #:when (and dir (directory-exists? dir))
                            [v (in-value (verify-store-keyed (artifact-keyed-by a) dir
                                                             (build-env-resolve-store-keys env)))]
                            #:unless (fan-out-verdict-sound? v))
                  (cons out (fan-out-verdict-orphans v)))))
         (define identity-ok?
           (cond
             [(or (not unsound) (null? unsound)) #t]
             [else
              (for ([u (in-list unsound)])
                (printf "  ~a ~a is not the keyset of its store: ~a~a\n"
                        (if rk "✗" "⚠") (car u)
                        (string-join (take (cdr u) (min 5 (length (cdr u)))) ", ")
                        (if (> (length (cdr u)) 5) (format ", …(+~a more)" (- (length (cdr u)) 5)) "")))
              (when rk (printf "  ✗ a partial rebuild pruned and wrote by a key the task does not group by; failing\n"))
              (not rk)]))
         (when (and ok? env identity-ok?)
           (observe-outputs!))
         (if (and ok? identity-ok?) 'ok 'failed)]))
    (unless yielded? (printf "  ⏱ ~a\n" (timing->string timing task-peak)))
    ;; Stelis's own lines are block-buffered when the build's output is not a
    ;; terminal (a log), so a line would otherwise surface only when the next task
    ;; launches, stamped with that later time.
    (flush-output)
    (hash-set! status name outcome)
    (set! records
          (cons (trace-record name dec snap outcome blockers delta
                              output-hashes output-key-hashes input-key-hashes
                              boundary-report task-peak)
                records)))
  (values status (reverse records)))
