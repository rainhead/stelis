#lang racket/base

;; check-assertions (ADR 0021 decision 14): what a pull request's check says about
;; a fact directory, without a taxonomy.

(require rackunit
         racket/file
         racket/list
         "check-assertions.rkt")

(define (check-files files)
  (define dir (make-temporary-directory "check-assertions-~a"))
  (dynamic-wind
   void
   (lambda ()
     (for ([f (in-list files)])
       (call-with-output-file (build-path dir (car f)) (lambda (out) (write (cdr f) out))))
     (call-with-values (lambda () (check-assertion-dir dir)) list))
   (lambda () (delete-directory/files dir))))

(define GLOSSARY '(glossary (trait nesting scalar (cleptoparasitic "x"))))

(define ok
  (check-files (list (cons "glossary.rktd" GLOSSARY)
                     (cons "beeatlas.rktd" '(trait-assertions (source beeatlas) (status checked)
                                             (genus "Nowhere" (nesting cleptoparasitic))))
                     (cons "cane-2007.rktd" '(trait-assertions (source cane-2007) (status draft)
                                              (genus "Osmia" (nest (site soil))))))))
(check-true (first ok) "names are not joined: the check has no taxonomy")
(check-equal? (fourth ok) '(beeatlas cane-2007) "every file's source key, drafts included")
(check-true (for/or ([r (in-list (third ok))]) (regexp-match? #rx"cane-2007.rktd: .*no trait nest.*draft" r))
            "a draft's errors are reported")

(define bad
  (check-files (list (cons "glossary.rktd" GLOSSARY)
                     (cons "beeatlas.rktd" '(trait-assertions (source beeatlas) (status checked)
                                             (genus "Stelis" (nesting cuckoo))
                                             (genus "Coelioxys" (nesting cleptoparasitic (why "x"))))))))
(check-false (first bad))
(check-equal? (length (second bad)) 2 "both errors in one run")

(define no-glossary (check-files (list (cons "beeatlas.rktd" '(trait-assertions (source beeatlas) (status checked))))))
(check-false (first no-glossary))
(check-true (regexp-match? #rx"no glossary.rktd" (car (second no-glossary))))

(define bad-correction
  (check-files (list (cons "glossary.rktd" GLOSSARY)
                     (cons "beeatlas.rktd" '(trait-assertions (source beeatlas) (status checked)
                                             (correct (source lit) (genus "Stelis") (trait nesting)
                                                      (overruled cleptoparasitic) (retract) (reason "r"))))
                     (cons "lit.rktd" '(trait-assertions (source lit) (status checked)
                                        (genus "Stelis" (nesting cleptoparasitic) (nesting cleptoparasitic (note "again"))))))))
(check-false (first bad-correction) "corrections are matched too")
(check-true (regexp-match? #rx"matches 2 assertions" (car (second bad-correction))))
