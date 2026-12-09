## 1. The parser recognizes the grammar

- [x] 1.1 `then` after an `if` and an `elif` condition
- [x] 1.2 `if` in a value position
- [x] 1.3 `With(S, X)` in a value position
- [x] 1.4 `rejectOldForStep` and `kOldForStepMessage`, with the declaration
      in `Parser.h`
- [x] 1.5 `otherwise` as a `case` arm
- [x] 1.6 `:` and `Do` in an exception handler
- [x] 1.7 the `Module Name` header
- [x] 1.8 the `Name : Type` form of a State or Const declaration

## 2. The semantic analysis resolves names

- [x] 2.1 the step hint of `A..N(2)` in `SemanticStatements.cpp`
- [x] 2.2 the `Without(S, X)` hint in `SemanticCalls.cpp`

## 3. Tests and documents

- [x] 3.1 the nine `.err` expectations, each the message of the mechanism
      that now rejects the program
- [x] 3.2 `former-keywords-as-identifiers.inox` covers `Module`,
      `Otherwise` and `Then` as names (it fails on 4f7c1e7)
- [x] 3.3 `docs/openspec/specs/language/sets/spec.md`: one scenario per
      condition, and the stale comment of `tests/runtime/sets.inox`
- [x] 3.6 `tests/runtime/case-arm-named-constant.inox` (a Const named
      `Otherwise` selects its arm; rejected on 4f7c1e7) and
      `tests/runtime/set-function-names-as-routines.inox` (a routine named
      `Without` resolves normally)
- [x] 3.4 the three corrected comments of `tools/grammar_consistency.py`
- [x] 3.5 revision 0.4.1.3.141, `kCanonRevision`, CHANGELOG

## 4. Gates

- [x] 4.1 Suite (Linux, debug and release), compiler and runtime unit
      tests, backend gaps, exception state, string leaks, owner safety,
      the arithmetic oracle, grammar consistency, codegen decisions,
      mutation fuzz
- [x] 4.2 IR and typed-IR snapshots with the declared expectations (E19)
- [x] 4.3 `openspec validate --all --strict`, `constitution_check check`,
      `version_check`
- [ ] 4.4 CI
