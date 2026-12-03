## Why

The compiler emitted the `State` globals of a module before the definitions
of the named struct types they hold. LLVM reads a global's initializer where
the global stands, so a type name not yet defined there is an opaque struct;
LLVM 21 stopped accepting a value of an opaque type (LLVM commit 6feb4a8,
"[IR] Don't allow values of opaque type"), and the assembler answers
`invalid type for null constant`. The maintainer's Windows toolchain
(clang 23.1.6, MSVC ABI) therefore failed 22 tests of the suite, while the
continuous integration runners (clang 18 on Linux, 19.1.5 on Windows) passed:
what the emitted text may contain is the LLVM version's rule, and no gate read
the IR with a version that has the stricter rule.

Reproduced on 2026-12-02 with the `llvm-as` and the `clang` of the LLVM
23.1.7 release: the IR of `tests/codegen/llvm-state-global-type-order-smoke.inox`
emitted before this change is rejected at its first line, and the IR emitted
after it is accepted. Of the 469 programs that emit IR, 23.1.7 rejected 25
before and none after.

Approval: Marcelo Fortes, 2026-12-02 (diagnosis of the same date).
Risk: low (the order of two blocks of emitted text; no rule of the language,
no semantics of `State`, ownership or the typed IR changes).

## What Changes

- `LlvmIrEmitter::emitModule` emits the definitions of the named struct types
  before the `State` globals. The collection order of both is unchanged, so
  the IR stays identical with every standard library and on every platform.
- A reference to a named type from another type definition, or through a
  pointer, keeps working as before: LLVM resolves those at the end of the
  module. Only a value of a type decides the order.
- The suites check the order of the emitted declarations, with no LLVM
  installed: `run_llvm_declaration_order_test` (bash) and
  `Invoke-LlvmDeclarationOrderTest` (PowerShell) require each fragment after
  the one before it, on
  `tests/codegen/llvm-state-global-type-order-smoke.inox` (a plain struct, a
  struct with a struct field, an array of structs, an instance of a generic
  struct).
- `tools/llvm_ir_conformance.py` reads the IR of every program of `tests/`,
  `examples/` and `stdlib/` with a chosen LLVM assembler (`--assembler`, or
  `INOX_LLVM_AS`), so a toolchain newer than the runners' answers in a gate.
  A program the compiler does not lower emits no IR and is counted as such;
  a compiler or assembler that does not finish is a failure of the tool, not
  a program without IR, and `--minimum-accepted` is how a gate states the
  coverage it knows, so a run that reads fewer programs fails instead of
  reporting a smaller number as success. Both verdicts have their tests
  (`tools/tests/test_llvm_ir_conformance.py`). The CI job `LLVM IR accepted
  by LLVM 23.1.7` runs those tests and then the tool, with
  `--minimum-accepted 469`, on the release the LLVM project publishes for
  that exact version, after checking that the installed `llvm-as` and
  `clang` report it.

## Impact

`codegen/LlvmIrEmitter.cpp`, the two suite runners, one new codegen test, one
new tool with its tests, `.github/workflows/ci.yml`, `docs/ARCHITECTURE.md`
(phase 6 guarantee), CHANGELOG, revisions (0.4.1.3.140) and `Version.h`.

The emitted IR of the 40 programs that have both a `State` block and a named
struct type changes in the order of those two blocks and in nothing else:
each module's lines are the same set before and after, in a different order.
24 of them hold a `State` of a struct type, which is what LLVM 21 rejects;
the rest move because the module has both blocks. The E19 expectation file
declares exactly those 40 programs. A module without one of the two blocks is
unchanged.
