#lang racket/base

;; A file the build DERIVES, recorded by key (st-hdm): beeatlas's occurrences.parquet
;; by species. Two promises, end to end through run-plan and a real history:
;;   - the record is an observation. The file's address stays its bytes, so a file with
;;     the same rows in another order still reruns what reads it — its keys, whose
;;     digests sum over rows, cannot see the difference — and a task that can rebuild by
;;     key is never told to from this file's keys, for the same reason;
;;   - the record answers questions. The producer's trace record carries the map, the
;;     history says which key moved and its row count before and after, and a consumer
;;     has a basis for naming the keys about to move.
;; `mart' copies `raw' (lines of "<species> <value>"); `use' reads `mart'.

(require rackunit
         racket/file
         racket/list
         racket/string
         file/sha1
         "model.rkt"
         "cache.rkt"
         "exec.rkt"
         "trace.rkt"
         "history.rkt"
         "delta.rkt"
         "delta-explain.rkt"
         "key-blame.rkt")

(define tmp (make-temporary-file "stelis-keyed-file-~a" 'directory))
(define (at name) (build-path tmp name))
(define state (at "state"))

(define g
  (build-graph
   (list (make-task 'copy 'transform #:inputs '(raw) #:outputs '(mart)
                    #:invoke (recipe 'sh (list (format "cp ~a ~a" (at "raw") (at "mart")))))
         (make-task 'use 'transform #:inputs '(mart) #:outputs '(first-line)
                    #:invoke (recipe 'sh (list (format "head -n 1 ~a > ~a" (at "mart") (at "first-line"))))))
   (list (make-artifact 'raw 'file #:provenance 'authoritative)
         (make-artifact 'mart 'file)
         (make-artifact 'first-line 'file))))
(define runtimes (hash 'sh (runtime 'sh '("/bin/sh" "-c") "sh")))

;; The project's key reader: order-independent per species, "<digest>:<rows>", the
;; contract relation-digest.rkt's readers keep.
(define (species-keys file)
  (and (file-exists? file)
       (sort (for/list ([rows (in-list (group-by (lambda (l) (car (string-split l))) (file->lines file)))])
               (cons (car (string-split (car rows)))
                     (format "~a:~a"
                             (for/sum ([r (in-list rows)]) (string->number (substring (sha1 (open-input-string r)) 0 12) 16))
                             (length rows))))
             string<? #:key car)))

(define benv
  (make-build-env (lambda (a _d) (at (symbol->string a))) tmp (at "cache")
                  #:resolve-store-keys (lambda (a) (and (eq? a 'mart) (species-keys (at "mart"))))))

(define (write-raw! . lines) (display-lines-to-file lines (at "raw") #:exists 'truncate))
(define (build!)
  (define-values (status records)
    (parameterize ([current-output-port (open-output-string)])
      (run-plan g '(copy use) runtimes #:context benv #:state-dir state)))
  (void (history-append! state 'first-line g "0" records))
  records)
(define (record-of records task) (findf (lambda (r) (eq? task (trace-record-task r))) records))
(define (reason-of records task) (decision-reason (trace-record-decision (record-of records task))))

;; build 1: the producer's record carries the map, beside the file's own digest
(write-raw! "osmia 1" "osmia 2" "bombus 1")
(define r1 (build!))
(check-equal? (trace-record-output-key-hashes (record-of r1 'copy))
              (list (cons 'mart (species-keys (at "mart"))))
              "the producer's record carries the per-key map")
(check-equal? (cdr (assq 'mart (trace-record-output-hashes (record-of r1 'copy))))
              (call-with-input-file (at "mart") sha1)
              "and the file's recorded digest is its bytes")

;; build 2: nothing changed, nothing runs
(check-equal? (reason-of (build!) 'use) 'cached)

;; build 3: the SAME ROWS in another order. No key moved, and `use' must run all the
;; same: the first line it reads is a different one.
(define keys-before (species-keys (at "mart")))
(write-raw! "bombus 1" "osmia 2" "osmia 1")
(define r3 (build!))
(check-equal? (species-keys (at "mart")) keys-before "the reordered file has the same keys")
(check-equal? (reason-of r3 'use) 'input-changed "a reordered file still reruns its reader")
(check-equal? (file->string (at "first-line")) "bombus 1\n" "which read the new order")

;; Could `use' rebuild by key, it must not on this file's word: a reordering names no
;; key at all, and beside a real change it would leave the reordered species out.
(define reads-mart (decision 'run 'input-changed '(mart)))
(cache-store! (at "cache") 'use
              (snapshot "r" (hash 'mart (cdr (assq 'mart (trace-record-output-hashes (record-of r1 'copy)))))) '() '())
(check-equal? (map key-delta-count (input-key-deltas g 'use reads-mart benv state)) '(0)
              "against the first order, no key moved")
(check-false (partial-run-deltas g 'use reads-mart benv state) "so the run is full, not a partial one of nothing")
(display-lines-to-file '("bombus 1" "bombus 2" "osmia 2" "osmia 1") (at "mart") #:exists 'truncate)
(check-equal? (map key-delta-moved (input-key-deltas g 'use reads-mart benv state)) '(("bombus"))
              "osmia was reordered too, and is not named")
(check-false (partial-run-deltas g 'use reads-mart benv state) "so naming bombus is no reason to rebuild only bombus")
(void (build!))

;; one species gains a row: before the build, a consumer can name what is about to move
(write-raw! "bombus 1" "osmia 2" "osmia 1" "osmia 3")
(copy-file (at "raw") (at "mart") #t)
(let ([ds (input-key-deltas g 'use reads-mart benv state)])
  (check-equal? (map key-delta-changed ds) '(("osmia"))
                "the consumer's entry names the bytes digest, and the history has the map recorded at it"))
(void (build!))

;; and afterwards the history says which species moved, when, and by how many rows
(define (kobs-of a) (history-key-observations state a))
(define (told key)
  (define m (last-key-move 'mart key (kobs-of 'mart)))
  (if (key-move? m) (key-move->string m values) m))
(check-equal? (told "osmia") "changed at build 5, rows 2 → 3")
(check-equal? (told "bombus") 'never-moved "the reordering moved no species")

(delete-directory/files tmp)
