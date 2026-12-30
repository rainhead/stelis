#lang racket/base

;; A project kept in its own repository (st-ab3, ADR 0020): `--project <path>` loads a
;; module that provides `project', built against the engine required by collection.
;; The module here stands in for salishsea's graph living in salishsea-io: it is
;; written to a temporary directory outside this checkout and requires stelis/model
;; and stelis/project, never a relative path into src/. Each run goes through
;; scripts/with-this-engine.sh, which links the collection to this checkout for that
;; run: a standing link may name another checkout (on Hostess, the nightly's), and the
;; module would then be built against that engine and refused here (st-eaf).

(require rackunit
         racket/file
         racket/port
         racket/string
         racket/system
         racket/runtime-path
         "history.rkt"
         "model.rkt"
         "trace.rkt")

(define-runtime-path main-rkt "main.rkt")
(define-runtime-path with-this-engine "../scripts/with-this-engine.sh")

(define (cli . args)
  (define out (open-output-string))
  (define err (open-output-string))
  (define code
    (parameterize ([current-output-port out] [current-error-port err])
      (apply system*/exit-code (find-executable-path "bash") (path->string with-this-engine)
             "racket" (path->string main-rkt) args)))
  (values (get-output-string out) (get-output-string err) code))

(let ()
  (define tmp (make-temporary-file "stelis-project-module-~a" 'directory))
  (define module-file (build-path tmp "tiny.rkt"))
  (display-to-file
   (string-append
    "#lang racket/base\n"
    "(require stelis/model stelis/project)\n"
    "(provide project)\n"
    "(define g (build-graph\n"
    "  (list (make-task 'pack 'transform #:inputs '(raw) #:outputs '(out)\n"
    "                   #:invoke (recipe 'sh '(\"cat raw > out\"))))\n"
    "  (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'out 'file))))\n"
    "(define project\n"
    "  (make-project 'tiny #:graph g\n"
    "    #:runtimes (hash 'sh (runtime 'sh '(\"/bin/sh\" \"-c\") \"sh\"))\n"
    "    #:path (lambda (a dir) (case a [(raw) (build-path dir \"raw\")] [(out) (build-path dir \"out\")] [else #f]))\n"
    "    #:source-date-epoch (lambda () \"1700000000\")\n"
    "    #:checkout (current-directory) #:checkout-env \"TINY_DIR\"\n"
    "    #:default-state-dir (build-path (current-directory) \".stelis-tiny\")))\n")
   module-file)

  ;; the plan for the module's one target, by path
  (define-values (out err code) (cli "--project" (path->string module-file) "out"))
  (check-equal? code 0 (string-append "loads: " err))
  (check-true (regexp-match? #rx"1\\. pack" out) "the module's graph is the one planned")

  ;; `--history out:` asks about the rows with no key (st-hdm), and `--moved-keys` will
  ;; not answer for a derived file, whose keys can stand still while it changes: its
  ;; caller must rebuild in full. The history is written here, as a build would leave it.
  (define state (build-path tmp "state"))
  (define tiny
    (build-graph (list (make-task 'pack 'transform #:inputs '(raw) #:outputs '(out)))
                 (list (make-artifact 'raw 'file #:provenance 'upstream) (make-artifact 'out 'file))))
  (for ([keys (in-list '((("" . "1:5") ("osmia" . "1:2")) (("" . "2:7") ("osmia" . "1:2"))))])
    (void (history-append! state 'out tiny "0" #:project 'tiny
                           (list (trace-record 'pack #f #f 'ok '() #f (list (cons 'out "h"))
                                               (list (cons 'out keys)) '())))))
  (define (asked . args)
    (parameterize ([current-environment-variables (environment-variables-copy (current-environment-variables))])
      (putenv "STELIS_STATE_DIR" (path->string state))
      (apply cli "--project" (path->string module-file) args)))
  (define-values (history-out history-err history-code) (asked "--history" "out:"))
  (check-equal? history-code 0 history-err)
  (check-true (regexp-match? #rx"out: — changed at build 2, rows 5 → 7" history-out) history-out)
  (define-values (moved-out moved-err moved-code) (asked "--moved-keys" "out"))
  (check-equal? moved-code 1 "no list of keys to rebuild from")
  (check-equal? moved-out "" "and nothing a script could mistake for one")
  (check-true (regexp-match? #rx"Rebuild in full" moved-err) moved-err)

  ;; a path that is not a module, and a module without `project', are refused by name
  (define-values (_o2 err2 code2) (cli "--project" (path->string (build-path tmp "missing.rkt")) "out"))
  (check-equal? code2 1)
  (check-true (regexp-match? #rx"no such module" err2))
  (define bare (build-path tmp "bare.rkt"))
  (display-to-file "#lang racket/base\n(provide x)\n(define x 1)\n" bare)
  (define-values (_o3 err3 code3) (cli "--project" (path->string bare) "out"))
  (check-equal? code3 1)
  (check-true (regexp-match? #rx"provides no `project'" err3))

  ;; the engine registers no projects (st-6lr): a bare name is refused with a
  ;; pointer to the module path, and so is leaving --project out
  (define-values (_o4 err4 code4) (cli "--project" "beeatlas" "--commands" "--all"))
  (check-equal? code4 1)
  (check-true (regexp-match? #rx"registers no projects by name" err4))
  (define-values (_o5 err5 code5) (cli "--commands" "--all"))
  (check-equal? code5 1)
  (check-true (regexp-match? #rx"--project is required" err5))

  (delete-directory/files tmp))

;; --reuse-dir-hashes (st-mxr.10): a --build alone keeps the stored content hashes of
;; directory artifacts' files, says when it reuses them, and records that; --why,
;; and --explain neither read nor write them, and refuse the flag.
(let ()
  (define tmp (make-temporary-file "stelis-reuse-flag-~a" 'directory))
  (define module-file (build-path tmp "pages.rkt"))
  (define export-dir (build-path tmp "export"))
  (define state (build-path tmp "state"))
  (define store-dir (build-path state "cache" "dir-hashes"))
  (display-to-file
   (string-append
    "#lang racket/base\n"
    "(require stelis/model stelis/project)\n"
    "(provide project)\n"
    "(define g (build-graph\n"
    "  (list (make-task 'render 'transform #:outputs '(pages)\n"
    "                   #:invoke (recipe 'sh '(\"mkdir -p \\\"$EXPORT_DIR/pages\\\" && echo a > \\\"$EXPORT_DIR/pages/a\\\"\"))))\n"
    "  (list (make-artifact 'pages 'dir))))\n"
    "(define project\n"
    "  (make-project 'pages #:graph g\n"
    "    #:runtimes (hash 'sh (runtime 'sh '(\"/bin/sh\" \"-c\") \"sh\"))\n"
    "    #:path (lambda (a dir) (case a [(pages) (build-path dir \"pages\")] [else #f]))\n"
    "    #:source-date-epoch (lambda () \"1700000000\")\n"
    "    #:checkout (current-directory) #:checkout-env \"PAGES_DIR\"\n"
    "    #:default-state-dir (build-path (current-directory) \".stelis-pages\")))\n")
   module-file)
  (define (run . args)
    (parameterize ([current-environment-variables
                    (environment-variables-copy (current-environment-variables))])
      (putenv "STELIS_STATE_DIR" (path->string state))
      (define-values (out err code)
        (apply cli "--project" (path->string module-file)
               "--export-dir" (path->string export-dir) args))
      (list out err code)))
  (define (stored)
    (if (directory-exists? store-dir)
        (for/list ([f (in-list (directory-list store-dir #:build? #t))])
          (cons f (list (file->bytes f) (hash-ref (file-or-directory-stat f) 'inode))))
        '()))
  (define (last-line)
    (define lines (file->lines (build-path state "history.rktd")))
    (read (open-input-string (list-ref lines (sub1 (length lines))))))
  (define reusing-banner #rx"Reusing stored content hashes")

  (define first-build (run "--build" "pages"))
  (check-equal? (caddr first-build) 0 (cadr first-build))
  (check-false (regexp-match? reusing-banner (car first-build)))
  (check-false (hash-ref (last-line) 'reuse-dir-hashes #f))
  (define after-build (stored))
  (check-equal? (length after-build) 1 "a build without the flag stores the hashes")

  (define second-build (run "--reuse-dir-hashes" "--build" "pages"))
  (check-equal? (caddr second-build) 0 (cadr second-build))
  (check-true (regexp-match? reusing-banner (car second-build)) "the banner says so")
  (check-true (regexp-match? #rx"files of directory artifacts: [0-9]+ stored hash" (car second-build))
              (car second-build))
  (check-true (hash-ref (last-line) 'reuse-dir-hashes #f) "and the history records it")

  ;; a changed file: a mode that read the store would rewrite it
  (display-to-file "edited" (build-path export-dir "pages" "a") #:exists 'replace)
  (define before (stored))
  (for ([mode (in-list '("--why" "--explain"))])
    (define answered (run mode "pages"))
    (check-equal? (caddr answered) 0 (cadr answered))
    (check-equal? (stored) before (format "~a writes nothing to the store" mode))
    (define refused (run "--reuse-dir-hashes" mode "pages"))
    (check-not-equal? (caddr refused) 0)
    (check-true (regexp-match? #rx"--reuse-dir-hashes is for --build only" (cadr refused))))
  (delete-directory/files store-dir)
  (void (run "--why" "pages"))
  (check-false (directory-exists? store-dir) "--why creates no store")

  (delete-directory/files tmp))
