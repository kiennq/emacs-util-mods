# dyn-loader

`dyn-loader` exists in this repo to make Emacs native module development less
disruptive: it can reload a target module into the current Emacs session
without restarting Emacs.

At runtime it:

- reads a small JSON manifest that points at the target module
- validates the module's published loader ABI against the loader
- republishes the module's exported Lisp functions and variables into the
  current Emacs session

This lets you rebuild a native module, load it again through `dyn-loader`, and
continue testing from the same Emacs instance.

## Reloaded native objects

Direct module user pointers returned by an exported function are associated
with the DLL generation that created them in a weak identity table.  Later
exported calls receiving one of those pointers are dispatched to its owning
generation, while calls without generation-owned arguments use the current
generation.  Tracking the Lisp object rather than its raw pointer also
preserves ownership if a module changes the pointer, including to or from
null.  This prevents a newly loaded implementation from interpreting an older
generation's native object.

The loader does not replace the user-pointer finalizer or raw pointer, and it
keeps retired DLL generations mapped.  It cannot infer ownership for pointers
hidden inside lists, vectors, integers, closures, or module-private callback
registrations.

## Native trampolines

A target module may optionally publish `loader_module_init_native_v1`.  The
loader calls this symbol once at candidate open with a static `NativeApiV1`
table.  The table lets a module box a native target in a loader-owned Emacs
user pointer and later unbox or invoke it.

Boxed targets retain their native `NativeTarget` and copy their contract id.
The returned user pointer uses a loader finalizer that releases the target and
frees the copied contract.  `unbox` is a checked borrowed-copy operation:
callers must retain a target before storing or sharing it and release it after
use.  `invoke` forwards only the target call/context plus the supplied payload
and does not make Emacs calls or perform loader-global dispatch itself.

Loader-owned native boxes are excluded from the ordinary generation-routing
table.  They therefore do not override normal generation-owned user-pointer
arguments; a call that combines an old-generation object with a boxed native
target is routed only by the old-generation object.

## Building

Run the standalone package build from this directory:

```sh
zig build -Doptimize=ReleaseFast
```

Useful local checks:

```sh
zig build check
zig build test
```

The build installs `dyn-loader-module` to `zig-out/bin/` with the
platform-appropriate shared-library extension (`.dll`, `.dylib`, or `.so`).

## Emacs header resolution

By default, the standalone build uses the repo's vendored header at
`../../include/emacs-module.h`.

You can override that when needed:

- `EMACS_INCLUDE_DIR=/path/to/include` to use an existing directory that
  already contains `emacs-module.h`
- `EMACS_SOURCE_DIR=/path/to/emacs` to generate `emacs-module.h` from an Emacs
  source checkout

If both variables are set, `EMACS_INCLUDE_DIR` wins.

## Loader manifest

`dyn-loader-load-manifest` expects JSON like:

```json
{"loader_abi":1,"module_path":"sample-module.dll"}
```

`module_path` may be absolute or relative to the manifest file.
