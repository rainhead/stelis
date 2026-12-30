#lang racket/base

;; THE SOUNDNESS PROPERTY (st-0x1): an incremental build leaves exactly what a
;; from-scratch build of the same inputs would, and records it the same way.
;;
;; Three bugs broke this before it was written down, each found by review rather
;; than a test: st-243 (a partial run merged into an output directory that no
;; longer matched its receipt), st-6d2.2 (a partial run's delta was taken from the
;; input's newest map, not the one the task last consumed) and st-d9r (a change to
;; an input without keys was ignored when a keyed input changed in the same
;; build). Each left a stale output that the build reported as current, so it
;; never repaired itself. soundness-mutants-test.rkt puts each one back and
;; requires this test to fail.
;;
;; HOW. Five small graphs ("shapes") of /bin/sh tasks, each a deterministic
;; function of its inputs, key by key. For each shape, every sequence of up to
;; STELIS_SOUNDNESS_DEPTH changes (default 2) is walked depth first from a first
;; full build: edits to keyed and unkeyed inputs, recipe changes, an input edge
;; added, a task that fails after writing one key, a build that yields, an output
;; directory tampered with or deleted, the cache or the history deleted. After
;; every build:
;;   - each task that ran or was cached has outputs byte-identical to a
;;     from-scratch build of the same inputs and graph, in a fresh state dir;
;;   - after a clean build, each task's cache entry records the same input and
;;     output addresses as the from-scratch build's;
;;   - at the end of each sequence, one more build runs nothing (after one clean
;;     build if the last one failed or yielded).
;; Exhaustive, and by iterative deepening (every sequence of one change, then of
;; two), so the first failure reported is a shortest one. It stops the walk.
;;
;; A TEST THAT NEVER RUNS PARTIALLY PROVES NOTHING. A partial run needs a project
;; listing, an 'input-changed decision, a delta with a recorded basis and an
;; intact output, and any gap silently gives a full run, which always passes.
;; Every task logs how it was run; the walk must see partial and incremental runs
;; in the shapes built to have them.
;;
;; THE TASK CONTRACT, which the property depends on. A keyed task's output key k
;; depends on key k of each keyed input and on all of each unkeyed input, and on
;; nothing else, so st-d9r is visible. Under STELIS_REBUILD_KEYS it rewrites only
;; those keys, deleting the output of a key no input has any more (the reader
;; arm hands a removed key back as a key to rebuild); otherwise it rewrites the
;; whole directory. An incremental task writes one file per input and under
;; STELIS_CHANGED_INPUTS rewrites only those. No task is both (no project does it).
;; A task fails, after writing one key, when $FAILDIR/<task> exists: the failure
;; is outside its input address, as a transient one is.
;;
;; THE SECOND WALK (st-mxr.10) is the same walk over builds that reuse stored
;; content hashes for the files of directories (--reuse-dir-hashes), to
;; STELIS_SOUNDNESS_REUSE_DEPTH changes (default 1; 0 skips it). The from-scratch
;; builds read every file. Its clock stands an hour ahead, so every stored hash is
;; old enough to reuse, and each restored state is hashed again before the next
;; change, so that only what the change touches differs from the store.
;;
;; NOT COVERED: a task that is dishonest about its keys (one that mishandles
;; STELIS_REBUILD_KEYS, or groups by another key than the engine computes). That
;; is st-1c6's production audit and store-keyed-gate-test.rkt's job.

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/set
         racket/port
         racket/string
         "model.rkt"
         "project.rkt"
         "cache.rkt"
         "exec.rkt"
         "fan-out-key.rkt"
         "build.rkt"
         "dir-hash-store.rkt")

(define DEPTH
  (let ([v (getenv "STELIS_SOUNDNESS_DEPTH")])
    (or (and v (string->number v)) 2)))
(define REUSE-DEPTH
  (let ([v (getenv "STELIS_SOUNDNESS_REUSE_DEPTH")])
    (or (and v (string->number v)) 1)))
(define SHAPES
  (let ([v (getenv "STELIS_SOUNDNESS_SHAPES")])
    (and v (map string->symbol (string-split v ",")))))

(define root (make-temporary-file "stelis-soundness-~a" 'directory))
(define up (build-path root "up"))          ; upstream inputs, shared by every build
(define faildir (build-path root "fail"))   ; $FAILDIR/<task>: fail this build
(define live (build-path root "live"))      ; the build under test
(define (live-export) (build-path live "export"))
(define (live-state) (build-path live "state"))
(define (live-log) (build-path live "log"))

;; --- reusing stored hashes (the second walk) -------------------------------------
(define reusing? #f)                    ; which walk this is
(define reused-hashes 0)                ; stored hashes its builds reused
(define (live-store #:reuse? reuse?)
  (make-dir-hash-store (build-path (live-state) "cache" "dir-hashes")
                       #:reuse? reuse? #:boot-id "soundness"
                       #:clock (lambda ()
                                 (+ (* (floor (inexact->exact (current-inexact-milliseconds)))
                                       1000000)
                                    3600000000000))))
;; hash every directory the live build reads or wrote, as they stand, then wait
;; out a tick of the kernel's clock, which the margin would cover
(define (age-the-store!)
  (define store (live-store #:reuse? #f))
  (define (dirs-under p)
    (if (directory-exists? p)
        (filter directory-exists? (directory-list p #:build? #t))
        '()))
  (for ([d (in-list (append (dirs-under up) (dirs-under (live-export))))])
    (void (stored-tree-hashes store d)))
  (sleep 0.03))

;; --- the tasks' scripts ----------------------------------------------------------

;; a path expression for the script: upstream inputs are absolute, derived ones
;; live under $EXPORT_DIR so the live and from-scratch builds each use their own
(define (q s) (string-append "\"" s "\""))
(define (up-path name) (path->string (build-path up (symbol->string name))))
(define (derived-path name) (string-append "$EXPORT_DIR/" (symbol->string name)))

;; keyed-script : symbol string (listof string) (or/c string #f) (listof string)
;;                string exact-integer -> string
(define (keyed-script task out keyed store unkeyed suffix version)
  (define dirs (string-join (map q keyed) " "))
  (string-append
   "T=" (symbol->string task) "; OUT=" (q out) "\n"
   "log() { printf '%s %s\\n' \"$T\" \"$1\" >> \"$LOG\"; }\n"
   "if [ -n \"${STELIS_REBUILD_KEYS+set}\" ]; then\n"
   "  log \"partial:$(printf '%s' \"$STELIS_REBUILD_KEYS\" | tr '\\n' ',')\"\n"
   "  keys=\"$STELIS_REBUILD_KEYS\"\n"
   "else\n"
   "  log full; rm -rf \"$OUT\"\n"
   "  keys=$( { for D in " (if (null? keyed) "" dirs) "; do [ -d \"$D\" ] && ls \"$D\"; done; "
   (if store (string-append "[ -f " (q store) " ] && sed 's/=.*//' " (q store) "; ") "")
   "} | sort -u)\n"
   "fi\n"
   "mkdir -p \"$OUT\"\n"
   "printf '%s\\n' \"$keys\" | while IFS= read -r k; do\n"
   "  [ -n \"$k\" ] || continue\n"
   "  present=0; v=" (number->string version) "\n"
   (if (null? keyed) ""
       (string-append
        "  for D in " dirs "; do if [ -f \"$D/$k\" ]; then present=1; v=\"$v|$(cat \"$D/$k\")\"; else v=\"$v|-\"; fi; done\n"))
   (if store
       (string-append
        "  line=$(grep \"^$k=\" " (q store) "); if [ -n \"$line\" ]; then present=1; v=\"$v|${line#*=}\"; fi\n")
       "")
   (string-append*
    (for/list ([f (in-list unkeyed)])
      (string-append "  v=\"$v|$(cat " (q f) ")\"\n")))
   "  if [ $present = 1 ]; then printf '%s' \"$v\" > \"$OUT/$k" suffix "\"; else rm -f \"$OUT/$k" suffix "\"; fi\n"
   "  if [ -e \"$FAILDIR/$T\" ]; then exit 1; fi\n"
   "done || exit 1\n"
   "if [ -e \"$FAILDIR/$T\" ]; then exit 1; fi\n"))

;; incremental-script : symbol string (listof symbol) exact-integer -> string
;; One output file per (upstream, unkeyed) input, named for the input.
(define (incremental-script task out inputs version)
  (string-append
   "T=" (symbol->string task) "; OUT=" (q out) "\n"
   "log() { printf '%s %s\\n' \"$T\" \"$1\" >> \"$LOG\"; }\n"
   "if [ -n \"${STELIS_CHANGED_INPUTS+set}\" ]; then\n"
   "  log \"incremental:$(printf '%s' \"$STELIS_CHANGED_INPUTS\" | tr '\\n' ',')\"\n"
   "  names=\"$STELIS_CHANGED_INPUTS\"\n"
   "else\n"
   "  log full; rm -rf \"$OUT\"\n"
   "  names='" (string-join (map symbol->string inputs) "\n") "'\n"
   "fi\n"
   "mkdir -p \"$OUT\"\n"
   "for n in $names; do\n"
   "  printf '%s|%s' " (number->string version) " \"$(cat \"" (path->string up) "/$n\")\" > \"$OUT/$n\"\n"
   "  if [ -e \"$FAILDIR/$T\" ]; then exit 1; fi\n"
   "done\n"))

(define runtimes (hash 'sh (runtime 'sh '("/bin/sh" "-c") "sh")))
(define (sh-task name inputs outputs script)
  (make-task name 'transform #:inputs inputs #:outputs outputs
             #:invoke (recipe 'sh (list script))))

;; --- the shapes ------------------------------------------------------------------
;; A graph state is an immutable hash: 'v -> (hash task -> recipe version), and
;; 'edge -> whether the extra input edge has been added. A shape builds its graph
;; from it, and names its upstream world, its partial and incremental tasks, its
;; final output (what the tamper changes touch) and its changes.

(struct shape (name init-world make-graph partial incremental final changes))

(define (ver gs task) (hash-ref (hash-ref gs 'v) task 0))

;; the upstream world
(define (put! rel v) (let ([p (build-path up rel)]) (make-directory* (path-only p)) (display-to-file v p #:exists 'replace)))
(define (keys-of dir) (let ([p (build-path up dir)])
                        (if (directory-exists? p) (sort (map path->string (directory-list p)) string<?) '())))
(define (store-lines) (let ([p (build-path up "store")])
                        (if (file-exists? p) (filter (lambda (l) (> (string-length l) 0)) (file->lines p)) '())))
(define (write-store! lines) (display-lines-to-file lines (build-path up "store") #:exists 'replace))

;; resolve-store-keys: the store's (key . "value:1") map, sorted
(define (store-keys a)
  (and (eq? a 'store)
       (file-exists? (build-path up "store"))
       (sort (for/list ([l (in-list (store-lines))])
               (define kv (string-split l "="))
               (cons (car kv) (string-append (cadr kv) ":1")))
             string<? #:key car)))

;; --- changes ---------------------------------------------------------------------
;; A change is a name and a procedure from a graph state to a graph state and
;; options for the build ('yield-after: yield before the nth task's decision).
;; Content is made unique by a counter, so every edit really changes something.
(struct change (name apply))
(define counter 0)
(define (fresh-value) (set! counter (add1 counter)) (format "x~a" counter))
(define (no-opts gs) (values gs (hash)))

(define (edit-key dir key)
  (change (format "edit ~a/~a" dir key)
          (lambda (gs) (put! (build-path dir key) (fresh-value)) (no-opts gs))))
(define (add-key dir)
  (change (format "add a key to ~a" dir)
          (lambda (gs) (put! (build-path dir (string-append "n" (fresh-value))) (fresh-value)) (no-opts gs))))
(define (remove-key dir)
  (change (format "remove ~a's first key" dir)
          (lambda (gs)
            (define ks (keys-of dir))
            (unless (null? ks) (delete-file (build-path up dir (car ks))))
            (no-opts gs))))
(define (edit-file f)
  (change (format "edit ~a" f) (lambda (gs) (put! f (fresh-value)) (no-opts gs))))
(define (edit-store-key i)
  (change (format "edit store key ~a" i)
          (lambda (gs)
            (define ls (store-lines))
            (when (< i (length ls))
              (define k (car (string-split (list-ref ls i) "=")))
              (write-store! (list-set ls i (string-append k "=" (fresh-value)))))
            (no-opts gs))))
(define add-store-key
  (change "add a store key"
          (lambda (gs)
            (write-store! (sort (append (store-lines) (list (string-append "n" (fresh-value) "=" (fresh-value)))) string<?))
            (no-opts gs))))
(define remove-store-key
  (change "remove the store's first key"
          (lambda (gs) (let ([ls (store-lines)]) (unless (null? ls) (write-store! (cdr ls)))) (no-opts gs))))
(define (bump task)
  (change (format "change ~a's recipe" task)
          (lambda (gs)
            (values (hash-set gs 'v (hash-update (hash-ref gs 'v) task add1 0)) (hash)))))
(define add-edge
  (change "add an input edge" (lambda (gs) (values (hash-set gs 'edge #t) (hash)))))
(define (fail task)
  (change (format "~a fails" task)
          (lambda (gs) (make-directory* faildir) (display-to-file "" (build-path faildir (symbol->string task)) #:exists 'replace) (no-opts gs))))
(define (yield-after n)
  (change (format "yield after ~a task(s)" n) (lambda (gs) (values gs (hash 'yield-after n)))))
(define (tamper out)
  (change (format "hand-edit a file in ~a" out)
          (lambda (gs)
            (define d (build-path (live-export) (symbol->string out)))
            (define fs (if (directory-exists? d) (sort (map path->string (directory-list d)) string<?) '()))
            (if (null? fs)
                (when (directory-exists? d) (display-to-file "stray" (build-path d "stray")))
                (display-to-file "hand-edited" (build-path d (car fs)) #:exists 'replace))
            (no-opts gs))))
(define (stray out)
  (change (format "add a stray file to ~a" out)
          (lambda (gs)
            (define d (build-path (live-export) (symbol->string out)))
            (when (directory-exists? d) (display-to-file "stray" (build-path d "zz-stray") #:exists 'replace))
            (no-opts gs))))
(define (delete-out out)
  (change (format "delete ~a" out)
          (lambda (gs) (delete-directory/files (build-path (live-export) (symbol->string out)) #:must-exist? #f) (no-opts gs))))
(define drop-cache
  (change "delete the cache" (lambda (gs) (delete-directory/files (build-path (live-state) "cache") #:must-exist? #f) (no-opts gs))))
(define drop-history
  (change "delete the history, keep the cache"
          (lambda (gs)
            (when (directory-exists? (live-state))
              (for ([f (in-list (directory-list (live-state)))]
                    #:unless (equal? (path->string f) "cache"))
                (delete-directory/files (build-path (live-state) f))))
            (no-opts gs))))
(define (both . cs)
  (change (string-join (map change-name cs) " + ")
          (lambda (gs)
            (for/fold ([gs gs] [opts (hash)]) ([c (in-list cs)])
              (define-values (gs2 o2) ((change-apply c) gs))
              (values gs2 (for/fold ([o opts]) ([(k v) (in-hash o2)]) (hash-set o k v)))))))

;; --- the five shapes -------------------------------------------------------------

(define (art name kind) (make-artifact name kind #:provenance (if (memq name '(raw mask mask2 store m1 m2)) 'upstream 'derived)))

(define keyed+unkeyed
  ;; raw (keyed) and mask (unkeyed) -> day (partial) -> out. The st-d9r shape.
  (shape 'keyed+unkeyed
         (lambda () (put! "raw/a" "A") (put! "raw/b" "B") (put! "raw/c" "C") (put! "mask" "M") (put! "mask2" "M2"))
         (lambda (gs)
           (define unkeyed (if (hash-ref gs 'edge #f) '(mask mask2) '(mask)))
           (build-graph
            (list (sh-task 'day (cons 'raw unkeyed) '(out)
                           (keyed-script 'day (derived-path 'out) (list (up-path 'raw)) #f
                                         (map up-path unkeyed) "" (ver gs 'day))))
            (list (art 'raw 'dir) (art 'mask 'file) (art 'mask2 'file) (art 'out 'dir))))
         '(day) '() 'out
         (list (edit-key "raw" "a") (add-key "raw") (remove-key "raw") (edit-file "mask")
               (both (edit-key "raw" "a") (edit-file "mask"))
               (both (edit-key "raw" "a") (edit-key "raw" "b"))
               (both (bump 'day) (edit-key "raw" "a"))
               (both add-edge (edit-key "raw" "a"))
               (both (fail 'day) (edit-key "raw" "b"))
               (tamper 'out) (stray 'out) (delete-out 'out) drop-cache drop-history)))

(define producer+consumer
  ;; raw -> mk -> days -> day (partial, also reads mask) -> out. The st-6d2.2
  ;; shape: the producer runs, the consumer fails, the producer's keys move again.
  (shape 'producer+consumer
         (lambda () (put! "raw/a" "A") (put! "raw/b" "B") (put! "raw/c" "C") (put! "mask" "M"))
         (lambda (gs)
           (build-graph
            (list (sh-task 'mk '(raw) '(days)
                           (keyed-script 'mk (derived-path 'days) (list (up-path 'raw)) #f '() "" (ver gs 'mk)))
                  (sh-task 'day '(days mask) '(out)
                           (keyed-script 'day (derived-path 'out) (list (derived-path 'days)) #f
                                         (list (up-path 'mask)) "" (ver gs 'day))))
            (list (art 'raw 'dir) (art 'mask 'file) (art 'days 'dir) (art 'out 'dir))))
         '(day) '() 'out
         (list (edit-key "raw" "a") (remove-key "raw") (edit-file "mask")
               (both (edit-key "raw" "a") (edit-file "mask"))
               (both (fail 'day) (edit-key "raw" "b"))
               (both (yield-after 1) (edit-key "raw" "b"))
               (both (bump 'mk) (edit-key "raw" "a"))
               (tamper 'out) (delete-out 'days) drop-cache)))

(define store
  ;; store (a keyed file) and mask -> harvest (partial) -> notes, whose files are
  ;; exactly the store's keys (store-keyed): the identity arm, where a removed key
  ;; is pruned by the engine rather than rebuilt. beeatlas's notes-harvest shape.
  (shape 'store
         (lambda () (write-store! '("a=A" "b=B" "c=C")) (put! "mask" "M"))
         (lambda (gs)
           (build-graph
            (list (sh-task 'harvest '(store mask) '(notes)
                           (keyed-script 'harvest (derived-path 'notes) '() (up-path 'store)
                                         (list (up-path 'mask)) ".json" (ver gs 'harvest))))
            (list (art 'store 'file) (art 'mask 'file)
                  (make-artifact 'notes 'dir #:keyed-by (store-keyed 'store "{}.json")))))
         '(harvest) '() 'notes
         (list (edit-store-key 0) add-store-key remove-store-key (edit-file "mask")
               (both (edit-store-key 0) (edit-file "mask"))
               (both (fail 'harvest) (edit-store-key 1))
               (tamper 'notes) (stray 'notes) (delete-out 'notes) drop-history)))

(define diamond
  ;; raw -> a (partial) -> da; raw + mask -> b -> db; da + db -> join (partial) -> out
  (shape 'diamond
         (lambda () (put! "raw/a" "A") (put! "raw/b" "B") (put! "raw/c" "C") (put! "mask" "M"))
         (lambda (gs)
           (build-graph
            (list (sh-task 'a '(raw) '(da)
                           (keyed-script 'a (derived-path 'da) (list (up-path 'raw)) #f '() "" (ver gs 'a)))
                  (sh-task 'b '(raw mask) '(db)
                           (keyed-script 'b (derived-path 'db) (list (up-path 'raw)) #f (list (up-path 'mask)) "" (ver gs 'b)))
                  (sh-task 'join '(da db) '(out)
                           (keyed-script 'join (derived-path 'out) (list (derived-path 'da) (derived-path 'db)) #f '() "" (ver gs 'join))))
            (list (art 'raw 'dir) (art 'mask 'file) (art 'da 'dir) (art 'db 'dir) (art 'out 'dir))))
         '(a join) '() 'out
         (list (edit-key "raw" "a") (add-key "raw") (remove-key "raw") (edit-file "mask")
               (both (fail 'join) (edit-key "raw" "b"))
               (both (yield-after 2) (edit-key "raw" "b"))
               (tamper 'out) (delete-out 'da))))

(define incremental
  ;; m1, m2 -> inc (incremental) -> out/m1, out/m2
  (shape 'incremental
         (lambda () (put! "m1" "1") (put! "m2" "2"))
         (lambda (gs)
           (build-graph
            (list (sh-task 'inc '(m1 m2) '(out)
                           (incremental-script 'inc (derived-path 'out) '(m1 m2) (ver gs 'inc))))
            (list (art 'm1 'file) (art 'm2 'file) (art 'out 'dir))))
         '() '(inc) 'out
         (list (edit-file "m1") (edit-file "m2") (both (edit-file "m1") (edit-file "m2"))
               (both (bump 'inc) (edit-file "m1"))
               (both (fail 'inc) (edit-file "m2"))
               (tamper 'out) (delete-out 'out) drop-cache)))

(define all-shapes (list keyed+unkeyed producer+consumer store diamond incremental))

;; --- one build -------------------------------------------------------------------

(define (artifact-dir export-dir)
  (lambda (a _dir)
    (if (memq a '(raw mask mask2 store m1 m2))
        (build-path up (symbol->string a))
        (build-path export-dir (symbol->string a)))))

;; build-at! : shape graph path path path hash -> (hash task -> status)
(define (build-at! sh g export state log opts)
  (make-directory* export)
  (define p (make-project (shape-name sh) #:graph g #:runtimes runtimes
                          #:path (artifact-dir export)
                          #:resolve-store-keys store-keys
                          #:partial-tasks (shape-partial sh)
                          #:incremental-tasks (shape-incremental sh)
                          #:source-date-epoch (lambda () "1700000000")
                          #:checkout root #:checkout-env "SOUNDNESS_DIR"
                          #:default-state-dir state))
  (define hash-store (and (hash-ref opts 'reuse #f) (live-store #:reuse? #t)))
  (define env (make-build-env (artifact-dir export) export (build-path state "cache")
                              #:resolve-store-keys store-keys
                              #:dir-hash-store hash-store))
  (define yield-after (hash-ref opts 'yield-after #f))
  (define asked 0)
  (define-values (status _r _pb _pbl)
    (parameterize ([current-output-port (open-output-nowhere)])
      (build-plan! p g (plan-order g) runtimes
                   #:env (list (cons "EXPORT_DIR" (path->string export))
                               (cons "FAILDIR" (path->string faildir))
                               (cons "LOG" (path->string log)))
                   #:context env
                   #:state-dir state
                   #:target 'all
                   #:source-epoch "1700000000"
                   #:yield? (lambda ()
                              (set! asked (add1 asked))
                              (and yield-after (> asked yield-after))))))
  (when hash-store
    (set! reused-hashes (+ reused-hashes (dir-hash-store-reused hash-store))))
  status)

;; every task, in dependency order
(define (plan-order g)
  (topo-sort g (list->set (hash-keys (graph-tasks g)))))

;; a directory tree as sorted (relpath . content); #f when absent
(define (tree p)
  (cond
    [(directory-exists? p)
     (sort (for/list ([f (in-directory p)] #:when (file-exists? f))
             (cons (path->string (find-relative-path p f)) (file->string f)))
           string<? #:key car)]
    [(file-exists? p) (file->string p)]
    [else #f]))

;; what a build leaves, per task: its outputs' trees and its cache entry's addresses
(define (task-state g export state task)
  (define t (hash-ref (graph-tasks g) task))
  (define entry (read-cache-entry (build-path state "cache") task))
  (list (for/list ([o (in-list (task-outputs t))])
          (cons o (tree (build-path export (symbol->string o)))))
        (and entry (hash-ref entry 'input-hashes #f))
        (and entry (hash-ref entry 'output-hashes #f))))

;; --- the from-scratch oracle -----------------------------------------------------
;; Memoised by the graph state and the upstream world's content: the same inputs
;; give the same from-scratch build, and the walk revisits states often.
(define fresh-memo (make-hash))
(define fresh-count 0)
(define (from-scratch sh gs g)
  (define key (list (shape-name sh) gs (tree up)))
  (hash-ref! fresh-memo key
             (lambda ()
               (set! fresh-count (add1 fresh-count))
               (define d (build-path root "fresh" (number->string fresh-count)))
               (define export (build-path d "export"))
               (define state (build-path d "state"))
               ;; the oracle builds without any injected failure
               (define saved-fails (and (directory-exists? faildir) (directory-list faildir)))
               (define tmp-fail (build-path root "fail-held"))
               (when saved-fails (rename-file-or-directory faildir tmp-fail))
               (define status (build-at! sh g export state (build-path d "log") (hash)))
               (when saved-fails (rename-file-or-directory tmp-fail faildir))
               (unless (for/and ([v (in-hash-values status)]) (eq? v 'ok))
                 (error 'soundness "the from-scratch build itself failed: ~a" status))
               (define result
                 (for/hash ([task (in-hash-keys (graph-tasks g))])
                   (values task (task-state g export state task))))
               (delete-directory/files d)
               result)))

;; --- the walk --------------------------------------------------------------------

(define partial-runs (make-hasheq))     ; shape -> count of partial runs seen
(define incremental-runs (make-hasheq)) ; shape -> count of incremental runs seen
(define builds 0)
(define failure #f)                     ; the first soundness failure, as a string

(define (note-runs! sh)
  (when (file-exists? (live-log))
    (for ([l (in-list (file->lines (live-log)))])
      (when (regexp-match? #rx" partial:" l) (hash-update! partial-runs (shape-name sh) add1 0))
      (when (regexp-match? #rx" incremental:" l) (hash-update! incremental-runs (shape-name sh) add1 0)))
    (delete-file (live-log))))

(define (fail! sh path what)
  (unless failure
    (set! failure
          (format "soundness: shape ~a, after: ~a\n  ~a"
                  (shape-name sh)
                  (if (null? path) "the first build" (string-join (map change-name (reverse path)) " ; "))
                  what))))

;; build-and-check! : shape graph-state hash (listof change) -> (hash task -> status)
(define (build-and-check! sh gs opts path)
  (define g ((shape-make-graph sh) gs))
  (set! builds (add1 builds))
  (define status (build-at! sh g (live-export) (live-state) (live-log)
                            (if reusing? (hash-set opts 'reuse #t) opts)))
  (note-runs! sh)
  (when (directory-exists? faildir) (delete-directory/files faildir))
  (define clean? (for/and ([v (in-hash-values status)]) (memq v '(ok cached))))
  (define oracle (from-scratch sh gs g))
  (for ([(task st) (in-hash status)]
        #:when (memq st '(ok cached))
        #:unless failure)
    (define mine (task-state g (live-export) (live-state) task))
    (define theirs (hash-ref oracle task))
    (unless (equal? (car mine) (car theirs))
      (fail! sh path (format "~a (~a): outputs differ from a from-scratch build\n    incremental:  ~s\n    from scratch: ~s"
                             task st (car mine) (car theirs))))
    (when (and clean? (not failure) (not (equal? (cdr mine) (cdr theirs))))
      (fail! sh path (format "~a (~a): the cache records different addresses than a from-scratch build\n    incremental:  ~s\n    from scratch: ~s"
                             task st (cdr mine) (cdr theirs)))))
  status)

;; settle! : at the end of a sequence, a clean build if the last was not, then one
;; more that must run nothing
(define (settle! sh gs status path)
  (define clean? (for/and ([v (in-hash-values status)]) (memq v '(ok cached))))
  (unless clean? (build-and-check! sh gs (hash) (cons (change "a clean build" void) path)))
  (unless failure
    (define again (build-and-check! sh gs (hash) (cons (change "a build right after" void) path)))
    (define ran (for/list ([(t v) (in-hash again)] #:unless (eq? v 'cached)) (cons t v)))
    (unless (or failure (null? ran))
      (fail! sh path (format "a build right after a clean build ran: ~s" ran)))))

(define (snapshot! name)
  (define d (build-path root "snap" name))
  (delete-directory/files d #:must-exist? #f)
  (make-directory* d)
  (for ([p (list up live)] #:when (directory-exists? p))
    (copy-directory/files p (build-path d (file-name-from-path p))))
  d)
(define (restore! d)
  (for ([p (list up live)])
    (delete-directory/files p #:must-exist? #f)
    (define s (build-path d (file-name-from-path p)))
    (when (directory-exists? s) (copy-directory/files s p)))
  (when reusing? (age-the-store!)))

;; walk! : shape graph-state (hash task -> status) (listof change) natural -> void
(define (walk! sh gs status path depth max-depth)
  (cond
    [failure (void)]
    [(= depth max-depth) (settle! sh gs status path)]
    [else
     (define snap (snapshot! (number->string depth)))
     (for ([c (in-list (shape-changes sh))] #:unless failure)
       (restore! snap)
       (define-values (gs2 opts) ((change-apply c) gs))
       (define st (build-and-check! sh gs2 opts (cons c path)))
       (walk! sh gs2 st (cons c path) (add1 depth) max-depth))]))

(define (run-shape! sh depth)
  ;; iterative deepening: every sequence of one change, then of two, and so on,
  ;; so the first failure found is a shortest one
  (for ([max-depth (in-range 1 (add1 depth))] #:unless failure)
    (for ([p (list up live faildir)]) (delete-directory/files p #:must-exist? #f))
    (make-directory* up)
    ((shape-init-world sh))
    (define gs (hash 'v (hash)))
    (define status (build-and-check! sh gs (hash) '()))
    (walk! sh gs status '() 0 max-depth)))

(define (walk-all! depth)
  (for ([sh (in-list all-shapes)]
        #:when (or (not SHAPES) (memq (shape-name sh) SHAPES))
        #:unless failure)
    (run-shape! sh depth)))

(walk-all! DEPTH)

(printf "soundness: ~a builds, ~a from-scratch builds, depth ~a; partial runs ~s; incremental runs ~s\n"
        builds fresh-count DEPTH partial-runs incremental-runs)

(check-false failure (or failure ""))

;; the second walk, counted apart so that the first walk's check that every shape
;; ran partially or incrementally stays a fact about the first
(when (and (not failure) (positive? REUSE-DEPTH))
  (define-values (partial incremental) (values (hash-copy partial-runs) (hash-copy incremental-runs)))
  (hash-clear! partial-runs)
  (hash-clear! incremental-runs)
  (define before builds)
  (set! reusing? #t)
  (walk-all! REUSE-DEPTH)
  (set! reusing? #f)
  (printf "soundness, reusing stored hashes: ~a builds, depth ~a, ~a hashes reused; partial runs ~s; incremental runs ~s\n"
          (- builds before) REUSE-DEPTH reused-hashes partial-runs incremental-runs)
  (check-false failure (or failure ""))
  (unless failure
    (check-true (positive? reused-hashes) "the second walk never reused a hash")
    (for ([sh (in-list all-shapes)]
          #:when (or (not SHAPES) (memq (shape-name sh) SHAPES)))
      (unless (null? (shape-partial sh))
        (check-true (> (hash-ref partial-runs (shape-name sh) 0) 0)
                    (format "shape ~a never ran a task partially while reusing" (shape-name sh))))
      (unless (null? (shape-incremental sh))
        (check-true (> (hash-ref incremental-runs (shape-name sh) 0) 0)
                    (format "shape ~a never ran a task incrementally while reusing" (shape-name sh))))))
  (for ([(k v) (in-hash partial)]) (hash-set! partial-runs k v))
  (for ([(k v) (in-hash incremental)]) (hash-set! incremental-runs k v)))

;; a walk that never ran partially, or never incrementally, proved nothing about
;; those paths: each shape built for them must have used them
(unless failure
  (for ([sh (in-list all-shapes)]
        #:when (or (not SHAPES) (memq (shape-name sh) SHAPES)))
    (unless (null? (shape-partial sh))
      (check-true (> (hash-ref partial-runs (shape-name sh) 0) 0)
                  (format "shape ~a never ran a task partially" (shape-name sh))))
    (unless (null? (shape-incremental sh))
      (check-true (> (hash-ref incremental-runs (shape-name sh) 0) 0)
                  (format "shape ~a never ran a task incrementally" (shape-name sh))))))

(delete-directory/files root)
