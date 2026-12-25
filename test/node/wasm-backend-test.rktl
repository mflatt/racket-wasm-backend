;; Checks things that depend on the machine type: run-time compilation, foreign
;; calls and callbacks of various C types, places, and code that is reclaimed.
;; Piped to the REPL by "run-wasm-backend.sh". Each check prints "ok" or "FAIL".

(require ffi/unsafe ffi/unsafe/vm racket/place racket/flonum racket/future)

(define (check name got want)
  (printf "~a ~a~a\n" (if (equal? got want) "ok" "FAIL") name
          (if (equal? got want) "" (format ": got ~s, expected ~s" got want))))

(define machine (system-type 'target-machine))
(check 'machine (and (memq machine '(twasm32 tpb32l)) #t) #t)
(printf "machine type: ~a\n" machine)
(check 'arch (system-type 'arch) 'wasm32)
(check 'word (system-type 'word) 32)

(check 'eval (eval '(let loop ([i 0] [a 0]) (if (= i 100000) a (loop (add1 i) (+ a (bitwise-and i 7)))))) 350000)
(check 'eval-fl (eval '(for/fold ([s 0.0]) ([i (in-range 1000)]) (fl+ s 0.5))) 500.0)

;; Calls, including types beyond the kernel's fixed prototypes
(check 'int ((get-ffi-obj "abs" #f (_fun _int -> _int)) -5) 5)
(check 'double ((get-ffi-obj "pow" #f (_fun _double _double -> _double)) 2.0 10.0) 1024.0)
(check 'callback-exns ((get-ffi-obj "floor" #f (_fun #:callback-exns? #t _double -> _double)) 3.7) 3.0)

;; Callbacks, called back through a C function pointer
(define-syntax-rule (round-trip type f arg ...)
  ((cast (cast f type _pointer) _pointer type) arg ...))
(check 'cb-int (round-trip (_fun _int _int -> _int) (lambda (a b) (- a b)) 10 3) 7)
(check 'cb-mixed (round-trip (_fun _int64 _float _double _byte -> _double)
                             (lambda (a b c d) (+ a b c d)) (expt 2 40) 0.5 0.25 7)
       (+ (expt 2 40) 7.75))
(check 'cb-int64 (round-trip (_fun _int64 -> _int64) add1 (expt 2 50)) (add1 (expt 2 50)))
(define-cstruct _pt ([x _int] [y _double]))
(check 'cb-struct (let ([p (round-trip (_fun _pt -> _pt)
                                       (lambda (p) (make-pt (add1 (pt-x p)) (* 2.0 (pt-y p))))
                                       (make-pt 1 2.5))])
                    (list (pt-x p) (pt-y p)))
       '(2 5.0))

;; Callbacks that are still valid after collections, and many short-lived ones
(define kept (cast (lambda (n) (* n 3)) (_fun #:keep (box #f) _int -> _int) _pointer))
(check 'cb-many (for/sum ([i 2000]) (round-trip (_fun _int -> _int) (lambda (n) (+ n i)) 1))
       (+ 2000 (/ (* 2000 1999) 2)))
(collect-garbage)

;; Compiled code that becomes garbage
(check 'code-gc (for/sum ([i 300])
                  (when (zero? (modulo i 100)) (collect-garbage))
                  ((eval `(lambda (x) (+ x ,i))) 1))
       (+ 300 (/ (* 300 299) 2)))

;; Places run code in a different thread, which has its own function table
(define (run-place mod) 
  (define p (dynamic-place mod 'main))
  (place-channel-put p 20)
  (begin0 (place-channel-get p) (place-wait p)))
(define mod-path (build-path (find-system-path 'temp-dir) "wasm-backend-place.rkt"))
(call-with-output-file mod-path #:exists 'truncate
  (lambda (o)
    (write '(module wasm-backend-place racket/base
              (require racket/place ffi/unsafe)
              (provide main)
              (define (fib n) (if (< n 2) n (+ (fib (- n 1)) (fib (- n 2)))))
              (define (main ch)
                (define f (cast (cast fib (_fun _int -> _int) _pointer) _pointer (_fun _int -> _int)))
                (place-channel-put ch (+ (f (place-channel-get ch)) ((eval '(lambda () 1) (make-base-namespace)))))))
           o)))
(check 'place (run-place mod-path) 6766)
(check 'places (for/list ([p (in-list (for/list ([i 3])
                                        (define p (dynamic-place mod-path 'main))
                                        (place-channel-put p (+ 10 i))
                                        p))])
                 (begin0 (place-channel-get p) (place-wait p)))
       '(56 90 145))
(check 'future (touch (future (lambda () (for/fold ([s 0]) ([i (in-range 1000)]) (+ s i))))) 499500)
(check 'threads (let ([ch (make-channel)])
                  (thread (lambda () (sleep 0.01) (channel-put ch 'done)))
                  (channel-get ch))
       'done)
(check 'error (with-handlers ([exn:fail? (lambda (x) 'caught)]) (eval '(car 1))) 'caught)

(printf "ALL DONE\n")
