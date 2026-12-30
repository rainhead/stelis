#lang racket/base

;; Content-addressing for directory ('dir) artifacts (st-cly).
;;
;; A 'file artifact is hashed by its bytes (cache.rkt); a 'dir artifact is a whole
;; directory TREE — a data-dependent output SET (species-maps, place-maps, feeds:
;; each a directory of per-entity files under EXPORT_DIR). This gives such a tree a
;; single content hash the same way relation-digest.rkt gives a db-relation one: an
;; ORDER-INDEPENDENT digest, so the (possibly OS-dependent) order the filesystem
;; enumerates entries in never changes the result.
;;
;; Shape (st-1e5 moved the roll-up to keyed-block.rkt; see it for why):
;;   * every regular file under `dir' (recursively) contributes one
;;     relative-path -> sha1-of-bytes entry — both its LOCATION and its CONTENT, so
;;     a moved/renamed file changes the digest, not only an edited one.
;;   * those entries ARE the digest: the tree's address is the CID of them as a
;;     DRISL block, so order-independence comes from the encoding (DRISL sorts map
;;     keys) rather than from `dir-relpaths' happening to sort. The walk is still
;;     sorted, because fan-out-key.rkt wants it that way.
;;   * that sorted file walk is the shared substrate: fan-out-key.rkt (st-tul)
;;     matches templates against these relative paths by NAME (it needs no hashes),
;;     while this digest pairs each with its content hash. Eventual H2 delta
;;     propagation is what consumes the full (path -> hash) pairs.
;;
;; Absent/empty: #f when `dir' isn't an existing directory (nothing to address);
;; an existing but empty directory digests as the CID of the empty block — a real
;; address for "a directory with nothing in it", distinct from #f's "no directory".

(require racket/path
         racket/list
         racket/string
         file/sha1
         "keyed-block.rkt")

(provide tree-digest tree-hashes dir-relpaths)

;; dir-relpaths : path-string -> (listof string)
;; Every regular file under `dir', as a SORTED list of "/"-joined relative paths
;; (posix separators, so a template like "genus/{}.svg" matches regardless of OS).
;; The single directory-walk primitive both tree-digest and fan-out-key.rkt share.
;;
;; Symbolic links are followed, to files and to directories.  "Regular" means
;; anything `file-exists?' accepts, so a named pipe is listed too.
;;
;; The walk builds each relative path from the names it passes on the way down,
;; so that nothing about a file's path is computed again for each file, and it
;; asks the filesystem once about an entry that is not a link (st-mxr.11).
(define (dir-relpaths dir #:exclude [exclude '()])
  (define root (path->complete-path dir))
  (define root-parts (explode-path root))
  ;; Excluded roots, as complete paths. A file is skipped when it lies under one
  ;; of them — which is how a 'dir artifact whose tree also holds ANOTHER
  ;; artifact's output names only its own extent (st-hdm: _site holds the pages,
  ;; but assets/ belongs to the bundle's task and data/ to the data placement step).
  ;; Derived from the graph rather than declared, so a new producer carves itself
  ;; out and cannot be forgotten — see dir-extent.rkt.
  ;; Exploded elements, not path objects: `/a/b` and `/a/b/` are not `equal?` in
  ;; Racket. Prefix-on-elements also means `assetsX.html` is not inside `assets/`.
  (define roots (map (lambda (e) (explode-path (path->complete-path e))) exclude))
  ;; An excluded root that is `dir', or lies above it, covers every file.
  (define all-excluded?
    (for/or ([re (in-list roots)])
      (list-prefix? re root-parts)))
  ;; For each excluded root below `dir', the names that lead from `dir' to it.
  (define below
    (for/list ([re (in-list roots)]
               #:when (and (list-prefix? root-parts re)
                           (> (length re) (length root-parts))))
      (list-tail re (length root-parts))))
  (define found '())
  ;; `prefix' is the relative path of the directory `full', ending in "/" unless
  ;; it is `dir' itself.  `below' holds what is left of the excluded roots that
  ;; run through `full'.  An excluded directory is still read, so that one that
  ;; cannot be read raises an error rather than passing unnoticed.
  (let walk ([full root] [prefix ""] [excluded? all-excluded?] [below below])
    (for ([name (in-list (directory-list full))])
      (define path (build-path full name))
      (define rest
        (for/list ([names (in-list below)]
                   #:when (equal? (car names) name))
          (cdr names)))
      ;; nothing left of an excluded root means this entry is that root
      (define skip? (or excluded? (ormap null? rest)))
      (define (enter)
        (walk path
              (if skip? prefix (string-append prefix (path->string name) "/"))
              skip?
              (filter pair? rest)))
      (define (keep)
        (unless skip?
          (set! found (cons (string-append prefix (path->string name)) found))))
      (case (file-or-directory-type path)
        [(file) (keep)]
        [(directory) (enter)]
        ;; the type of a link says nothing about what it points at
        [(link directory-link)
         (cond [(directory-exists? path) (enter)]
               [(file-exists? path) (keep)])]
        ;; #f: the entry is gone, or `full' may not be searched
        [else (void)])))
  ;; A `dir' written with "." or ".." in it is refused once there is a file to
  ;; name under it: `find-relative-path' raises on such a path.
  (unless (or (null? found) (andmap path? root-parts))
    (find-relative-path root root))
  (sort found string<?))

;; tree-hashes : path-string -> (or/c (listof (cons string string)) #f)
;; The per-file layer under the digest: each "/"-joined relative path paired with
;; its content hash, sorted by path (so the list is order-independent, same as the
;; digest). #f when `dir' isn't an existing directory. This is the (path -> hash)
;; map the digest rolls up — exposed so per-KEY observations (st-6dv) can record
;; which fan-out members changed, and H2 delta propagation can attribute change to
;; one key rather than rebuilding the whole set.
(define (tree-hashes dir #:exclude [exclude '()])
  (and (directory-exists? dir)
       (for/list ([rel (in-list (dir-relpaths dir #:exclude exclude))])
         (cons rel (call-with-input-file (rel->path dir rel) sha1)))))

;; tree-digest : path-string -> (or/c string #f)
;; The order-independent content hash of the directory tree rooted at `dir', or #f
;; when `dir' isn't an existing directory (the caller then treats it as absent —
;; e.g. an input that isn't content-addressable, forcing a conservative rerun).
;; It is the CID of `tree-hashes' as a keyed block (st-1e5) — so the digest does not
;; merely AGREE with the per-key pairs, it IS their address, and order-independence
;; is now the encoding's property rather than a habit of every caller.
(define (tree-digest dir #:exclude [exclude '()])
  (define pairs (tree-hashes dir #:exclude exclude))
  (and pairs (keyed-block-digest pairs)))

;; rebuild the on-disk path of a "/"-joined relative path under `dir'.
(define (rel->path dir rel) (apply build-path dir (string-split rel "/")))
