/* node-load-share.js -- linked into the node `racket.js` build via
 * `emcc --pre-js`.
 *
 * Packages (the `/racket/share` tree) ship as a SEPARATE data file --
 * `share.data` + `share.data.js`, see build/pack.rkt -- instead of being
 * embedded by the emcc link. That way, changing packages needn't relink
 * `racket.*`.
 *
 * The browser worker loads share.data.js with `importScripts`, which runs it in
 * the worker's global scope. Node's equivalent is an indirect eval, but
 * `racket.js`'s `Module` and `require` are module-scoped, so expose them as
 * globals for the loader. (With a direct eval, the loader's own `var Module`
 * would shadow ours.) The loader registers a `Module.preRun` function that
 * gates run() via addRunDependency until the files are in place.
 *
 * Each pthread is a worker that also runs `racket.js`, but the filesystem
 * belongs to the main thread, so only that one loads packages. If share.data.js
 * is absent, then there are just no packages. See build-wasm.md "Packages as a
 * separate data file".
 */
if (ENVIRONMENT_IS_NODE && !ENVIRONMENT_IS_PTHREAD) (function () {
  var fs = require("fs");
  var path = require("path");
  var loader = path.join(__dirname, "share.data.js");
  if (!fs.existsSync(loader)) return;

  // The loader would look for share.data relative to the current directory
  var getPreloadedPackage = Module["getPreloadedPackage"];
  Module["getPreloadedPackage"] = function (name, size) {
    if (name === "share.data") {
      return new Uint8Array(fs.readFileSync(path.join(__dirname, name))).buffer;
    }
    return getPreloadedPackage ? getPreloadedPackage(name, size) : null;
  };

  globalThis.Module = Module;
  globalThis.require = require;
  (0, eval)(fs.readFileSync(loader, "utf8"));
})();
