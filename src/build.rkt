#lang racket/base

;; One build of a planned list of tasks, from the check of the partial-capable
;; tasks to the history's record of the build (st-0x1). `--build` in main.rkt calls
;; this, and so do the property tests, so that the tests check the code a real
;; build runs rather than a copy of it. st-d9r lived in exactly this wiring: the
;; decision whether a task may run partially, which used to sit in main.rkt and
;; read its module-level graph, environment and state directory.
;;
;; What stays in main.rkt is what an operator sees: the banner, the checks that
;; output paths resolve and that 'dir extents don't collide, the yield message,
;; the build report, the build log and the timing line.

(require "model.rkt"
         "project.rkt"
         "cache.rkt"          ; decision+snapshot, decision accessors
         "dir-hash-store.rkt" ; dir-hash-store-reuses?
         "exec.rkt"           ; run-plan
         "history.rkt"        ; history-append!, history-prune!
         "delta-explain.rkt"  ; partial-run-deltas
         "rebuild-policy.rkt") ; deltas->rebuild+prune, check-partial-tasks

(provide rebuild-keys-for
         build-plan!)

;; rebuild-keys-for : project graph build-env? path-string
;;   -> (symbol -> (or/c (cons (listof string) (listof string)) #f))
;; The run-plan #:rebuild-keys-of hook (st-pd1): for a task, the
;; (rebuild-keys . removed-relpaths) that makes it a TARGETED rebuild, or #f for a
;; full one. #f unless the project lists the task as partial-capable, the decision
;; is a run for 'input-changed, and every changed input has a real per-key delta
;; (partial-run-deltas, st-d9r); run-plan additionally requires the prior 'dir
;; output to match its last clean-run receipt (prior-complete-build?, st-243).
;;
;; WHAT EACH DELTA ARM MEANS is rebuild-policy.rkt's job, not this one's (st-qxq):
;; this function decides only WHETHER to go partial.
(define (rebuild-keys-for p g env state-dir)
  (define partial (project-partial-tasks p))
  (lambda (name)
    (and (memq name partial)
         (let-values ([(dec _snap) (decision+snapshot g name env)])
           (and (eq? 'run (decision-verdict dec))
                (eq? 'input-changed (decision-reason dec))
                ;; every changed input must name its keys, or the run is full (st-d9r)
                (let ([deltas (partial-run-deltas g name dec env state-dir)])
                  (and deltas
                       (deltas->rebuild+prune g name deltas))))))))

;; build-plan! : project graph (listof symbol) (hash symbol runtime)
;;               #:env (listof (cons string string)) #:context build-env?
;;               #:state-dir path #:target symbol #:source-epoch string
;;               [#:yield? (-> boolean?)] [#:timed (symbol (-> any) -> any)]
;;   -> (values status records pruned-builds pruned-blocks)
;; Run the tasks `to-run' (already in plan order), then record the build in the
;; history and drop what has aged out of the project's retention. status and
;; records are run-plan's; pruned-builds and pruned-blocks are history-prune!'s
;; counts, both 0 when the project keeps all its history. An `env' whose store of
;; directory hashes reuses them is recorded on the build's history line.
;;
;; `g' is passed beside `p' rather than read from it, because a project's graph
;; and the graph one build plans over need not be the same value (a test builds
;; one graph several times; main.rkt reads it once). #:timed wraps each step after
;; the tasks, so the caller can time them; by default it just runs the step.
(define (build-plan! p g to-run runtimes
                     #:env task-env
                     #:context env
                     #:state-dir state-dir
                     #:target target
                     #:source-epoch source-epoch
                     #:yield? [yield? (lambda () #f)]
                     #:timed [timed (lambda (_phase thunk) (thunk))])
  ;; st-qxq: refuse if a partial-capable task has a shape whose REMOVALS have no
  ;; safe answer. Checked over the whole declared set rather than the plan, because
  ;; it is a property of how the graph is AUTHORED — it should fail while someone is
  ;; editing it, not on the rare later build where a key finally disappears and the
  ;; wrong thing silently happens.
  (check-partial-tasks g (project-partial-tasks p))
  (define incremental (project-incremental-tasks p))
  (define-values (status records)
    (run-plan g to-run runtimes
              #:env task-env
              #:context env
              #:state-dir state-dir
              #:rebuild-keys-of (rebuild-keys-for p g env state-dir)
              #:incremental? (lambda (name) (and (memq name incremental) #t))
              #:yield? yield?))
  ;; st-sds: append this build to the history. The source-epoch is sequence
  ;; metadata for browsing only — freshness never reads it. The graph snapshot is
  ;; written once per distinct topology.
  (timed 'history
         (lambda ()
           (define store (build-env-dir-hash-store env))
           (history-append! state-dir target g source-epoch records
                            #:project (project-name p)
                            #:reuse-dir-hashes?
                            (and store (dir-hash-store-reuses? store)))))
  ;; st-ml9.7: a project that keeps only recent history drops what has aged out,
  ;; and the blocks only those builds named. In batches of a thirtieth of the
  ;; retention (a day of 30): pruning rewrites the log, so once a day rather than
  ;; once a build.
  (define keep (project-history-retention p))
  (define-values (pruned-builds pruned-blocks)
    (if keep
        (timed 'pruning
               (lambda () (history-prune! state-dir keep #:slack (quotient keep 30))))
        (values 0 0)))
  (values status records pruned-builds pruned-blocks))
