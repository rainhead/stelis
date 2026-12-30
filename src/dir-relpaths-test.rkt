#lang racket/base

;; Tests for dir-relpaths (tree-digest.rkt), the directory walk that every
;; directory observation starts with (st-mxr.11).
;;
;; The walk was rewritten to make it cheaper, and the rewrite had to return what
;; the first version returned in every case. `first-dir-relpaths' below is that
;; first version, kept as the reference: the cases here assert a literal list
;; where the answer is the same on every machine, and in every case compare the
;; two, including the error message when the first version raised one.

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/string
         "tree-digest.rkt")

(define (first-dir-relpaths dir #:exclude [exclude '()])
  (define root (path->complete-path dir))
  (define roots (map (lambda (e) (explode-path (path->complete-path e))) exclude))
  (define (excluded? f)
    (define fe (explode-path f))
    (for/or ([re (in-list roots)])
      (and (>= (length fe) (length re))
           (equal? re (take fe (length re))))))
  (sort (for/list ([f (in-directory dir)]
                   #:when (file-exists? f)
                   #:unless (excluded? (path->complete-path f)))
          (string-join (map path->string
                            (explode-path (find-relative-path root (path->complete-path f))))
                       "/"))
        string<?))

;; What a walk did: the list it returned, or the message of what it raised.
(define (outcome walk dir exclude)
  (with-handlers ([exn:fail? (lambda (e) (list 'raised (exn-message e)))])
    (list 'returned (walk dir #:exclude exclude))))

(define-check (check-same dir exclude)
  (check-equal? (outcome dir-relpaths dir exclude)
                (outcome first-dir-relpaths dir exclude)))

(define (check-lists dir expected #:exclude [exclude '()])
  (check-equal? (dir-relpaths dir #:exclude exclude) expected)
  (check-same dir exclude))

(define (check-raises dir pattern #:exclude [exclude '()])
  (check-exn pattern (lambda () (dir-relpaths dir #:exclude exclude)))
  (check-same dir exclude))

(define (put path [content "x"])
  (make-parent-directory* path)
  (display-to-file content path #:exists 'truncate))

(define (link target path)
  (make-file-or-directory-link target path))

(define (call-in-temporary-directory proc)
  (define base (make-temporary-directory "stelis-relpaths~a"))
  (dynamic-wind
   void
   (lambda () (parameterize ([current-directory base]) (proc base)))
   (lambda () (delete-directory/files base))))

;; Names that are not ASCII are created from their UTF-8 bytes, so that the file
;; on disk has the same name in every locale.  The listing is not the same: in a
;; C locale, such as the one in Stelis's image, the walk lists each byte of a
;; non-ASCII character as U+FFFD, so what is expected here is whatever
;; `path->string' makes of those bytes.
(define (utf-8-path name)
  (bytes->path (string->bytes/utf-8 name)))

;; The cases ------------------------------------------------------------------

(call-in-temporary-directory
 (lambda (base)
   (put "t/a")
   (put "t/sub/b")
   (put "t/sub/deep/c")
   (make-directory "t/empty")
   (make-directory* "t/only-directories/inside")
   (put "outside/r")
   (link "../outside" "t/dlink")   ; a directory outside the tree
   (link "a" "t/flink")
   (link "nowhere" "t/broken")
   (link "b-link" "t/a-link")      ; two links that point at each other
   (link "a-link" "t/b-link")
   (put "t/assets/bundle.js")
   (put "t/assets/deeper/chunk.js")
   (put "t/assetsX.html")
   (define spaced (utf-8-path " spaced é"))
   (put (build-path "t" spaced))
   (put "t/back\\slash")
   (put "t/new\nline")
   (put "t/~tilde")
   (put "t/.hidden")
   (put "t/Z")

   (define assets '("assets/bundle.js" "assets/deeper/chunk.js"))
   (define (listing #:without [without '()])
     (remove* without
              (append (list (path->string spaced))
                      '(".hidden" "Z" "a")
                      assets
                      '("assetsX.html" "back\\slash" "dlink/r" "flink"
                        "new\nline" "sub/b" "sub/deep/c" "~tilde"))))

   ;; Links to files and to directories are followed; broken links, links that
   ;; loop and empty directories contribute nothing.
   (check-lists "t" (listing))
   (check-lists "t/" (listing))
   (check-lists "t//" (listing))
   (check-lists (build-path base "t") (listing))
   (check-lists (path->string (build-path base "t")) (listing))
   (check-lists "t/dlink" '("r"))
   (check-lists "t//sub" '("b" "deep/c"))
   (check-lists "t/empty" '())
   (check-lists "t/only-directories" '())

   ;; Excluded roots: relative or complete, with or without a trailing slash,
   ;; and by whole path elements.
   (for ([root (list "t/assets" "t/assets/" (build-path base "t/assets")
                     (string-append (path->string (build-path base "t")) "//assets//"))])
     (check-lists "t" (listing #:without assets) #:exclude (list root)))
   ;; an excluded root may be a single file, or lie behind a link
   (check-lists "t" (listing #:without '("sub/deep/c" "dlink/r"))
                #:exclude '("t/sub/deep/c" "t/dlink/r"))
   (check-lists "t" (listing #:without '("dlink/r")) #:exclude '("t/dlink"))
   ;; the link is excluded by its own path, not by where it points
   (check-lists "t" (listing) #:exclude '("outside"))
   ;; roots that do not exist, or only begin like one that does
   (check-lists "t" (listing) #:exclude '("t/nothing" "t/su" "t/a/below-a-file" "nowhere/at/all"))
   (check-lists "t" (listing #:without '("sub/b" "sub/deep/c"))
                #:exclude '("t/sub" "t/sub/deep"))
   (check-lists "t" (listing #:without (cons "a" assets)) #:exclude '("t/assets" "t/a"))
   ;; excluding the walked directory, or one above it, leaves nothing
   (check-lists "t" '() #:exclude '("t"))
   (check-lists "t" '() #:exclude (list base))
   (check-lists "t" '() #:exclude '("/"))
   ;; an excluded root is not simplified, so "." and ".." in it match no file
   (check-lists "t" (listing) #:exclude '("t/./sub"))
   (check-lists "t" (listing) #:exclude '("t/sub/../sub"))
   (check-lists "t" (listing) #:exclude '("."))

   ;; "." or ".." in the walked directory's path raises, unless no file would be
   ;; listed.
   (for ([dir (list "./t" "t/sub/.." "t/./sub" "." "t/sub/.")])
     (check-raises dir #rx"find-relative-path: contract violation"))
   (check-lists "t/empty/." '())
   (check-lists "./t" '() #:exclude '("./t"))

   ;; A directory that is missing, or is a file, raises.
   (check-raises "nope" #rx"directory-list: could not open directory")
   (check-raises "t/a" #rx"directory-list: could not open directory")
   (check-raises "t/broken" #rx"directory-list: could not open directory")))

;; A name that is not UTF-8 is listed with U+FFFD in place of the bad byte. Some
;; filesystems (APFS) refuse to create such a name.
(call-in-temporary-directory
 (lambda (base)
   (make-directory "t")
   (define made?
     (with-handlers ([exn:fail:filesystem? (lambda (e) #f)])
       (put (build-path "t" (bytes->path #"bad\377")))
       #t))
   (when made?
     (check-lists "t" '("bad\uFFFD")))))

;; A named pipe is not a directory, so it is listed like any file. (Hashing it
;; would block; listing it does not.)
(call-in-temporary-directory
 (lambda (base)
   (define mkfifo (find-executable-path "mkfifo"))
   (when mkfifo
     (make-directory "t")
     (define-values (process out in err) (subprocess #f #f #f mkfifo "t/pipe"))
     (subprocess-wait process)
     (close-input-port out)
     (close-output-port in)
     (close-input-port err)
     (link "pipe" "t/pipe-link")
     (check-lists "t" '("pipe" "pipe-link")))))

;; A link to an ancestor is followed until the system refuses the path as having
;; too many links. How many that is depends on the system.
(call-in-temporary-directory
 (lambda (base)
   (put "t/x")
   (link "." "t/self")
   (check-same "t" '())
   (check-same "t" '("t/self/self"))
   (check-true (> (length (dir-relpaths "t")) 2))))

;; Directories that may not be read or searched. Root may read them anyway, so
;; these only compare the two walks.
(call-in-temporary-directory
 (lambda (base)
   (put "unreadable/t/a")
   (put "unreadable/t/closed/b")
   (put "unsearchable/t/a")
   (put "unsearchable/t/d/b")
   (define (modes unreadable unsearchable)
     (file-or-directory-permissions "unreadable/t/closed" unreadable)
     (file-or-directory-permissions "unsearchable/t" unsearchable))
   (dynamic-wind
    (lambda () (modes #o000 #o600))
    (lambda ()
      (check-same "unreadable/t" '())
      ;; the walk still reads an excluded directory, so it still raises
      (check-same "unreadable/t" '("unreadable/t/closed"))
      (check-same "unsearchable/t" '()))
    (lambda () (modes #o755 #o755)))))

;; A path too long for the system names nothing, and nothing is listed under it.
(call-in-temporary-directory
 (lambda (base)
   (make-directory "t")
   (define name (make-string 200 #\n))
   ;; build the chain from the inside out, so that no call needs a long path
   (put (build-path "chain" "leaf"))
   (for ([i (in-range 30)])
     (make-directory "next")
     (rename-file-or-directory "chain" (build-path "next" name))
     (rename-file-or-directory "next" "chain"))
   (rename-file-or-directory "chain" "t/chain")
   (check-same "t" '())
   ;; take it apart again from the outside in, for the same reason
   (rename-file-or-directory "t/chain" "chain")
   (for ([i (in-range 30)])
     (rename-file-or-directory (build-path "chain" name) "next")
     (delete-directory "chain")
     (rename-file-or-directory "next" "chain"))))

;; Random trees ---------------------------------------------------------------

;; Small trees with nested directories, links and excluded roots, the same ones on
;; every run. A link points only at something already finished, so no link leads
;; back to an ancestor of itself.
(define (random-tree)
  (define finished '())  ; complete paths a link may point at
  (define every '())     ; every path created, a candidate for exclusion
  (let fill ([dir (build-path (current-directory) "t")] [depth 0])
    (make-directory dir)
    (for ([name (in-list (list "a" "a.x" "ab" "b" "c d" (utf-8-path "é")))]
          #:when (< (random 10) 6))
      (define path (build-path dir name))
      (set! every (cons path every))
      (case (random 7)
        [(0 1) (if (< depth 3) (fill path (add1 depth)) (make-directory path))]
        [(2) (if (null? finished)
                 (link "nowhere" path)
                 (link (list-ref finished (random (length finished))) path))]
        [else (put path)])
      (set! finished (cons path finished))))
  every)

(define (random-root every)
  (define chosen
    (if (or (null? every) (zero? (random 8)))
        (build-path (current-directory) "t" "absent")
        (list-ref every (random (length every)))))
  ;; sometimes a path below the chosen one, which may run through a link
  (define deeper (if (zero? (random 4)) (build-path chosen "a") chosen))
  (define text (path->string deeper))
  (case (random 3)
    [(0) text]
    [(1) (string-append text "/")]
    [else (find-relative-path (current-directory) deeper)]))

(parameterize ([current-pseudo-random-generator (make-pseudo-random-generator)])
  (random-seed 20261229)
  (for ([trial (in-range 60)])
    (call-in-temporary-directory
     (lambda (base)
       (define every (random-tree))
       (for ([_ (in-range 6)])
         (define exclude (for/list ([_ (in-range (random 4))]) (random-root every)))
         (check-same "t" exclude)
         (check-same (build-path base "t") exclude))))))
