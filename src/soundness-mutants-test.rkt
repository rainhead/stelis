#lang racket/base

;; Does soundness-test.rkt catch the bugs it was written for? (st-0x1) And does
;; dir-hash-store-test.rkt catch a mistake in when a stored hash is reused?
;; (st-mxr.10)
;;
;; A soundness property that passes proves something only if it would fail on an
;; unsound engine. This puts each of the three soundness bugs found so far back
;; into a copy of src/, one at a time, and requires soundness-test.rkt, run on
;; that copy, to fail with a soundness report. The engine itself is untouched:
;; the old code exists only in the copy.
;;
;; The mistakes in dir-hash-store.rkt are ones that soundness-test.rkt cannot see,
;; since each is about how little time passed between a write and a hash, or about
;; a change that `stat' does not show. Each must make dir-hash-store-test.rkt fail
;; on a check, rather than crash.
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
           "(timed! 'deciding (lambda () (prior-complete-build? g name env)))"
           "(for/and ([o (in-list (task-outputs t))]) (let ([p (env-resolve env o)]) (and p (directory-exists? p))))"
           "keyed+unkeyed")))

(struct store-mutant (mistake old new))

(define store-mutants
  (list
   (store-mutant "ignoring the change time"
                 "(define (same-file-state? a b) (equal? a b))"
                 "(define (same-file-state? a b) (equal? a (struct-copy file-stat b [ctime-ns (file-stat-ctime-ns a)])))")
   (store-mutant "ignoring the margin"
                 "(define REUSE-MARGIN-NS 2000000000)"
                 "(define REUSE-MARGIN-NS -1000000000000000000000)")
   (store-mutant "checking the margin against the modification time only"
                 "(>= (- (entry-taken-ns e) (file-stat-ctime-ns now)) REUSE-MARGIN-NS)"
                 "#t")
   (store-mutant "comparing times in seconds"
                 "(define (same-file-state? a b) (equal? a b))"
                 "(define (same-file-state? a b) (define (s x) (struct-copy file-stat x [mtime-ns (quotient (file-stat-mtime-ns x) 1000000000)] [ctime-ns (quotient (file-stat-ctime-ns x) 1000000000)])) (equal? (s a) (s b)))")
   (store-mutant "taking the moment after the read"
                 "(entry before h taken)"
                 "(entry before h ((dir-hash-store-clock store)))")
   (store-mutant "storing an entry for a file that changed while it was read"
                 "(and (equal? before after)"
                 "(and #t")
   (store-mutant "reusing without the flag"
                 "[(and (dir-hash-store-reuse? store) (reusable? old before))"
                 "[(reusable? old before)")
   (store-mutant "keeping a stale entry in a build without the flag"
                 "(if (and old\n           (equal? (entry-hash old) (entry-hash fresh))\n           (reusable? old (entry-stat fresh)))"
                 "(if (and old\n           (or (not (dir-hash-store-reuse? store))\n               (and (equal? (entry-hash old) (entry-hash fresh))\n                    (reusable? old (entry-stat fresh)))))")))

(define copy (make-temporary-file "stelis-mutants-~a" 'directory))
(define copy-src (build-path copy "src"))
(make-directory copy-src)
(for ([f (in-list (directory-list src-dir))]
      #:when (regexp-match? #rx"[.]rkt$" (path->string f)))
  (copy-file (build-path src-dir f) (build-path copy-src f)))

(define racket (find-exe))

;; run-test : string [(or/c string #f)] -> (values passed? output)
;; The copy's `test', for soundness-test.rkt over `shapes' and its first walk only.
(define (run-test test [shapes #f])
  (define env (environment-variables-copy (current-environment-variables)))
  (when shapes
    (environment-variables-set! env #"STELIS_SOUNDNESS_SHAPES" (string->bytes/utf-8 shapes))
    (environment-variables-set! env #"STELIS_SOUNDNESS_REUSE_DEPTH" #"0"))
  (define out (open-output-string))
  (define ok?
    (parameterize ([current-environment-variables env]
                   [current-output-port out]
                   [current-error-port out])
      (system* racket "-l-" "raco" "test" (path->string (build-path copy-src test)))))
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
    (define-values (ok? output) (run-test "soundness-test.rkt" (mutant-shapes m)))
    (check-false ok? (format "with ~a put back, soundness-test.rkt still passed" (mutant-bug m)))
    (check-true (regexp-match? #rx"soundness: shape" output)
                (format "with ~a put back, soundness-test.rkt failed, but not with a soundness report (a crash?):\n~a"
                        (mutant-bug m) output))
    (display-to-file original file #:exists 'replace)))

(define store-file (build-path copy-src "dir-hash-store.rkt"))
(define store-original (file->string store-file))
(define-values (unchanged-ok? unchanged-output) (run-test "dir-hash-store-test.rkt"))
(check-true unchanged-ok?
            (format "dir-hash-store-test.rkt fails on the copy before any mistake is put in:\n~a"
                    unchanged-output))
(for ([m (in-list store-mutants)])
  (define n (length (regexp-match* (regexp-quote (store-mutant-old m)) store-original)))
  (check-equal? n 1
                (format "the mutant ~a no longer applies: dir-hash-store.rkt has ~a copies of the code it replaces. Update the mutant in soundness-mutants-test.rkt to the current code."
                        (store-mutant-mistake m) n))
  (when (= n 1)
    (display-to-file (string-replace store-original (store-mutant-old m) (store-mutant-new m))
                     store-file #:exists 'replace)
    (define-values (ok? output) (run-test "dir-hash-store-test.rkt"))
    (check-false ok? (format "~a, dir-hash-store-test.rkt still passed" (store-mutant-mistake m)))
    (check-true (regexp-match? #rx"\nFAILURE\n|\nname: +check" output)
                (format "~a, dir-hash-store-test.rkt failed, but not on a check (a crash?):\n~a"
                        (store-mutant-mistake m) output))
    (display-to-file store-original store-file #:exists 'replace)))

(delete-directory/files copy)
