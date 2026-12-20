#lang racket/base

;; check-assertions: read a project's fact directory the way the taxon-reasoning
;; node will, and say whether it would pass (ADR 0021 decision 14). For a pull
;; request that adds or edits a fact file, so a transcription error fails the PR
;; and not the nightly.
;;
;;   racket -l stelis/check-assertions -- [--sources] <dir>
;;
;; (Flags come before the directory: racket/cmdline stops reading flags at the
;; first argument that is not one.)
;;
;; Reads the glossary and every file, drafts included, and matches the atlas's
;; corrections. It prints every error and every report line on stderr, and exits 1
;; if anything would fail the node. With --sources it prints each file's source
;; key on stdout, one per line, so a project can check them against its
;; publications register.
;;
;; It does NOT join names to the taxonomy, which only the build has: a misspelled
;; taxon still fails a checked literature file at the nightly.

(require racket/cmdline
         racket/list
         "taxon-assertions.rkt")

(provide check-assertion-dir)

;; check-assertion-dir : path-string -> (values ok? (listof string) (listof string) (listof symbol))
;; ok?, errors, report lines, source keys.
(define (check-assertion-dir dir)
  (with-handlers ([exn:fail:assertions?
                   (lambda (e) (values #f (exn:fail:assertions-errors e) '() '()))]
                  [exn:fail? (lambda (e) (values #f (list (exn-message e)) '() '()))])
    (define-values (_g files report) (read-assertion-dir dir))
    (define-values (_r _p correction-report) (resolve-corrections files))
    (values #t '() (append report correction-report) (map source-file-key files))))

(module+ main
  (define sources? #f)
  (define dir
    (command-line
     #:program "check-assertions"
     #:once-each
     [("--sources") "print each file's source key on stdout" (set! sources? #t)]
     #:args (dir) dir))
  (define-values (ok? errors report keys) (check-assertion-dir dir))
  (for ([r (in-list report)]) (eprintf "report: ~a\n" r))
  (for ([e (in-list errors)]) (eprintf "error: ~a\n" e))
  (when sources? (for ([k (in-list keys)]) (printf "~a\n" k)))
  (unless ok? (exit 1)))
