#lang racket/base

;; Stored content hashes for the files of 'dir artifacts (st-mxr.10; ADR 0005's
;; 2026-12-29 amendment).
;;
;; A directory's digest is made of the content hash of each of its files, and a
;; save's build on salishsea's Fly machine hashed 4,306 unchanged day files several
;; times. So a `--build' keeps, per directory, each file's hash beside what `stat'
;; said about the file when the hash was taken. A build given `--reuse-dir-hashes'
;; uses a stored hash instead of reading the file when
;;   - the file's size, modification time, change time, inode and device are all
;;     what they were, and
;;   - the hash was taken at least two seconds after both of those times.
;; Every other build reads every file and replaces what is stored. A file's address
;; stays its content hash; what `stat' says only decides whether a stored hash may
;; stand for reading the file. The listing is always walked, so a new or missing
;; file is always seen.
;;
;; The two seconds are because the kernel stamps a file with a clock that moves in
;; ticks: a write just after the hash was taken can leave the same times the write
;; before it left. An entry taken too soon after a write is stored and not reused;
;; the next walk reads the file again, and that entry can be reused.
;;
;; WHAT IS ASSUMED: nothing writes these files through a shared memory mapping,
;; which can change a file's bytes and none of the five fields.
;;
;; One file per directory under `root', named for the SHA-1 of the directory's
;; complete path. It holds a version, the kernel's boot id, the path, and one row
;; per file. It is written with `racket/fasl', because `read' took 110 ms over
;; 4,000 rows, as long as hashing the files, and `fasl->s-exp' takes 20. A store
;; that cannot be read back, or has another version, boot id or path, is read as
;; empty. Where there is no boot id (macOS), nothing is stored and
;; nothing is reused.

(require racket/fasl
         racket/file
         racket/match
         file/sha1
         "tree-digest.rkt")

(provide (struct-out file-stat)
         read-file-stat
         make-dir-hash-store
         dir-hash-store?
         dir-hash-store-reuses?
         dir-hash-store-reused
         dir-hash-store-read
         dir-hash-store-file
         stored-tree-hashes)

(define STORE-VERSION 1)
(define REUSE-MARGIN-NS 2000000000)

;; What must be unchanged for a stored hash to be reused. Times are whole
;; nanoseconds since the epoch.
(struct file-stat (size mtime-ns ctime-ns inode device) #:transparent)

;; A stored hash: what `stat' said before the file was read, the hash, and the
;; moment it was taken (the clock read before that `stat').
(struct entry (stat hash taken-ns) #:transparent)

(define (read-file-stat path)
  (define s (file-or-directory-stat path))
  (file-stat (hash-ref s 'size)
             (hash-ref s 'modify-time-nanoseconds)
             (hash-ref s 'change-time-nanoseconds)
             (hash-ref s 'inode)
             (hash-ref s 'device-id)))

(define (clock-ns)
  (* (floor (inexact->exact (current-inexact-milliseconds))) 1000000))

(define (read-boot-id)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (file->string "/proc/sys/kernel/random/boot_id")))

(define (read-content-hash path) (call-with-input-file path sha1))

;; tables : directory path (bytes) -> (hash relpath -> entry), as last loaded or
;; written; reused and read count files, for the build to report
(struct dir-hash-store (root reuse? clock stat read-hash boot-id tables
                             [reused #:mutable] [read #:mutable]))

;; make-dir-hash-store : path-string [#:reuse? boolean] ... -> dir-hash-store?
;; The clock, the `stat' reader, the content hash and the boot id are arguments so
;; a test can present any state of a file at any moment.
(define (make-dir-hash-store root
                             #:reuse? [reuse? #f]
                             #:clock [clock clock-ns]
                             #:stat [stat read-file-stat]
                             #:read-hash [read-hash read-content-hash]
                             #:boot-id [boot-id (read-boot-id)])
  (dir-hash-store root reuse? clock stat read-hash boot-id (make-hash) 0 0))

;; Will this store's build reuse anything? Asked for, and possible here.
(define (dir-hash-store-reuses? store)
  (and (dir-hash-store-reuse? store) (dir-hash-store-boot-id store) #t))

(define (dir-key dir)
  (path->bytes (path->directory-path (simplify-path (path->complete-path dir)))))

;; dir-hash-store-file : dir-hash-store? path-string -> path
;; Where `dir''s hashes are kept.
(define (dir-hash-store-file store dir)
  (build-path (dir-hash-store-root store)
              (string-append (sha1 (open-input-bytes (dir-key dir))) ".fasl")))

(define (load-table store file key)
  (with-handlers ([exn:fail? (lambda (_) (hash))])
    (define d (call-with-input-file file fasl->s-exp))
    (cond
      [(and (equal? (hash-ref d 'version) STORE-VERSION)
            (equal? (hash-ref d 'boot-id) (dir-hash-store-boot-id store))
            (equal? (hash-ref d 'dir) key))
       (for/hash ([row (in-list (hash-ref d 'files))])
         (match row
           [(list (? string? rel)
                  (? exact-integer? size) (? exact-integer? mtime) (? exact-integer? ctime)
                  (? exact-integer? inode) (? exact-integer? device)
                  (? string? h) (? exact-integer? taken))
            (values rel (entry (file-stat size mtime ctime inode device) h taken))]))]
      [else (hash)])))

;; A store that cannot be written is removed, so that what it held before is not
;; read as current: this walk read files the old rows may disagree with.
(define (write-table! store file key table)
  (with-handlers ([exn:fail? (lambda (_)
                               (with-handlers ([exn:fail? void])
                                 (delete-file file)))])
    (make-directory* (dir-hash-store-root store))
    (call-with-atomic-output-file file
      (lambda (out _)
        (s-exp->fasl (hash 'version STORE-VERSION
                           'boot-id (dir-hash-store-boot-id store)
                           'dir key
                           'files (for/list ([rel (in-list (sort (hash-keys table) string<?))])
                                    (match-define (entry (file-stat size mtime ctime inode device)
                                                         h taken)
                                      (hash-ref table rel))
                                    (list rel size mtime ctime inode device h taken)))
                     out)))))

(define (same-file-state? a b) (equal? a b))

;; May the stored hash `e' (or #f) stand for reading a file `stat' now describes
;; as `now'?
(define (reusable? e now)
  (and e
       (same-file-state? (entry-stat e) now)
       (>= (- (entry-taken-ns e) (file-stat-mtime-ns now)) REUSE-MARGIN-NS)
       (>= (- (entry-taken-ns e) (file-stat-ctime-ns now)) REUSE-MARGIN-NS)))

;; Which of the stored entry and a fresh one to keep. The old one only when the
;; new one says nothing more, so that a walk that found nothing changed leaves the
;; store's file as it is.
(define (entry-to-keep store old fresh)
  (if (and old
           (equal? (entry-hash old) (entry-hash fresh))
           (reusable? old (entry-stat fresh)))
      old
      fresh))

;; One file's hash, and the entry to store for it (#f for none).
(define (file-hash store path old)
  (define taken ((dir-hash-store-clock store)))
  (define before ((dir-hash-store-stat store) path))
  (cond
    [(and (dir-hash-store-reuse? store) (reusable? old before))
     (set-dir-hash-store-reused! store (add1 (dir-hash-store-reused store)))
     (values (entry-hash old) old)]
    [else
     (define h (read-and-count! store path))
     (define after ((dir-hash-store-stat store) path))
     ;; a file that changed while it was read: nothing to remember
     (values h (and (equal? before after)
                    (entry-to-keep store old (entry before h taken))))]))

(define (read-and-count! store path)
  (set-dir-hash-store-read! store (add1 (dir-hash-store-read store)))
  ((dir-hash-store-read-hash store) path))

;; stored-tree-hashes : dir-hash-store? path-string #:exclude (listof path)
;;   -> (or/c (listof (cons string string)) #f)
;; `tree-hashes' through the store: the same pairs, with each file's hash read or
;; reused, and the store brought up to date with what the walk found. A file that
;; has left the listing loses its entry.
(define (stored-tree-hashes store dir #:exclude [exclude '()])
  (cond
    [(not (directory-exists? dir))
     ;; every file has left the listing
     (when (dir-hash-store-boot-id store)
       (define file (dir-hash-store-file store dir))
       (hash-remove! (dir-hash-store-tables store) (dir-key dir))
       (when (file-exists? file) (delete-file file)))
     #f]
    [(not (dir-hash-store-boot-id store))
     (tree-hashes dir #:exclude exclude
                  #:file-hash (lambda (_rel path) (read-and-count! store path)))]
    [else
     (define key (dir-key dir))
     (define file (dir-hash-store-file store dir))
     (define old (hash-ref! (dir-hash-store-tables store) key
                            (lambda () (load-table store file key))))
     (define found (make-hash))
     (define pairs
       (tree-hashes dir #:exclude exclude
                    #:file-hash (lambda (rel path)
                                  (define-values (h e) (file-hash store path (hash-ref old rel #f)))
                                  (when e (hash-set! found rel e))
                                  h)))
     (define new (for/hash ([(rel e) (in-hash found)]) (values rel e)))
     (unless (equal? new old)
       (write-table! store file key new)
       (hash-set! (dir-hash-store-tables store) key new))
     pairs]))
