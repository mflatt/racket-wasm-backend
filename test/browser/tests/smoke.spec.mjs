import { test, expect } from '@playwright/test';
import { gotoIde, bootRepl, evalRepl, loadAndRun, canvasCount, status } from '../lib/ide.mjs';

// One worker boot per test (process-per-run, like the IDE). These exercise the
// actual index.html surface end to end: cross-origin isolation, the SAB stdin/
// stdout rings, the submission REPL, racket/draw + the canvas blit channel, and
// the web-repl helpers.

test('REPL: arithmetic and a collection require', async ({ page }) => {
  await gotoIde(page);
  await bootRepl(page);
  expect(await evalRepl(page, '(+ 4 5)')).toContain('9');
  expect(await evalRepl(page, '(require racket/list) (range 5)')).toContain('(0 1 2 3 4)');
  expect(await status(page)).toBe('Running');
});

test('module: Run prints the program stdout', async ({ page }) => {
  await gotoIde(page);
  const out = await loadAndRun(
    page,
    '#lang racket/base\n(for ([i (in-range 3)]) (displayln (* i i)))\n',
  );
  expect(out.split(/\s+/).filter(Boolean)).toEqual(['0', '1', '4']);
});

test('module: REPL lands in the program namespace (DrRacket-style)', async ({ page }) => {
  await gotoIde(page);
  await loadAndRun(page, '#lang racket/base\n(define answer 42)\n');
  // After Run, definitions are in scope at the REPL.
  expect(await evalRepl(page, 'answer')).toContain('42');
});

test('racket/draw renders an inline canvas via web-repl/display-bm', async ({ page }) => {
  await gotoIde(page);
  await bootRepl(page);
  await evalRepl(page, '(require racket/draw web-repl/display-bm)');
  const before = await canvasCount(page);
  await evalRepl(
    page,
    '(define bm (make-bitmap 32 32))' +
      '(define dc (send bm make-dc))' +
      "(send dc set-brush \"red\" 'solid)" +
      '(send dc draw-ellipse 1 1 30 30)' +
      '(display-bm bm)',
  );
  await expect.poll(() => canvasCount(page)).toBeGreaterThan(before);
});

test('places: a place runs, communicates, and prints', async ({ page }) => {
  await gotoIde(page);
  const out = await loadAndRun(page, `#lang racket/base
(require racket/place)
(call-with-output-file "/tmp/worker.rkt" #:exists 'replace
  (lambda (o)
    (write '(module worker racket/base
              (require racket/place)
              (provide go)
              (define (go ch)
                (printf "printed in place\\n")
                (flush-output)
                (place-channel-put ch (* 2 (place-channel-get ch)))))
           o)))
(define p (dynamic-place (string->path "/tmp/worker.rkt") 'go))
(place-channel-put p 21)
(printf "place says ~a\\n" (place-channel-get p))
(void (place-wait p))
`);
  expect(out).toContain('place says 42');
  expect(out).toContain('printed in place');
});

// Decoding and encoding go through libpng and libjpeg bindings in draw-lib. A
// binding whose type doesn't match the C function traps and kills the runtime.
test('racket/draw reads and writes PNG and JPEG', async ({ page }) => {
  await gotoIde(page);
  const out = await loadAndRun(page, `#lang racket
(require racket/draw)
(define bm (make-bitmap 12 10))
(define dc (send bm make-dc))
(send dc set-brush "red" 'solid)
(send dc draw-rectangle 0 0 12 10)
(for ([kind '(png jpeg)])
  (define o (open-output-bytes))
  (send bm save-file o kind)
  (for ([mode (list kind (if (eq? kind 'png) 'png/alpha 'jpeg/alpha))])
    (define b (read-bitmap (open-input-bytes (get-output-bytes o)) mode))
    (define px (make-bytes 4))
    (send b get-argb-pixels 6 5 1 1 px)
    (printf "~a ~ax~a red=~a\\n" mode (send b get-width) (send b get-height)
            (and (> (bytes-ref px 1) 240) (< (bytes-ref px 2) 16)))))
`);
  for (const mode of ['png', 'png/alpha', 'jpeg', 'jpeg/alpha']) {
    expect(out).toContain(`${mode} 12x10 red=#t`);
  }
});
