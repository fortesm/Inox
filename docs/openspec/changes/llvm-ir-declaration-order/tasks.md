## 1. Emission order

- [x] 1.1 `emitModule` emits the struct type definitions before the `State`
      globals, with the reason recorded where the order is decided
- [x] 1.2 `docs/ARCHITECTURE.md`: the guarantee of phase 6

## 2. Tests that hold the order

- [x] 2.1 `tests/codegen/llvm-state-global-type-order-smoke.inox`
- [x] 2.2 Ordered-fragment check in `run-tests.sh` and `run-tests.ps1`,
      registered in both
- [x] 2.3 `tools/llvm_ir_conformance.py` and the CI job that runs it
- [x] 2.4 `tools/tests/test_llvm_ir_conformance.py`: a timeout is a failure,
      not a program without IR, and a run below `--minimum-accepted` fails

## 3. Records

- [x] 3.1 Revision 0.4.1.3.140, `kCanonRevision`, CHANGELOG

## 4. Gates

- [x] 4.1 Suite (Linux, debug and release), LLVM 23.1.7 IR conformance,
      compiler unit tests, backend
      gaps, exception state, string leaks, owner safety, fuzz, grammar,
      oracle
- [x] 4.2 IR and TIR snapshots with the declared expectations (E19)
- [x] 4.3 `openspec validate --all --strict`, `constitution_check check`,
      `version_check`
- [ ] 4.4 Windows with clang 23.1.6 (the maintainer's machine): the 22
      previously failing tests and the full suite
- [ ] 4.5 CI, including the new LLVM 23.1.7 job
