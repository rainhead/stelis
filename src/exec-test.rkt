#lang racket/base

;; End-to-end early cutoff (st-8ig), over a synthetic two-task chain with real
;; subprocesses:   raw (external file) -> derive -> mid -> pack -> out
;;
;; `derive' copies only raw's FIRST byte into mid, so a change to raw's tail
;; reruns derive but rebuilds mid to identical content — and pack, deciding
;; AFTER derive ran, sees unchanged inputs and cache-skips. That is the whole
;; cutoff mechanism; these tests pin it, plus the receipts (output deltas) that
;; land on the trace records.

(require rackunit
         racket/file
         racket/port
         "model.rkt"
         "cache.rkt"
         "exec.rkt"
         "trace.rkt")

(define tmp (make-temporary-file "stelis-exec-test-~a" 'directory))
(define raw-path (build-path tmp "raw.txt"))
(define mid-path (build-path tmp "mid.txt"))
(define out-path (build-path tmp "out.txt"))

(define runtimes (hash 'sh (runtime 'sh '("/bin/sh" "-c") "sh")))
(define (sh fmt . args) (recipe 'sh (list (apply format fmt args))))

(define g
  (build-graph
   (list (make-task 'derive 'transform #:inputs '(raw) #:outputs '(mid)
                    #:invoke (sh "head -c 1 ~a > ~a" raw-path mid-path))
         (make-task 'pack   'transform #:inputs '(mid) #:outputs '(out)
                    #:invoke (sh "cat ~a ~a > ~a" mid-path mid-path out-path)))
   (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'mid 'file)
         (make-artifact 'out 'file))))

(define benv
  (make-build-env (lambda (a export-dir)
                    (case a [(raw) raw-path] [(mid) mid-path] [(out) out-path] [else #f]))
                  tmp
                  (build-path tmp "cache")))

;; run-plan narrates to stdout; the tests only want the returned facts
(define (build!)
  (parameterize ([current-output-port (open-output-nowhere)])
    (define-values (status records) (run-plan g '(derive pack) runtimes #:context benv))
    (cons status records)))
(define (status-of r name) (hash-ref (car r) name))
(define (record-of r name)
  (findf (lambda (rec) (eq? name (trace-record-task rec))) (cdr r)))

;; --- first build: everything runs; no prior entries, so no deltas -------------

(display-to-file "AB" raw-path)
(define b1 (build!))
(check-equal? (status-of b1 'derive) 'ok "first build: derive runs")
(check-equal? (status-of b1 'pack)   'ok "first build: pack runs")
(check-false (trace-record-delta (record-of b1 'derive))
             "no previous build — nothing to compare outputs against")

;; --- nothing changed: plain input-addressed skips, no cutoff needed -----------

(define b2 (build!))
(check-equal? (status-of b2 'derive) 'cached "unchanged inputs skip")
(check-equal? (status-of b2 'pack)   'cached "unchanged inputs skip")

;; --- the acceptance case: raw changes, derive rebuilds mid IDENTICALLY --------

(display-to-file "AC" raw-path #:exists 'replace) ; first byte — mid's content — unchanged
(define b3 (build!))
(check-equal? (trace-record-decision (record-of b3 'derive))
              (decision 'run 'input-changed '(raw))
              "the changed input forces derive to rerun")
(check-equal? (status-of b3 'derive) 'ok "derive reran")
(check-equal? (trace-record-delta (record-of b3 'derive))
              (output-delta 'identical '(mid))
              "…and the receipt says it rebuilt mid to identical content")
(check-equal? (status-of b3 'pack) 'cached
              "EARLY CUTOFF: downstream saw unchanged inputs and skipped")
(check-equal? (trace-record-decision (record-of b3 'pack))
              (decision 'skip 'cached '())
              "pack's own record says why")

;; --- a change that really propagates is not cut off ---------------------------

(display-to-file "ZC" raw-path #:exists 'replace) ; now the first byte differs
(define b4 (build!))
(check-equal? (trace-record-delta (record-of b4 'derive))
              (output-delta 'changed '(mid))
              "a real content change is named in the delta")
(check-equal? (status-of b4 'pack) 'ok "…and propagation resumes downstream")
(check-equal? (trace-record-delta (record-of b4 'pack))
              (output-delta 'changed '(out))
              "the downstream rebuild changed its output too")

;; --- yield (st-mxr.1.1, ADR 0018): a waiting build asks, the rest waits for a rerun

;; `yield?' is asked before each task: #f before derive, #t before pack.
(display-to-file "XY" raw-path #:exists 'replace)
(define asked (box #f))
(define b5
  (parameterize ([current-output-port (open-output-nowhere)])
    (define-values (status records)
      (run-plan g '(derive pack) runtimes #:context benv
                #:yield? (lambda () (begin0 (unbox asked) (set-box! asked #t)))))
    (cons status records)))
(check-equal? (status-of b5 'derive) 'ok "the task before the request ran")
(check-equal? (status-of b5 'pack) 'yielded "the task at the request is yielded")
(define yielded-rec (record-of b5 'pack))
(check-false (trace-record-decision yielded-rec) "a yielded task was never decided")
(check-equal? (trace-record-output-hashes yielded-rec) '() "…nor observed")
(check-equal? (file->string out-path) "ZZ" "…nor run: pack's output is the previous build's")
(check-equal? (file->string mid-path) "X" "derive's run before the request stands")

;; the rerun picks up exactly where the yield left off: derive is current, pack owes
(define b6 (build!))
(check-equal? (status-of b6 'derive) 'cached "the rerun finds the pre-yield task current")
(check-equal? (status-of b6 'pack) 'ok "…and runs the yielded one")
(check-equal? (file->string out-path) "XX")

;; --- runtime identity probe (st-jkl) ------------------------------------------
;; The IO half: run a runtime's declared probe through its own launch prefix,
;; return the trimmed stdout, memoize per resolver. #f for no probe, an unknown
;; runtime, a launch that won't start, or a non-zero exit — never an error, so
;; planning stays total on a host that cannot launch the interpreter.

(define probe-log (build-path tmp "probe-log"))
(define id-runtimes
  (hash 'probed (runtime 'probed '("/bin/sh" "-c") "sh"
                         (list (format "echo probed >> ~a; echo v1.2.3" probe-log)))
        'plain  (runtime 'plain  '("/bin/sh" "-c") "sh")
        'broken (runtime 'broken '("/bin/sh" "-c") "sh" '("exit 3"))
        'no-exe (runtime 'no-exe '("stelis-no-such-exe-jkl") "x" '("--version"))))
(define identify (make-runtime-identity-resolver id-runtimes))
(check-equal? (identify 'probed) "v1.2.3"
              "the probe's trimmed stdout, through the launch prefix")
(check-equal? (identify 'probed) "v1.2.3" "asking again gives the same answer")
(check-equal? (length (file->lines probe-log)) 1
              "…from memo, not a second launch: N tasks pay for one probe")
(check-false (identify 'plain)   "no probe declared -> #f")
(check-false (identify 'unknown) "unknown runtime -> #f")
(check-false (identify 'broken)  "non-zero exit -> #f, not an error")
(check-false (identify 'no-exe)  "unlaunchable probe -> #f, not an error")
(check-false ((make-runtime-identity-resolver #f) 'probed)
             "no runtimes map at all -> #f")
;; standalone probe (st-kbi): full argv INSTEAD of the launch — proven by a
;; launch that could never run. The shape exists for launches whose prefix
;; provisions (uv run syncs the venv), which planning must not trigger.
(define standalone-rts
  (hash 'uvish (runtime 'uvish '("stelis-no-such-launch-prefix") "uv"
                        (standalone-probe '("echo" "Python 3.14.3")))))
(check-equal? ((make-runtime-identity-resolver standalone-rts) 'uvish)
              "Python 3.14.3"
              "a standalone probe never touches the launch prefix")

;; A labelled run closes the pipes it read the task's output from (st-ovu). Each
;; run used to leave two descriptors open, so a process that runs many builds
;; (soundness-test) hit EMFILE at a container's default limit of 1024.
(define fd-dir "/proc/self/fd")
(define (open-fds) (length (directory-list fd-dir)))
(cond
  [(directory-exists? fd-dir)
   (define quiet (open-output-nowhere))
   (define (labelled-run)
     (parameterize ([current-output-port quiet] [current-error-port quiet])
       (run-task g 'derive runtimes #:label 'derive)))
   (labelled-run) ; warm up: the first run may open descriptors that stay open by design
   (define before (open-fds))
   (for ([_ (in-range 20)]) (labelled-run))
   (check-true (<= (open-fds) (+ before 2))
               (format "20 labelled runs left ~a descriptors open, against ~a before"
                       (open-fds) before))]
  [else (printf "exec-test: NOT CHECKED — no ~a, so descriptor leaks were not counted\n" fd-dir)])

(delete-directory/files tmp)
