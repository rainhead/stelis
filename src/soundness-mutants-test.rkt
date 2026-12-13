#lang racket/base

;; Does soundness-test.rkt catch the bugs it was written for? (st-0x1)
;;
;; A soundness property that passes proves something only if it would fail on an
;; unsound engine. This puts each of the three soundness bugs found so far back
;; into a copy of src/, one at a time, and requires soundness-test.rkt, run on
;; that copy, to fail with a soundness report. The engine itself is untouched:
;; the old code exists only in the copy.
;;
;; Each mutant is an exact piece of the current source and what it replaces it
;; with. When a refactor moves that code, the replacement no longer applies and
;; this test fails saying so: update the mutant to the new code, don't drop it.

(require rackunit
         racket/file
         racket/port
         racket/string
         racket/system
         racket/runtime-path
         compiler/find-exe)

(define-runtime-path src-dir ".")

(struct mutant (bug file old new shapes))

(define mutants
  (list
   ;; st-d9r: a partial run whenever ANY changed input produced a per-key delta,
   ;; ignoring a changed input without keys
   (mutant "st-d9r" "build.rkt"
           "(let ([deltas (partial-run-deltas g name dec env state-dir)])"
           "(let ([deltas (let ([d (input-key-deltas g name dec env state-dir)]) (and (pair? d) d))])"
           "keyed+unkeyed")
   ;; st-6d2.2: the delta's basis is the input's newest recorded map, not the map
   ;; the task last consumed
   (mutant "st-6d2.2" "delta-explain.rkt"
           "(define basis (and live digest (history-key-observation-at state-dir a digest)))"
           "(define basis (and live digest (let ([ps (history-key-observations state-dir a #:last 1)]) (and (pair? ps) (car ps)))))"
           "producer+consumer")
   ;; st-243: a partial run merges into any output directory that exists, without
   ;; checking it against its last receipt
   (mutant "st-243" "exec.rkt"
           "(define rk (and rk-wanted (prior-complete-build? g name env) rk-wanted))"
           "(define rk (and rk-wanted (for/and ([o (in-list (task-outputs t))]) (let ([p (env-resolve env o)]) (and p (directory-exists? p)))) rk-wanted))"
           "keyed+unkeyed")))

(define copy (make-temporary-file "stelis-mutants-~a" 'directory))
(define copy-src (build-path copy "src"))
(make-directory copy-src)
(for ([f (in-list (directory-list src-dir))]
      #:when (regexp-match? #rx"[.]rkt$" (path->string f)))
  (copy-file (build-path src-dir f) (build-path copy-src f)))

(define racket (find-exe))

;; run-soundness : string -> (values exit-code output)
(define (run-soundness shapes)
  (define env (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! env #"STELIS_SOUNDNESS_SHAPES" (string->bytes/utf-8 shapes))
  (define out (open-output-string))
  (define ok?
    (parameterize ([current-environment-variables env]
                   [current-output-port out]
                   [current-error-port out])
      (system* racket "-l-" "raco" "test" (path->string (build-path copy-src "soundness-test.rkt")))))
  (values ok? (get-output-string out)))

(for ([m (in-list mutants)])
  (define file (build-path copy-src (mutant-file m)))
  (define original (file->string file))
  (define n (length (regexp-match* (regexp-quote (mutant-old m)) original)))
  (check-equal? n 1
                (format "~a's mutant no longer applies: ~a has ~a copies of the code it replaces. Update the mutant in soundness-mutants-test.rkt to the current code."
                        (mutant-bug m) (mutant-file m) n))
  (when (= n 1)
    (display-to-file (string-replace original (mutant-old m) (mutant-new m)) file #:exists 'replace)
    (define-values (ok? output) (run-soundness (mutant-shapes m)))
    (check-false ok? (format "with ~a put back, soundness-test.rkt still passed" (mutant-bug m)))
    (check-true (regexp-match? #rx"soundness: shape" output)
                (format "with ~a put back, soundness-test.rkt failed, but not with a soundness report (a crash?):\n~a"
                        (mutant-bug m) output))
    (display-to-file original file #:exists 'replace)))

(delete-directory/files copy)
