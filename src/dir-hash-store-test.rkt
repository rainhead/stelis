#lang racket/base

;; Stored content hashes for the files of 'dir artifacts (st-mxr.10,
;; dir-hash-store.rkt): when a stored hash may stand for reading a file, what the
;; store keeps, and what a build that reuses hashes records and how a build that
;; reads everything corrects it. A test cannot set a file's change time, so the
;; store takes its clock and its `stat' reader as arguments; soundness-mutants-
;; test.rkt puts mistakes into dir-hash-store.rkt and requires this file to fail.

(require rackunit
         racket/file
         racket/list
         racket/port
         racket/fasl
         file/sha1
         "dir-hash-store.rkt"
         "tree-digest.rkt"
         "model.rkt"
         "project.rkt"
         "cache.rkt"
         "exec.rkt"
         "build.rkt"
         "history.rkt"
         "trace.rkt")

(define tmp (make-temporary-file "stelis-dir-hash-store-~a" 'directory))
(define (hash-of s) (sha1 (open-input-bytes (string->bytes/utf-8 s))))
(define (put! path content)
  (define-values (parent _name _dir?) (split-path path))
  (make-directory* parent)
  (display-to-file content path #:exists 'replace))

;; --- a clock, a `stat' reader and a content hash the test controls -------------

(define second-ns 1000000000)
(define T (* 100 second-ns))           ; when the files were last written
(define now (+ T (* 10 second-ns)))    ; the moment a hash is taken
(define stats (make-hash))             ; file name -> file-stat
(define reads '())                     ; names of the files read, newest first
(define on-read void)                  ; called while a file is being read

(define (name-of path)
  (define-values (_parent name _dir?) (split-path path))
  (path->string name))
(define base (file-stat 1 T T 7 3))
(define (fake-stat path) (hash-ref stats (name-of path) base))
(define (counting-hash path)
  (set! reads (cons (name-of path) reads))
  (begin0 (call-with-input-file path sha1)
          (on-read (name-of path))))

(define (store root #:reuse? [reuse? #t] #:boot-id [boot "boot-1"])
  (make-dir-hash-store root #:reuse? reuse? #:boot-id boot
                       #:clock (lambda () now) #:stat fake-stat #:read-hash counting-hash))

;; walk! : one build's first look at `dir' -> (values pairs files-read)
(define (walk! root dir #:reuse? [reuse? #t] #:boot-id [boot "boot-1"])
  (set! reads '())
  (define pairs (stored-tree-hashes (store root #:reuse? reuse? #:boot-id boot) dir))
  (values pairs (sort reads string<?)))
(define (read-by root dir #:reuse? [reuse? #t] #:boot-id [boot "boot-1"])
  (define-values (_pairs files) (walk! root dir #:reuse? reuse? #:boot-id boot))
  files)

;; a fresh directory of two files and a store for it
(define case-count 0)
(define (fresh!)
  (set! case-count (add1 case-count))
  (set! now (+ T (* 10 second-ns)))
  (hash-clear! stats)
  (set! on-read void)
  (define dir (build-path tmp (format "case-~a" case-count) "d"))
  (put! (build-path dir "a") "A")
  (put! (build-path dir "b") "B")
  (values (build-path tmp (format "case-~a" case-count) "store") dir))

(define (read-store file) (call-with-input-file file fasl->s-exp))
(define (write-store! file d)
  (call-with-output-file file #:exists 'replace (lambda (o) (s-exp->fasl d o))))
(define (stored-rows root dir)
  (hash-ref (read-store (dir-hash-store-file (store root) dir)) 'files))

;; --- an unchanged file is not read ----------------------------------------------

(let-values ([(root dir) (fresh!)])
  (define-values (first-pairs first-reads) (walk! root dir))
  (check-equal? first-reads '("a" "b") "a file with no entry is read")
  (check-equal? first-pairs (tree-hashes dir) "and the pairs are tree-hashes' pairs")
  (define s (store root))
  (set! reads '())
  (check-equal? (stored-tree-hashes s dir) first-pairs)
  (check-equal? reads '() "an unchanged file is not read")
  (check-equal? (list (dir-hash-store-reused s) (dir-hash-store-read s)) '(2 0)))

;; --- each of the five fields forces a read --------------------------------------

(for ([field (in-list (list (cons "size" (struct-copy file-stat base [size 2]))
                            (cons "modification time, by a nanosecond"
                                  (struct-copy file-stat base [mtime-ns (add1 T)]))
                            (cons "change time, by a nanosecond"
                                  (struct-copy file-stat base [ctime-ns (add1 T)]))
                            (cons "inode" (struct-copy file-stat base [inode 8]))
                            (cons "device" (struct-copy file-stat base [device 4]))))])
  (define-values (root dir) (fresh!))
  (read-by root dir)
  (hash-set! stats "a" (cdr field))
  (check-equal? (read-by root dir) '("a") (format "a different ~a forces a read" (car field))))

;; --- an entry taken too soon after the file was written is not reused ------------

;; the file is written at `mtime' and `ctime'; the hash is taken at `taken'; does
;; the next walk read it?
(define (read-again? #:mtime [mtime T] #:ctime [ctime T] taken)
  (define-values (root dir) (fresh!))
  (hash-set! stats "a" (struct-copy file-stat base [mtime-ns mtime] [ctime-ns ctime]))
  (hash-set! stats "b" (hash-ref stats "a"))
  (set! now taken)
  (read-by root dir)
  (set! now (+ T (* 100 second-ns)))
  (and (member "a" (read-by root dir)) #t))

(check-true (read-again? (+ T (* 2 second-ns) -1)) "just inside two seconds: not reused")
(check-false (read-again? (+ T (* 2 second-ns))) "two seconds later: reused")
(check-true (read-again? #:ctime (+ T (* 9 second-ns)) (+ T (* 10 second-ns)))
            "an old modification time does not cover a recent change time")
(check-true (read-again? #:mtime (+ T (* 9 second-ns)) (+ T (* 10 second-ns)))
            "nor an old change time a recent modification time")
(check-true (read-again? (- T second-ns)) "times ahead of the clock are never old enough")

;; the moment is the clock BEFORE the file is read: a long read does not make the
;; entry old enough
(let-values ([(root dir) (fresh!)])
  (delete-file (build-path dir "b"))    ; one file, so one reading of the clock
  (set! now (+ T (quotient second-ns 2)))
  (set! on-read (lambda (_) (set! now (+ now (* 10 second-ns)))))
  (read-by root dir)
  (set! on-read void)
  (check-equal? (read-by root dir) '("a")
                "the margin counts from before the read, so it is read again")
  (check-equal? (read-by root dir) '() "and the entry taken then is reused"))

;; --- a file that changed while it was read stores no entry ----------------------

(let-values ([(root dir) (fresh!)])
  (set! on-read (lambda (name)
                  (when (equal? name "a")
                    (hash-set! stats "a" (struct-copy file-stat base [ctime-ns (add1 T)])))))
  (define-values (pairs _reads) (walk! root dir))
  (check-equal? (cdr (assoc "a" pairs)) (hash-of "A") "its hash is still answered")
  (check-equal? (map car (stored-rows root dir)) '("b") "and nothing is stored for it")
  (set! on-read void)
  (hash-remove! stats "a")              ; `stat' says what it said before the read
  (check-equal? (read-by root dir) '("a") "so it is read again"))

;; --- without reuse, every file is read and the store brought up to date ----------

(let-values ([(root dir) (fresh!)])
  (read-by root dir)
  (define file (dir-hash-store-file (store root) dir))
  (define inode (hash-ref (file-or-directory-stat file) 'inode))
  (check-equal? (read-by root dir #:reuse? #f) '("a" "b") "nothing is reused")
  (check-equal? (hash-ref (file-or-directory-stat file) 'inode) inode
                "a walk that found nothing new leaves the store's file as it is")
  ;; the bytes change and `stat' does not (a write through a shared mapping)
  (put! (build-path dir "a") "Z")
  (define-values (reused _r1) (walk! root dir))
  (check-equal? (cdr (assoc "a" reused)) (hash-of "A") "reuse cannot see it")
  (define-values (all-read _r2) (walk! root dir #:reuse? #f))
  (check-equal? (cdr (assoc "a" all-read)) (hash-of "Z") "a walk that reads does")
  (define-values (after after-reads) (walk! root dir))
  (check-equal? after-reads '())
  (check-equal? (cdr (assoc "a" after)) (hash-of "Z") "and it replaced the entry"))

;; --- a store that cannot be trusted reads as empty ------------------------------

(define (rewrite-store! root dir change)
  (define file (dir-hash-store-file (store root) dir))
  (write-store! file (change (read-store file))))

(for ([damage (in-list
               (list (cons "a torn store"
                           (lambda (root dir)
                             (define file (dir-hash-store-file (store root) dir))
                             (define bytes (file->bytes file))
                             (call-with-output-file file #:exists 'replace
                               (lambda (o)
                                 (write-bytes (subbytes bytes 0 (quotient (bytes-length bytes) 2)) o)))))
                     (cons "a store that is not a table"
                           (lambda (root dir) (rewrite-store! root dir (lambda (_) '(1 2)))))
                     (cons "a row of the wrong shape"
                           (lambda (root dir)
                             (rewrite-store! root dir (lambda (d) (hash-set d 'files '(("a" 1)))))))
                     (cons "another version"
                           (lambda (root dir)
                             (rewrite-store! root dir (lambda (d) (hash-set d 'version 999)))))
                     (cons "another directory's store"
                           (lambda (root dir)
                             (rewrite-store! root dir (lambda (d) (hash-set d 'dir #"/elsewhere/")))))))])
  (define-values (root dir) (fresh!))
  (read-by root dir)
  ((cdr damage) root dir)
  (check-equal? (read-by root dir) '("a" "b") (format "~a reads as empty" (car damage)))
  (check-equal? (read-by root dir) '() (format "~a is written afresh" (car damage))))

(let-values ([(root dir) (fresh!)])
  (read-by root dir)
  (check-equal? (read-by root dir #:boot-id "boot-2") '("a" "b")
                "a store from another boot reads as empty"))

(let-values ([(root dir) (fresh!)])
  (define-values (pairs first-reads) (walk! root dir #:boot-id #f))
  (check-equal? pairs (tree-hashes dir))
  (check-equal? (read-by root dir #:boot-id #f) '("a" "b")
                "where the boot id cannot be read, nothing is reused")
  (check-false (directory-exists? root) "and nothing is stored")
  (check-false (dir-hash-store-reuses? (store root #:boot-id #f))))

;; --- the listing is always walked -----------------------------------------------

(let-values ([(root dir) (fresh!)])
  (read-by root dir)
  (put! (build-path dir "c") "C")
  (delete-file (build-path dir "b"))
  (define-values (pairs files) (walk! root dir))
  (check-equal? files '("c") "a new file is seen and read")
  (check-equal? (map car pairs) '("a" "c") "a missing file is seen")
  (check-equal? (map car (stored-rows root dir)) '("a" "c")
                "and a file that left the listing loses its entry")
  (delete-directory/files dir)
  (define-values (gone _r) (walk! root dir))
  (check-false gone "no directory -> #f")
  (check-false (file-exists? (dir-hash-store-file (store root) dir))
               "and its entries are dropped"))

;; two directories have two stores, and the same directory spelled two ways one
(let-values ([(root dir) (fresh!)])
  (define other (build-path dir 'up "other"))
  (check-not-equal? (dir-hash-store-file (store root) dir)
                    (dir-hash-store-file (store root) other))
  (check-equal? (dir-hash-store-file (store root) dir)
                (dir-hash-store-file (store root) (path->directory-path dir))))

;; --- the real `stat': a change that keeps the size is seen through the times ----

(define (an-hour-ahead)
  (+ (* (floor (inexact->exact (current-inexact-milliseconds))) 1000000)
     (* 3600 second-ns)))
;; The clock stands an hour ahead, so an entry is old enough to reuse as soon as it
;; is taken. The margin is what protects a write made in the same tick of the
;; kernel's clock as the one before it, so without the margin the test waits out a
;; tick between writing and writing again.
(define (tick!) (sleep 0.05))

(let ()
  (define dir (build-path tmp "real" "d"))
  (define root (build-path tmp "real" "store"))
  (define a (build-path dir "a"))
  (put! a "before")
  (define (look)
    (define s (make-dir-hash-store root #:reuse? #t #:clock an-hour-ahead #:boot-id "boot-1"))
    (define pairs (stored-tree-hashes s dir))
    (list (cdr (assoc "a" pairs)) (dir-hash-store-read s)))
  (check-equal? (look) (list (hash-of "before") 1))
  (check-equal? (look) (list (hash-of "before") 0))
  (define mtime (file-or-directory-modify-seconds a))
  (tick!)
  (put! a "after!")
  (file-or-directory-modify-seconds a mtime)
  (check-equal? (look) (list (hash-of "after!") 1)
                "the same size and the modification time put back: the change time tells"))

;; --- through a build ------------------------------------------------------------
;; raw (an upstream 'dir, which no task writes) -> copy -> days -> count -> total

(define runtimes (hash 'sh (runtime 'sh '("/bin/sh" "-c") "sh")))
(define g
  (build-graph
   (list (make-task 'copy 'transform #:inputs '(raw) #:outputs '(days)
                    #:invoke (recipe 'sh (list "rm -rf \"$EXPORT_DIR/days\" && cp -r \"$RAW\" \"$EXPORT_DIR/days\"")))
         (make-task 'count 'transform #:inputs '(days) #:outputs '(total)
                    #:invoke (recipe 'sh (list "cat \"$EXPORT_DIR\"/days/* > \"$EXPORT_DIR/total\""))))
   (list (make-artifact 'raw 'dir #:provenance 'upstream)
         (make-artifact 'days 'dir)
         (make-artifact 'total 'file))))

(define site (build-path tmp "site"))
(define raw (build-path site "raw"))
(define export-dir (build-path site "export"))
(define state (build-path site "state"))
(make-directory* export-dir)
(put! (build-path raw "a") "A")
(put! (build-path raw "b") "B")

(define (path-of a _dir)
  (case a
    [(raw) raw]
    [(days) (build-path export-dir "days")]
    [(total) (build-path export-dir "total")]
    [else #f]))
(define project
  (make-project 'dir-hash-test #:graph g #:runtimes runtimes #:path path-of
                #:source-date-epoch (lambda () "1700000000")
                #:checkout tmp #:checkout-env "DIR_HASH_TEST_DIR"
                #:default-state-dir state))

;; build! : one `--build' -> (values status store). `stat' stands for what the
;; kernel says of a file.
(define (build! #:reuse? reuse?
                #:stat [stat read-file-stat]
                #:yield-after [yield-after #f])
  (define s (make-dir-hash-store (build-path state "cache" "dir-hashes")
                                 #:reuse? reuse? #:stat stat
                                 #:clock an-hour-ahead #:boot-id "boot-1"))
  (define env (make-build-env path-of export-dir (build-path state "cache")
                              #:dir-hash-store s))
  (define asked 0)
  (define-values (status _r _pb _pbl)
    (parameterize ([current-output-port (open-output-nowhere)])
      (build-plan! project g '(copy count) runtimes
                   #:env (list (cons "EXPORT_DIR" (path->string export-dir))
                               (cons "RAW" (path->string raw)))
                   #:context env #:state-dir state #:target 'all
                   #:source-epoch "1700000000"
                   #:yield? (lambda ()
                              (set! asked (add1 asked))
                              (and yield-after (> asked yield-after))))))
  (values status s))
(define (statuses status) (list (hash-ref status 'copy) (hash-ref status 'count)))
(define (history-lines)
  (for/list ([line (in-list (file->lines (build-path state "history.rktd")))])
    (read (open-input-string line))))
(define (last-mode) (hash-ref (last (history-lines)) 'reuse-dir-hashes 'absent))

;; a build that yields leaves a usable store
(tick!)
(let-values ([(status _s) (build! #:reuse? #t #:yield-after 1)])
  (check-equal? (statuses status) '(ok yielded)))
(tick!)
(let-values ([(status s) (build! #:reuse? #t)])
  (check-equal? (statuses status) '(cached ok))
  (check-true (positive? (dir-hash-store-reused s)) "what the yielded build stored is used")
  (check-equal? (file->string (build-path export-dir "total")) "AB"))
(tick!)
(let-values ([(status s) (build! #:reuse? #t)])
  (check-equal? (statuses status) '(cached cached))
  (check-equal? (dir-hash-store-read s) 0 "a build with nothing to do reads no file"))

;; the history line says when a build reused, and is as it was when not
(check-equal? (last-mode) #t)
(let-values ([(status s) (build! #:reuse? #f)])
  (check-equal? (statuses status) '(cached cached))
  (check-equal? (dir-hash-store-reused s) 0)
  (check-equal? (dir-hash-store-read s) 6
                "every file at every look: raw/ once, days/ for its producer and its consumer")
  (check-equal? (last-mode) 'absent))

;; --- a wrong stored hash is used, then corrected by a build that reads ----------

(define (recorded-raw)                  ; what `copy' is recorded as having read
  (cdr (assq 'raw (hash-ref (read-cache-entry (build-path state "cache") 'copy) 'input-hashes))))
(define (history-raw-a)                 ; raw/a's hash on the history's last record of `copy'
  (define r (for/first ([r (in-list (build-record-records (history-last state)))]
                        #:when (eq? (trace-record-task r) 'copy))
              r))
  (cdr (assoc "a" (cdr (assq 'raw (trace-record-input-key-hashes r))))))
(define raw-store
  (dir-hash-store-file (make-dir-hash-store (build-path state "cache" "dir-hashes")) raw))
(define (stored-a)
  (for/first ([row (in-list (hash-ref (read-store raw-store) 'files))]
              #:when (equal? (car row) "a"))
    (list-ref row 6)))

(define right (recorded-raw))
(define planted (hash-of "not what raw/a holds"))
(let ([d (read-store raw-store)])
  (write-store! raw-store
                (hash-set d 'files (for/list ([row (in-list (hash-ref d 'files))])
                                     (if (equal? (car row) "a") (list-set row 6 planted) row)))))
(let-values ([(status _s) (build! #:reuse? #t)])
  (check-equal? (statuses status) '(ok cached) "the planted hash reads as a change to raw")
  (check-equal? (stored-a) planted)
  (check-not-equal? (recorded-raw) right)
  (check-equal? (history-raw-a) planted))
(let-values ([(status _s) (build! #:reuse? #f)])
  (check-equal? (statuses status) '(ok cached) "a build that reads sees another input, and reruns")
  (check-equal? (stored-a) (hash-of "A") "corrected in the store,")
  (check-equal? (recorded-raw) right "in the cache entry,")
  (check-equal? (history-raw-a) (hash-of "A") "and in the history"))

;; --- a change `stat' does not show is missed with reuse, and only with it -------

(define frozen (make-hash))
(define (frozen-stat path) (hash-ref! frozen path (lambda () (read-file-stat path))))
(let-values ([(status _s) (build! #:reuse? #t #:stat frozen-stat)]) (void))
(put! (build-path export-dir "days" "a") "Z")
(let-values ([(status _s) (build! #:reuse? #t #:stat frozen-stat)])
  (check-equal? (statuses status) '(cached cached) "a wrong reuse is not reported"))
(let-values ([(status _s) (build! #:reuse? #f #:stat frozen-stat)])
  (check-equal? (statuses status) '(ok cached) "the next build without the flag reruns the task")
  (check-equal? (file->string (build-path export-dir "days" "a")) "A"))

;; --- a tamper that keeps the size, against an entry old enough to reuse ---------

(let-values ([(status s) (build! #:reuse? #t)])
  (check-equal? (statuses status) '(cached cached)))
(tick!)
(put! (build-path export-dir "days" "a") "Z")
(let-values ([(status s) (build! #:reuse? #t)])
  (check-equal? (statuses status) '(ok cached) "seen through the changed times")
  (check-equal? (file->string (build-path export-dir "days" "a")) "A"))

(delete-directory/files tmp)
