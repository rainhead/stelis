#lang racket/base

;; Sourced trait assertions (st-a7z, ADR 0021): the fact-directory format, and what
;; the taxon-reasoning node publishes from it.
;;
;; A project keeps one fact file per source in a directory, beside one glossary
;; (beeatlas: content/trait-assertions/). Each file names its source by a key in
;; the project's publications register, which this engine never reads, and says
;; whether it is `draft' or `checked'. An assertion says that a trait holds for a
;; taxon, or for a group of taxa the source defines, and for everything below it.
;;
;; PURE apart from reading the directory: taxa in (taxon-inherit.rkt's tree),
;; published assertions and a report out. The caller (beeatlas's taxon-derive.rkt)
;; reads the marts and writes the artifacts.
;;
;; What fails and what is reported (ADR 0021 decisions 3 and 8). An error in a
;; `checked' file or assertion FAILS: every such error is collected and raised
;; together, so one run names them all. The same error in a draft is REPORTED and
;; the draft is left out. A file `read' cannot parse at all has no readable status,
;; so it always fails. A name that joins nothing fails a checked literature file
;; (the literature is transcribed only for atlas taxa, so a miss is a typo) and is
;; reported for the atlas's own file, which may name a taxon with no local species.

(require racket/file
         racket/list
         racket/path
         racket/set
         racket/string
         racket/format
         "taxon-inherit.rkt")

(provide ATLAS-SOURCE
         (struct-out glossary)
         (struct-out trait-def)
         (struct-out tassertion)
         (struct-out group-def)
         (struct-out correction)
         (struct-out source-file)
         (struct-out held)
         (struct-out exn:fail:assertions)
         parse-glossary
         parse-source-file
         read-assertion-dir
         resolve-corrections
         derive-assertions
         atlas-view
         atlas-view*
         held<?
         value->jsexpr
         held->jsexpr
         glossary->jsexpr)

;; The atlas's own file. Its assertions are the only ones the conflict check and
;; the cuckoo-bee edges read (decision 9), and the only file corrections live in.
(define ATLAS-SOURCE 'beeatlas)

;; --- Structures ------------------------------------------------------------------

;; kind: 'scalar | 'structured | 'months
;; defs: scalar -> (hash value -> definition); structured -> (hash property ->
;;       (hash value -> definition)); months -> #f
(struct trait-def (kind defs) #:transparent)
;; traits: (hash symbol -> trait-def); qualifiers: (hash symbol -> string);
;; regions: (hash symbol -> (cons relation definition))
(struct glossary (traits qualifiers regions) #:transparent)

;; One assertion as authored, with its identity.
;;   id         symbol `<source>#<item>.<n>': the clause's position among the file's
;;              items after the header, then the assertion's within the clause
;;   status     'draft | 'checked — the file's, unless the clause or assertion says draft
;;   target     (list 'taxon rank printed-name) | (list 'group name)
;;   atlas-names (or/c #f (listof string)) — names in the atlas's taxonomy that
;;              replace the printed one (decision 8)
;;   value      scalar: symbol; structured: (hash property -> (listof (cons value
;;              qualifier-or-#f))), values sorted; months: (listof (cons start end))
;;   fields     (hash symbol -> string | symbol)
(struct tassertion (id source status target atlas-names trait value fields) #:transparent)

;; A group a source defines, by its members in the atlas's taxonomy.
(struct group-def (source name members) #:transparent) ; members: (listof (cons rank name))

;; A correction to a literature assertion (decision 10), in the atlas's file.
;;   target     like tassertion's; matched by printed name
;;   match      (hash field -> value) — the matching fields it gives
;;   overruled  the value it overrules, parsed for the trait
;;   action     'retract | (cons 'replace value)
(struct correction (id status source target trait match overruled action reason) #:transparent)

(struct source-file (key status path assertions groups corrections) #:transparent)

;; One published assertion as it reaches one species.
;;   subject    the species' taxon key
;;   assertion  the tassertion (a replacement's is the atlas's, id of the correction)
;;   proof      (list 'taxon rank name) | (list 'group source name)
;;   covers     how many atlas species the attachment covers (decision 13)
;;   names      (list printed-name (or/c #f (listof string))) for the page
;;   correction #f | (list 'retract reason) | (list 'replace reason overruled-assertion)
(struct held (subject assertion proof covers names correction) #:transparent)

(struct exn:fail:assertions exn:fail (errors) #:transparent)

;; --- Errors ----------------------------------------------------------------------

;; Errors while parsing one item are raised as `bad' and caught by the item's
;; caller, which files them under the item's status.
(struct exn:bad exn:fail ())
(define (bad fmt . args)
  (raise (exn:bad (apply format fmt args) (current-continuation-marks))))

;; --- The glossary ----------------------------------------------------------------

(define FIELDS '(qualifier cited locator verbatim region sex caste note hosts status))
(define CLAUSE-FIELDS '(status atlas-name))
(define STRING-FIELDS '(cited locator verbatim note hosts))
(define SEXES '(female male))
(define CASTES '(queen worker male))
(define RELATIONS '(within overlapping adjacent elsewhere))
(define RESERVED (append FIELDS CLAUSE-FIELDS RANKS '(group define-group correct generation)))

;; parse-glossary : any -> glossary
;;   (glossary
;;     (trait nesting scalar (cleptoparasitic "…") …)
;;     (trait nest structured (site (wood "…") …) (material …) …)
;;     (trait flight-season months)
;;     (qualifier (uncertain "…") …)
;;     (region (pacific-northwest overlapping "…") …))
(define (parse-glossary datum)
  (unless (and (list? datum) (pair? datum) (eq? 'glossary (car datum)))
    (error 'glossary "expected a (glossary …) form, got: ~e" datum))
  (define traits (make-hasheq))
  (define qualifiers (make-hasheq))
  (define regions (make-hasheq))
  (define (defs-of who entries)
    (for/fold ([h (hasheq)]) ([e (in-list entries)])
      (unless (and (list? e) (= 2 (length e)) (symbol? (first e)) (string? (second e)))
        (error 'glossary "~a: expected (value \"definition\"), got: ~e" who e))
      (when (hash-has-key? h (first e))
        (error 'glossary "~a: ~a is defined twice" who (first e)))
      (hash-set h (first e) (second e))))
  (for ([section (in-list (cdr datum))])
    (unless (and (list? section) (pair? section))
      (error 'glossary "expected a (trait …), (qualifier …) or (region …) section, got: ~e" section))
    (case (car section)
      [(trait)
       (unless (and (>= (length section) 3) (symbol? (second section)) (symbol? (third section)))
         (error 'glossary "expected (trait name kind …), got: ~e" section))
       (define name (second section))
       (define kind (third section))
       (when (memq name RESERVED)
         (error 'glossary "~a is a reserved word and cannot name a trait" name))
       (when (hash-has-key? traits name)
         (error 'glossary "trait ~a is defined twice" name))
       (hash-set! traits name
                  (case kind
                    [(scalar) (trait-def 'scalar (defs-of name (cdddr section)))]
                    [(structured)
                     (when (null? (cdddr section))
                       (error 'glossary "trait ~a is structured but has no properties" name))
                     (trait-def 'structured
                                (for/fold ([h (hasheq)]) ([p (in-list (cdddr section))])
                                  (unless (and (list? p) (pair? p) (symbol? (car p)))
                                    (error 'glossary "~a: expected (property (value \"…\") …), got: ~e" name p))
                                  (when (memq (car p) RESERVED)
                                    (error 'glossary "~a is a reserved word and cannot name a property" (car p)))
                                  (hash-set h (car p) (defs-of (format "~a/~a" name (car p)) (cdr p)))))]
                    [(months)
                     (unless (null? (cdddr section))
                       (error 'glossary "trait ~a counts months and takes no values" name))
                     (trait-def 'months #f)]
                    [else (error 'glossary "trait ~a: unknown kind ~a (scalar, structured or months)" name kind)]))]
      [(qualifier)
       (for ([(k v) (in-hash (defs-of 'qualifier (cdr section)))])
         (when (hash-has-key? qualifiers k)
           (error 'glossary "qualifier ~a is defined twice" k))
         (hash-set! qualifiers k v))]
      [(region)
       (for ([e (in-list (cdr section))])
         (unless (and (list? e) (= 3 (length e)) (symbol? (first e))
                      (memq (second e) RELATIONS) (string? (third e)))
           (error 'glossary "expected (region-name ~a \"definition\"), got: ~e"
                  (string-join (map ~a RELATIONS) "|") e))
         (when (hash-has-key? regions (first e))
           (error 'glossary "region ~a is defined twice" (first e)))
         (hash-set! regions (first e) (cons (second e) (third e))))]
      [else (error 'glossary "unknown section ~a (trait, qualifier or region)" (car section))]))
  (glossary (hash-copy/immutable traits) (hash-copy/immutable qualifiers)
            (hash-copy/immutable regions)))

(define (hash-copy/immutable h) (for/hasheq ([(k v) (in-hash h)]) (values k v)))

;; --- A source file ---------------------------------------------------------------

;; draft-marked? : list -> boolean
;; Whether a clause or assertion says (status draft), looked for LITERALLY before
;; anything else is validated, so a malformed draft is still known to be a draft.
(define (draft-marked? forms)
  (for/or ([f (in-list forms)])
    (and (list? f) (= 2 (length f)) (eq? 'status (first f)) (eq? 'draft (second f)))))

;; parse-source-file : any glossary path-string -> (values source-file report errors)
;; `report' and `errors' are lists of strings: errors fail the node, reports do not.
(define (parse-source-file datum g path)
  (define where (path->string (file-name-from-path path)))
  (unless (and (list? datum) (pair? datum) (eq? 'trait-assertions (car datum)))
    (error 'trait-assertions "~a: expected a (trait-assertions …) form" where))
  (define items (cdr datum))
  (unless (and (>= (length items) 2)
               (list? (first items)) (= 2 (length (first items)))
               (eq? 'source (car (first items))) (symbol? (cadr (first items)))
               (list? (second items)) (= 2 (length (second items)))
               (eq? 'status (car (second items))) (memq (cadr (second items)) '(draft checked)))
    (error 'trait-assertions "~a: a file opens with (source key) then (status draft|checked)" where))
  (define key (cadr (first items)))
  (define file-status (cadr (second items)))
  (define expected-name (format "~a.rktd" key))
  (unless (equal? where expected-name)
    (error 'trait-assertions "~a: names source ~a, so the file must be ~a" where key expected-name))
  (define report '())
  (define errors '())
  (define (problem! status msg)
    (define line (format "~a: ~a" where msg))
    (if (eq? status 'checked)
        (set! errors (cons line errors))
        (set! report (cons (string-append line " (draft, left out)") report))))
  (define assertions '())
  (define groups '())
  (define corrections '())
  (define group-names (mutable-set))
  (for ([item (in-list (cddr items))] [pos (in-naturals 1)])
    (define item-status
      (if (or (eq? file-status 'draft) (and (list? item) (draft-marked? item))) 'draft 'checked))
    (with-handlers ([exn:bad? (lambda (e) (problem! item-status (exn-message e)))])
      (unless (and (list? item) (pair? item))
        (bad "expected a clause, (define-group …) or (correct …), got: ~e" item))
      (case (car item)
        [(define-group)
         (define gd (parse-group key item))
         (when (set-member? group-names (group-def-name gd))
           (bad "group ~s is defined twice" (group-def-name gd)))
         (set-add! group-names (group-def-name gd))
         (set! groups (cons gd groups))]
        [(correct)
         (unless (eq? key ATLAS-SOURCE)
           (bad "corrections live in the atlas's file (~a.rktd), not in a source's" ATLAS-SOURCE))
         (set! corrections
               (cons (parse-correction key pos item-status item g) corrections))]
        [else
         (when (and (eq? key ATLAS-SOURCE) (eq? 'group (car item)))
           (bad "the atlas's own file asserts about taxa, not groups (its assertions feed the edges and the explanation sentence, which need a rank)"))
         (define-values (as clause-problems)
           (parse-clause key pos file-status item g))
         (for ([p (in-list clause-problems)]) (problem! (car p) (cdr p)))
         (set! assertions (append (reverse as) assertions))])))
  ;; groups referenced must be defined in this file
  (define defined (for/set ([gd (in-list groups)]) (group-def-name gd)))
  (define kept
    (filter (lambda (a)
              (define t (tassertion-target a))
              (cond
                [(and (eq? 'group (car t)) (not (set-member? defined (second t))))
                 (problem! (tassertion-status a)
                           (format "~a asserts about group ~s, which this file does not define"
                                   (tassertion-id a) (second t)))
                 #f]
                [else #t]))
            (reverse assertions)))
  (values (source-file key file-status path kept (reverse groups) (reverse corrections))
          (reverse report) (reverse errors)))

(define (item-id key pos) (string->symbol (format "~a#~a" key pos)))

(define (parse-group key item)
  (unless (and (>= (length item) 3) (string? (second item)))
    (bad "expected (define-group \"Name\" (rank \"Name\") …), got: ~e" item))
  (define members
    (for/list ([m (in-list (cddr item))])
      (unless (and (list? m) (= 2 (length m)) (memq (first m) RANKS) (string? (second m)))
        (bad "group ~s: a member is (rank \"Name\"), got: ~e" (second item) m))
      (cons (first m) (second m))))
  (group-def key (second item) members))

;; parse-clause : symbol natural symbol list glossary
;;             -> (values (listof tassertion) (listof (cons status message)))
;; A clause is (rank "Name" child …) or (group "Name" child …). Its children are
;; assertions (trait …) and clause-level fields (status draft) (atlas-name "…" …).
;; Each assertion is parsed on its own, so one bad assertion in a checked clause
;; fails alone and one in a draft is left out alone.
(define (parse-clause key pos file-status item g)
  (define head (car item))
  (unless (and (or (memq head RANKS) (eq? head 'group))
               (>= (length item) 2) (string? (second item)))
    (bad "expected (rank \"Name\" …), (group \"Name\" …), (define-group …) or (correct …), got: ~e" item))
  (define name (second item))
  (define target (if (eq? head 'group) (list 'group name) (list 'taxon head name)))
  (define children (cddr item))
  (define clause-status
    (if (or (eq? file-status 'draft) (draft-marked? children)) 'draft 'checked))
  ;; A clause-level (status …) is checked here, not only looked for: a typo such
  ;; as (status drfat) would otherwise be dropped with the clause fields and the
  ;; clause published as checked.
  (define statuses
    (filter (lambda (c) (and (list? c) (pair? c) (eq? 'status (car c)))) children))
  (when (> (length statuses) 1)
    (bad "~s: (status …) is given twice" name))
  (for ([s (in-list statuses)])
    (unless (and (= 2 (length s)) (memq (second s) '(draft checked)))
      (bad "~s: status is draft or checked, got: ~e" name s)))
  (define atlas-name-forms
    (filter (lambda (c) (and (list? c) (pair? c) (eq? 'atlas-name (car c)))) children))
  (when (> (length atlas-name-forms) 1)
    (bad "~s: give every atlas name in one (atlas-name \"Name\" …)" name))
  (define atlas-names
    (for/first ([c (in-list atlas-name-forms)])
      (unless (and (pair? (cdr c)) (andmap string? (cdr c)))
        (bad "~s: (atlas-name \"Name\" …) takes one or more names" name))
      (when (eq? head 'group)
        (bad "group ~s: atlas-name is for a taxon; list the group's members in the atlas's names instead" name))
      (cdr c)))
  (define assertion-forms
    (filter (lambda (c) (not (and (list? c) (pair? c) (memq (car c) CLAUSE-FIELDS)))) children))
  (when (null? assertion-forms)
    (bad "~s: a clause holds at least one assertion" name))
  (define problems '())
  (define as
    (for/list ([form (in-list assertion-forms)] [i (in-naturals)]
               #:when #t
               [a (in-value
                   (let ([st (if (or (eq? clause-status 'draft)
                                     (and (list? form) (draft-marked? form)))
                                 'draft 'checked)])
                     (with-handlers ([exn:bad?
                                      (lambda (e)
                                        (set! problems
                                              (cons (cons st (format "~a ~s: ~a" head name (exn-message e)))
                                                    problems))
                                        #f)])
                       (define-values (trait value fields) (parse-assertion form g))
                       (tassertion (item-id key (format "~a.~a" pos (add1 i)))
                                   key st target atlas-names trait value fields))))]
               #:when a)
      a))
  (values as (reverse problems)))

;; parse-assertion : any glossary -> (values trait value fields)
(define (parse-assertion form g)
  (unless (and (list? form) (pair? form) (symbol? (car form)))
    (bad "expected (trait …), got: ~e" form))
  (define trait (car form))
  (define td (hash-ref (glossary-traits g) trait
                       (lambda () (bad "no trait ~a in the glossary" trait))))
  (define args (cdr form))
  (define-values (value rest)
    (case (trait-def-kind td)
      [(scalar)
       (unless (and (pair? args) (symbol? (car args)))
         (bad "(~a value …): the value comes first, got: ~e" trait form))
       (unless (hash-has-key? (trait-def-defs td) (car args))
         (bad "no glossary entry for ~a value ~a" trait (car args)))
       (values (car args) (cdr args))]
      [(structured)
       (define props (trait-def-defs td))
       (define-values (pforms others)
         (partition (lambda (f) (and (list? f) (pair? f) (hash-has-key? props (car f)))) args))
       (when (null? pforms)
         (bad "(~a …) needs at least one of: ~a" trait
              (string-join (sort (map ~a (hash-keys props)) string<?) ", ")))
       (values (for/fold ([h (hasheq)]) ([pf (in-list pforms)])
                 (when (hash-has-key? h (car pf))
                   (bad "~a/~a is given twice" trait (car pf)))
                 (hash-set h (car pf) (parse-property trait (car pf) (cdr pf)
                                                      (hash-ref props (car pf)) g)))
               others)]
      [(months)
       (define-values (gens others)
         (partition (lambda (f) (and (list? f) (pair? f) (eq? 'generation (car f)))) args))
       (when (null? gens)
         (bad "(~a (generation start end) …) needs at least one generation" trait))
       (values (sort (for/list ([gf (in-list gens)])
                       ;; start after end is a season across the new year (11 to 2)
                       (unless (and (= 3 (length gf)) (month? (second gf)) (month? (third gf)))
                         (bad "(generation start end) takes two months 1-12; got: ~e" gf))
                       (cons (second gf) (third gf)))
                     < #:key car)
               others)]))
  (values trait value (parse-fields trait rest g)))

(define (month? x) (and (exact-integer? x) (<= 1 x 12)))

;; A property's values: each a symbol, or (value qualifier) when the source doubts
;; that one value ("L(+F?)" in Cane et al.).
(define (parse-property trait prop vals defs g)
  (when (null? vals) (bad "~a/~a has no values" trait prop))
  (sort
   (for/list ([v (in-list vals)])
     (define-values (sym q)
       (cond
         [(symbol? v) (values v #f)]
         [(and (list? v) (= 2 (length v)) (symbol? (first v)) (symbol? (second v)))
          (values (first v) (second v))]
         [else (bad "~a/~a: a value is a word or (word qualifier), got: ~e" trait prop v)]))
     (unless (hash-has-key? defs sym)
       (bad "no glossary entry for ~a/~a/~a" trait prop sym))
     (when (and q (not (hash-has-key? (glossary-qualifiers g) q)))
       (bad "no glossary entry for qualifier ~a" q))
     (cons sym q))
   symbol<? #:key car))

(define (parse-fields trait forms g)
  (for/fold ([h (hasheq)]) ([f (in-list forms)])
    (unless (and (list? f) (= 2 (length f)) (symbol? (first f)))
      (bad "~a: expected a field (name value), got: ~e" trait f))
    (define k (first f))
    (define v (second f))
    (when (hash-has-key? h k) (bad "~a: field ~a is given twice" trait k))
    (hash-set h k
              (case k
                [(cited locator verbatim note hosts)
                 (unless (string? v) (bad "~a: (~a \"…\") takes a string" trait k)) v]
                [(qualifier)
                 (unless (hash-has-key? (glossary-qualifiers g) v)
                   (bad "no glossary entry for qualifier ~a" v)) v]
                [(region)
                 (unless (hash-has-key? (glossary-regions g) v)
                   (bad "no glossary entry for region ~a" v)) v]
                [(sex) (unless (memq v SEXES) (bad "sex is ~a" (string-join (map ~a SEXES) " or "))) v]
                [(caste) (unless (memq v CASTES) (bad "caste is ~a" (string-join (map ~a CASTES) ", "))) v]
                [(status) (unless (memq v '(draft checked)) (bad "status is draft or checked")) v]
                [else (bad "~a: unknown field ~a (known: ~a)" trait k
                           (string-join (map ~a FIELDS) ", "))]))))

;; (correct (source key) (rank "Name" | group "Name") (trait t) match-field …
;;          (overruled value-form …) (replace value-form …) | (retract) (reason "…"))
;; The value forms are what follows the trait name in an assertion: a scalar value,
;; or property forms, or generations.
(define MATCH-FIELDS '(cited locator region sex caste qualifier))
(define CORRECTION-PARTS '(source trait overruled replace retract reason status))
(define (parse-correction key pos status item g)
  (define id (item-id key pos))
  (define parts
    (for/fold ([h (hasheq)]) ([p (in-list (cdr item))])
      (unless (and (list? p) (pair? p) (symbol? (car p)))
        (bad "correction ~a: expected (part …), got: ~e" id p))
      (unless (or (memq (car p) CORRECTION-PARTS) (memq (car p) MATCH-FIELDS)
                  (memq (car p) RANKS) (eq? (car p) 'group))
        (bad "correction ~a: unknown part ~a (known: ~a, a rank or group, and the matching fields ~a)"
             id (car p) (string-join (map ~a CORRECTION-PARTS) ", ")
             (string-join (map ~a MATCH-FIELDS) ", ")))
      (when (hash-has-key? h (car p))
        (bad "correction ~a: (~a …) is given twice" id (car p)))
      (hash-set h (car p) p)))
  (define (need k)
    (hash-ref parts k (lambda () (bad "correction ~a: missing (~a …)" id k))))
  (define (one k pred what)
    (define p (need k))
    (unless (and (= 2 (length p)) (pred (second p)))
      (bad "correction ~a: expected (~a ~a), got: ~e" id k what p))
    (second p))
  (define src (one 'source symbol? "key"))
  (when (eq? src ATLAS-SOURCE)
    (bad "correction ~a: the atlas's own assertions are edited, not corrected" id))
  (define target-parts
    (for/list ([(k p) (in-hash parts)] #:when (or (memq k RANKS) (eq? k 'group))) p))
  (unless (= 1 (length target-parts))
    (bad "correction ~a: name exactly one target, (rank \"Name\") or (group \"Name\")" id))
  (define target
    (let ([p (car target-parts)])
      (unless (and (= 2 (length p)) (string? (second p)))
        (bad "correction ~a: expected (~a \"Name\")" id (car p)))
      (if (eq? (car p) 'group) (list 'group (second p)) (list 'taxon (car p) (second p)))))
  (define trait (one 'trait symbol? "name"))
  (define (value-of k)
    (define-values (_t v _f) (parse-assertion (cons trait (cdr (need k))) g))
    v)
  (define overruled (value-of 'overruled))
  (when (and (hash-has-key? parts 'retract) (hash-has-key? parts 'replace))
    (bad "correction ~a: replace or retract, not both" id))
  (define action
    (cond
      [(hash-has-key? parts 'retract)
       (unless (equal? (hash-ref parts 'retract) '(retract))
         (bad "correction ~a: (retract) takes nothing" id))
       'retract]
      [(hash-has-key? parts 'replace) (cons 'replace (value-of 'replace))]
      [else (bad "correction ~a: say (replace …) or (retract)" id)]))
  (define reason (one 'reason string? "\"…\""))
  ;; the matching fields are checked as an assertion's fields are: a citation is a
  ;; string, a region or qualifier is in the glossary
  (define match
    (parse-fields trait (for/list ([k (in-list MATCH-FIELDS)] #:when (hash-has-key? parts k))
                          (hash-ref parts k))
                  g))
  (correction id status src target trait match overruled action reason))

;; --- The directory ---------------------------------------------------------------

;; read-assertion-dir : path-string -> (values glossary (listof source-file) report)
;; glossary.rktd plus every other *.rktd. Raises exn:fail:assertions naming every
;; error in a checked file; drafts' errors come back in the report.
(define (read-assertion-dir dir)
  (define gpath (build-path dir "glossary.rktd"))
  (unless (file-exists? gpath)
    (raise-errors (list (format "~a: no glossary.rktd" dir))))
  (define g (parse-glossary (read-one gpath)))
  (define paths
    (sort (for/list ([p (in-list (directory-list dir #:build? #t))]
                     #:when (and (file-exists? p)
                                 (regexp-match? #rx"[.]rktd$" (path->string p))
                                 (not (equal? (file-name-from-path p) (string->path "glossary.rktd")))))
            p)
          string<? #:key path->string))
  (define-values (files report errors)
    (for/fold ([files '()] [report '()] [errors '()]) ([p (in-list paths)])
      (define datum
        (with-handlers ([exn:fail? (lambda (e) e)]) (read-one p)))
      (cond
        [(exn? datum)
         ;; unreadable: no status can be read, so it never passes as a draft
         (values files report
                 (cons (format "~a: cannot be read: ~a" (file-name-from-path p) (exn-message datum)) errors))]
        [else
         (define r
           (with-handlers ([exn:fail? (lambda (e) e)])
             (call-with-values (lambda () (parse-source-file datum g p)) list)))
         (if (exn? r)
             (values files report (cons (exn-message r) errors))
             (values (cons (first r) files) (append report (second r)) (append errors (third r))))])))
  (define keys (map source-file-key files))
  (define dup (check-duplicates keys))
  (define all-errors
    (append (reverse errors)
            (if dup (list (format "source ~a is named by two files" dup)) '())))
  (unless (null? all-errors) (raise-errors all-errors))
  (values g (reverse files) report))

(define (read-one p)
  (define v (call-with-input-file p (lambda (in) (begin0 (read in) (unless (eof-object? (read in)) (error 'read "more than one form"))))))
  (when (eof-object? v) (error 'read "the file is empty"))
  v)

(define (raise-errors errs)
  (raise (exn:fail:assertions
          (string-append "trait assertions have errors:\n  " (string-join errs "\n  "))
          (current-continuation-marks)
          errs)))

;; --- Joining and deriving --------------------------------------------------------

;; name->key : symbol string -> symbol
;; A species joins by its lowercased binomial (the key the seam builds species
;; from); a higher rank by rank and name as printed (decision 8).
(define (name->key rank name)
  (make-taxon-key rank (if (eq? rank 'species) (string-downcase name) name)))

;; derive-assertions : (listof taxon) glossary (listof source-file)
;;                   -> (values (listof held) report)
;; Joins every published assertion to the taxonomy, applies the corrections, runs
;; the closure, and returns what reaches each SPECIES, ordered per decision 13.
;; Raises exn:fail:assertions for a miss in a checked literature file, and for a
;; correction that matches more than one assertion.
(define (derive-assertions taxa g files)
  (define known (for/hasheq ([t (in-list taxa)]) (values (taxon-key t) t)))
  (define species-keys
    (for/list ([t (in-list taxa)] #:when (eq? 'species (taxon-rank t))) (taxon-key t)))
  (define report '())
  (define errors '())
  (define (miss! file a-or-what msg)
    (if (and (eq? 'checked (source-file-status file))
             (not (eq? (source-file-key file) ATLAS-SOURCE))
             (or (not (tassertion? a-or-what)) (eq? 'checked (tassertion-status a-or-what))))
        (set! errors (cons msg errors))
        (set! report (cons (if (or (eq? 'draft (source-file-status file))
                                   (and (tassertion? a-or-what) (eq? 'draft (tassertion-status a-or-what))))
                               (string-append msg " (draft)")
                               msg)
                           report))))
  ;; groups -> member keys
  (define group-members (make-hash)) ; (cons source name) -> (listof key)
  (for* ([f (in-list files)] [gd (in-list (source-file-groups f))])
    (define keys
      (for/list ([m (in-list (group-def-members gd))]
                 #:when (let ([k (name->key (car m) (cdr m))])
                          (or (hash-ref known k #f)
                              (begin (miss! f #f (format "~a.rktd: group ~s member ~a ~s is not in the atlas's taxonomy"
                                                         (source-file-key f) (group-def-name gd) (car m) (cdr m)))
                                     #f))))
        (name->key (car m) (cdr m))))
    (hash-set! group-members (cons (source-file-key f) (group-def-name gd)) keys))
  ;; attachment keys per assertion
  (define (attachment-keys f a)
    (define t (tassertion-target a))
    (case (car t)
      [(group) (hash-ref group-members (cons (source-file-key f) (second t)) '())]
      [else
       (define rank (second t))
       (define names (or (tassertion-atlas-names a) (list (third t))))
       (for/list ([n (in-list names)]
                  #:when (let ([k (name->key rank n)])
                           (or (hash-ref known k #f)
                               (begin (miss! f a (format "~a: ~a ~s is not in the atlas's taxonomy"
                                                         (tassertion-id a) rank n))
                                      #f))))
         (name->key rank n))]))
  (define-values (retracted replaced correction-report) (resolve-corrections files))
  (set! report (append (reverse correction-report) report))
  (unless (null? errors) (raise-errors (reverse errors)))
  ;; A draft is joined too, for the report only, so a misspelled name shows up
  ;; while the file is a draft and not first on the night it is marked checked.
  (for* ([f (in-list files)] [a (in-list (source-file-assertions f))]
         #:when (or (eq? 'draft (source-file-status f)) (eq? 'draft (tassertion-status a))))
    (void (attachment-keys f a)))
  ;; published assertions and their attachments
  (define published ; (listof (list file assertion keys correction))
    (for*/list ([f (in-list files)] #:when (eq? 'checked (source-file-status f))
                [a (in-list (source-file-assertions f))] #:when (eq? 'checked (tassertion-status a)))
      (define keys (attachment-keys f a))
      (define rc (hash-ref replaced (tassertion-id a) #f))
      (define tc (hash-ref retracted (tassertion-id a) #f))
      (list f a keys
            (cond
              [tc (list 'retract (correction-reason tc))]
              [rc (list 'replace (correction-reason rc) a
                        (struct-copy tassertion a
                                     [id (correction-id rc)]
                                     [source ATLAS-SOURCE]
                                     [value (cdr (correction-action rc))]
                                     [fields (for/hasheq ([(k v) (in-hash (tassertion-fields a))]
                                                          #:when (memq k '(cited locator region sex caste)))
                                               (values k v))]))]
              [else #f]))))
  (unless (null? errors) (raise-errors (reverse errors)))
  (define entries
    (for/hasheq ([p (in-list published)]) (values (tassertion-id (second p)) p)))
  (define thy
    (taxonomy->theory taxa (for*/list ([p (in-list published)] [k (in-list (third p))])
                             (cons k (tassertion-id (second p))))))
  ;; (species, assertion) -> attachment key; dedupe a group's nested members by
  ;; keeping the most specific attachment
  (define rank-index (lambda (k) (index-of RANKS (taxon-rank (hash-ref known k)))))
  (define reach (make-hash))
  (for ([h (in-list (holdings thy))])
    (define x (first h)) (define a (second h)) (define k (third h))
    (when (eq? 'species (taxon-rank (hash-ref known x)))
      (hash-update! reach (cons x a)
                    (lambda (old) (if (> (rank-index k) (rank-index old)) k old))
                    k)))
  (define covers (make-hasheq))
  (for ([(xa _) (in-hash reach)]) (hash-update! covers (cdr xa) add1 0))
  (define helds
    (for/list ([(xa k) (in-hash reach)])
      (define p (hash-ref entries (cdr xa)))
      (define f (first p)) (define a (second p)) (define corr (fourth p))
      (define t (tassertion-target a))
      ;; A taxon proof names the taxon as the file wrote it (a species' node in the
      ;; tree is named by its lowercased join key, which no reader should see).
      (define proof
        (if (eq? 'group (car t))
            (list 'group (source-file-key f) (second t))
            (list 'taxon (second t)
                  (or (for/first ([n (in-list (or (tassertion-atlas-names a) (list (third t))))]
                                  #:when (eq? k (name->key (second t) n)))
                        n)
                      (third t)))))
      (define names (list (if (eq? 'group (car t)) (second t) (third t)) (tassertion-atlas-names a)))
      (cond
        [(and corr (eq? 'replace (first corr)))
         (held (car xa) (fourth corr) proof (hash-ref covers (cdr xa)) names
               (list 'replace (second corr) (third corr)))]
        [else (held (car xa) a proof (hash-ref covers (cdr xa)) names corr)])))
  (values (sort helds held<?) (reverse report)))

;; resolve-corrections : (listof source-file)
;;                     -> (values (hasheq id -> correction) (hasheq id -> correction) report)
;; Matches each checked correction in the atlas's file to the one assertion it
;; overrules (decision 10): in the named source, by target, trait, the matching
;; fields it gives, and the overruled value. Needs no taxonomy, so the check
;; command runs it too. Raises for a correction that matches several assertions;
;; reports one that matches none, or a draft.
(define (resolve-corrections files)
  (define report '())
  (define errors '())
  (define by-source (for/hasheq ([f (in-list files)]) (values (source-file-key f) f)))
  (define atlas (hash-ref by-source ATLAS-SOURCE #f))
  (define retracted (make-hasheq))   ; assertion id -> correction
  (define replaced (make-hasheq))    ; assertion id -> correction
  (for ([c (in-list (if atlas (source-file-corrections atlas) '()))])
    (define f (hash-ref by-source (correction-source c) #f))
    (define (note! msg) (set! report (cons (format "~a: ~a" (correction-id c) msg) report)))
    (cond
      [(eq? 'draft (correction-status c)) (note! "is a draft; not applied")]
      [(not f) (note! (format "source ~a is not in the directory; nothing corrected" (correction-source c)))]
      [else
       (define (same-target? a)
         (target=? (tassertion-target a) (correction-target c)))
       (define candidates
         (for/list ([a (in-list (source-file-assertions f))]
                    #:when (and (same-target? a) (eq? (tassertion-trait a) (correction-trait c))
                                (for/and ([(k v) (in-hash (correction-match c))])
                                  (equal? (hash-ref (tassertion-fields a) k #f) v))))
           a))
       (define matches (filter (lambda (a) (equal? (tassertion-value a) (correction-overruled c))) candidates))
       (cond
         [(> (length matches) 1)
          (set! errors (cons (format "~a matches ~a assertions (~a); add cited, locator, region, sex, caste or qualifier to pick one"
                                     (correction-id c) (length matches)
                                     (string-join (map (compose1 ~a tassertion-id) matches) ", "))
                             errors))]
         [(null? matches)
          (note! (if (pair? candidates)
                     "the assertion it names no longer has the overruled value; the source file changed"
                     "matches no assertion; the source file changed"))]
         [(eq? 'draft (tassertion-status (car matches)))
          (note! (format "targets ~a, which is a draft and unpublished" (tassertion-id (car matches))))]
         [else
          (define target-id (tassertion-id (car matches)))
          (define earlier (or (hash-ref retracted target-id #f) (hash-ref replaced target-id #f)))
          (cond
            [earlier
             (set! errors (cons (format "~a and ~a both correct ~a; keep one"
                                        (correction-id earlier) (correction-id c) target-id)
                                errors))]
            [(eq? 'retract (correction-action c)) (hash-set! retracted target-id c)]
            [else (hash-set! replaced target-id c)])])]))
  (unless (null? errors) (raise-errors (reverse errors)))
  (values retracted replaced (reverse report)))

(define (target=? a b)
  (and (eq? (car a) (car b))
       (case (car a)
         [(group) (equal? (second a) (second b))]
         [else (and (eq? (second a) (second b))
                    (if (eq? 'species (second a))
                        (string-ci=? (third a) (third b))
                        (equal? (third a) (third b))))])))

;; held<? : by subject, then decision 13's order: fewest species covered first, then
;; the proof's name, then the assertion's id, so the file is byte-stable.
(define (held<? x y)
  (define (proof-name h) (last (held-proof h)))
  (define (k h) (list (~a (held-subject h)) (held-covers h) (proof-name h)
                      (~a (tassertion-id (held-assertion h)))))
  (let loop ([a (k x)] [b (k y)])
    (cond
      [(null? a) #f]
      [(equal? (car a) (car b)) (loop (cdr a) (cdr b))]
      [(number? (car a)) (< (car a) (car b))]
      [else (string<? (car a) (car b))])))

;; atlas-view* : (listof held) -> (listof (cons inherited tassertion))
;; The atlas's own scalar assertions as the rows the conflict check, the cuckoo-bee
;; edges and the explanation sentence read (decision 9), each beside the assertion
;; behind it (whose hosts and note the sentence prints). Corrections' replacements
;; are the atlas's by source but overrule a literature assertion, so they stay out.
(define (atlas-view* helds)
  (sort
   (for/list ([h (in-list helds)]
              #:when (let ([a (held-assertion h)])
                       (and (eq? ATLAS-SOURCE (tassertion-source a))
                            (symbol? (tassertion-value a))
                            (not (held-correction h))
                            (eq? 'taxon (car (held-proof h))))))
     (define a (held-assertion h))
     (define proof (held-proof h))
     (cons (inherited (held-subject h) (tassertion-trait a) (tassertion-value a)
                      (name->key (second proof) (third proof))
                      (second proof) (third proof))
           a))
   inherited<? #:key car))

;; atlas-view : (listof held) -> (listof inherited)
(define (atlas-view helds) (map car (atlas-view* helds)))

;; --- JSON ------------------------------------------------------------------------

(define (value->jsexpr v)
  (cond
    [(symbol? v) (symbol->string v)]
    [(hash? v)
     (for/hasheq ([(prop vals) (in-hash v)])
       (values prop (for/list ([pv (in-list vals)])
                      (if (cdr pv)
                          (hasheq 'value (symbol->string (car pv)) 'qualifier (symbol->string (cdr pv)))
                          (hasheq 'value (symbol->string (car pv)))))))]
    [(list? v) (hasheq 'generations (for/list ([g (in-list v)]) (list (car g) (cdr g))))]
    [else (error 'value->jsexpr "unexpected value ~e" v)]))

(define (fields->jsexpr fields)
  (for/hasheq ([(k v) (in-hash fields)] #:unless (eq? k 'status))
    (values k (if (symbol? v) (symbol->string v) v))))

(define (proof->jsexpr p)
  (case (car p)
    [(taxon) (hasheq 'kind "taxon" 'rank (symbol->string (second p)) 'name (third p))]
    [(group) (hasheq 'kind "group" 'source (symbol->string (second p)) 'name (third p))]))

;; held->jsexpr : held -> jsexpr (ADR 0021 decision 12)
(define (held->jsexpr h)
  (define a (held-assertion h))
  (define corr (held-correction h))
  (define base
    (hasheq 'id (symbol->string (tassertion-id a))
            'source (symbol->string (tassertion-source a))
            'trait (symbol->string (tassertion-trait a))
            'value (if (and corr (eq? 'retract (first corr))) 'null (value->jsexpr (tassertion-value a)))
            'fields (fields->jsexpr (tassertion-fields a))
            'proof (proof->jsexpr (held-proof h))
            'covers (held-covers h)
            'printed_name (first (held-names h))))
  (let* ([b (if (second (held-names h))
                (hash-set* base 'atlas_names (second (held-names h))
                           'covers_several (> (length (second (held-names h))) 1))
                base)]
         [b (cond
              [(not corr) b]
              [(eq? 'retract (first corr))
               (hash-set b 'correction (hasheq 'kind "retract" 'reason (second corr)))]
              [else
               (define o (third corr))
               (hash-set b 'correction
                         (hasheq 'kind "replace" 'reason (second corr)
                                 'overrules (hasheq 'id (symbol->string (tassertion-id o))
                                                    'source (symbol->string (tassertion-source o))
                                                    'value (value->jsexpr (tassertion-value o))
                                                    'fields (fields->jsexpr (tassertion-fields o)))))])])
    b))

;; glossary->jsexpr : glossary -> jsexpr
(define (glossary->jsexpr g)
  (define (defs h) (for/hasheq ([(k v) (in-hash h)]) (values k v)))
  (hasheq 'traits
          (for/hasheq ([(name td) (in-hash (glossary-traits g))])
            (values name
                    (case (trait-def-kind td)
                      [(scalar) (hasheq 'kind "scalar" 'values (defs (trait-def-defs td)))]
                      [(structured) (hasheq 'kind "structured"
                                            'properties (for/hasheq ([(p d) (in-hash (trait-def-defs td))])
                                                          (values p (defs d))))]
                      [(months) (hasheq 'kind "months")])))
          'qualifiers (defs (glossary-qualifiers g))
          'regions (for/hasheq ([(k v) (in-hash (glossary-regions g))])
                     (values k (hasheq 'relation (symbol->string (car v)) 'definition (cdr v))))))
