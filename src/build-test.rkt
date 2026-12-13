#lang racket/base

;; build-plan! end to end (st-0x1): the code `--build` runs, from the partial-run
;; decision to the history's record, driven over several builds of one small graph
;; and checked against a from-scratch build of the same inputs. This is the first
;; step of the property tests; it also pins st-d9r at the level where it lived.
;;
;; The graph: `mk' copies the upstream dir `raw' into `days' (one file per key);
;; `day' is partial-capable and writes out/<key> = days/<key> + "+" + the mask, so
;; every output key depends on its own key of `days' and on all of `mask' (which
;; has no keys). `day' logs the STELIS_REBUILD_KEYS it was handed, so the test can
;; tell a partial run from a full one.

(require rackunit
         racket/file
         racket/list
         racket/string
         "model.rkt"
         "project.rkt"
         "cache.rkt"
         "exec.rkt"
         "build.rkt")

(define mk-script #<<SH
rm -rf "$EXPORT_DIR/days" && mkdir -p "$EXPORT_DIR/days" && cp "$RAW"/* "$EXPORT_DIR/days/"
SH
  )

(define day-script #<<SH
if [ -n "${STELIS_REBUILD_KEYS+set}" ]; then
  printf 'partial:%s\n' "$(printf '%s' "$STELIS_REBUILD_KEYS" | tr '\n' ',')" >> "$LOG"
  keys="$STELIS_REBUILD_KEYS"
else
  printf 'full\n' >> "$LOG"
  rm -rf "$EXPORT_DIR/out"
  keys=$(ls "$EXPORT_DIR/days")
fi
mkdir -p "$EXPORT_DIR/out"
printf '%s\n' "$keys" | while IFS= read -r k; do
  [ -n "$k" ] || continue
  if [ -f "$EXPORT_DIR/days/$k" ]; then
    printf '%s+%s' "$(cat "$EXPORT_DIR/days/$k")" "$(cat "$MASK")" > "$EXPORT_DIR/out/$k"
  else
    rm -f "$EXPORT_DIR/out/$k"
  fi
done
SH
  )

(define runtimes (hash 'sh (runtime 'sh '("/bin/sh" "-c") "sh")))
(define g
  (build-graph
   (list (make-task 'mk 'transform #:inputs '(raw) #:outputs '(days)
                    #:invoke (recipe 'sh (list mk-script)))
         (make-task 'day 'transform #:inputs '(days mask) #:outputs '(out)
                    #:invoke (recipe 'sh (list day-script))))
   (list (make-artifact 'raw 'dir #:provenance 'upstream)
         (make-artifact 'mask 'file #:provenance 'upstream)
         (make-artifact 'days 'dir)
         (make-artifact 'out 'dir))))

(define root (make-temporary-file "stelis-build-~a" 'directory))
(define raw (build-path root "raw"))
(define mask (build-path root "mask.txt"))
(make-directory raw)

;; one place a build lives: its EXPORT_DIR, state dir and the log `day' appends to
(struct site (export state log))
(define (new-site name)
  (define s (site (build-path root name "export") (build-path root name ".stelis")
                  (build-path root name "day.log")))
  (make-directory* (site-export s))
  s)

(define (path-of export-dir)
  (lambda (a _dir)
    (case a
      [(raw) raw] [(mask) mask]
      [(days) (build-path export-dir "days")] [(out) (build-path export-dir "out")]
      [else #f])))

(define (project-at s)
  (make-project 'build-test #:graph g #:runtimes runtimes
                #:path (path-of (site-export s))
                #:partial-tasks '(day)
                #:source-date-epoch (lambda () "1700000000")
                #:checkout root #:checkout-env "BUILD_TEST_DIR"
                #:default-state-dir (site-state s)))

;; build! : site -> (hash symbol status)
(define (build! s)
  (define p (project-at s))
  (define env (make-build-env (path-of (site-export s)) (site-export s)
                              (build-path (site-state s) "cache")))
  (define-values (status _records _pb _pbl)
    (build-plan! p g '(mk day) runtimes
                 #:env (list (cons "EXPORT_DIR" (path->string (site-export s)))
                             (cons "RAW" (path->string raw))
                             (cons "MASK" (path->string mask))
                             (cons "LOG" (path->string (site-log s))))
                 #:context env
                 #:state-dir (site-state s)
                 #:target 'all
                 #:source-epoch "1700000000"))
  status)

;; the last line `day' logged: "full" or "partial:<keys, comma-separated>"
(define (last-run s) (last (file->lines (site-log s))))

;; out/'s files and contents, sorted, to compare with a from-scratch build
(define (outputs s)
  (define dir (build-path (site-export s) "out"))
  (sort (for/list ([f (in-list (directory-list dir))])
          (cons (path->string f) (file->string (build-path dir f))))
        string<? #:key car))

(define (from-scratch-matches? s)
  (define fresh (new-site (format "fresh-~a" (current-inexact-milliseconds))))
  (build! fresh)
  (equal? (outputs s) (outputs fresh)))

(define (put! k v) (display-to-file v (build-path raw k) #:exists 'replace))

(define live (new-site "live"))

;; build 1: everything new, so a full run
(put! "a" "A1") (put! "b" "B1") (put! "c" "C1")
(display-to-file "M1" mask #:exists 'replace)
(void (build! live))
(check-equal? (last-run live) "full" "a first build runs in full")
(check-equal? (outputs live) '(("a" . "A1+M1") ("b" . "B1+M1") ("c" . "C1+M1")))

;; build 2: one key of a keyed input changes -> a partial run of that key. This is
;; the case the history makes possible: without history-append! after build 1
;; there is no basis, and the run would quietly be full.
(put! "b" "B2")
(void (build! live))
(check-equal? (last-run live) "partial:b" "one keyed change -> a partial run of that key")
(check-true (from-scratch-matches? live))

;; build 3: a keyed and an unkeyed input change together -> a full run (st-d9r).
;; Under the old rule this ran partially for "a" alone, and out/b and out/c kept
;; the old mask.
(put! "a" "A3")
(display-to-file "M3" mask #:exists 'replace)
(void (build! live))
(check-equal? (last-run live) "full" "an unkeyed input changed too -> a full run (st-d9r)")
(check-equal? (outputs live) '(("a" . "A3+M3") ("b" . "B2+M3") ("c" . "C1+M3")))
(check-true (from-scratch-matches? live))

;; build 4: a key removed upstream reaches `day' as a key to rebuild (the reader
;; arm), and the script deletes its output
(delete-file (build-path raw "c"))
(void (build! live))
(check-equal? (last-run live) "partial:c" "a removed key is handed back to rebuild")
(check-true (from-scratch-matches? live))

;; build 5: nothing changed -> nothing runs
(let ([status (build! live)])
  (check-equal? (sort (hash-values status) symbol<?) '(cached cached)
                "a build right after a build runs nothing"))

(delete-directory/files root)
