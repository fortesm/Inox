## Why

The parser recognized constructions that the grammar of Inox does not
define, only to answer them with a message of their own: `then` after an
`if` or `elif` condition, `if C then A else B` in a value, `With(S, X)` and
`Without(S, X)` (the set functions before r3.81), the step form
`for I in A..B (S)` (before ADR-0010), `otherwise` as the last arm of a
`case`, `:` and `Do` in an exception handler, and a `Module Name` header.
Each was a special case for a shape the language does not have, and every
one of them cost a condition in the hot path of the parser, a message to
keep and a test pinned to that message.

They also made the parser reject programs the language allows. CANON-2
reserves 42 words and 11 predefined names; every other word is an ordinary
identifier. `Module Integer :` is a routine named `Module`, which the
`Module` header check rejected with "Inox has no 'Module' header" (shown by
`tests/semantic/valid/former-keywords-as-identifiers.inox`, which fails on
4f7c1e7 and passes here). `otherwise` and `then` are names like any other.

This is the same step r3.94 took for the old `Var` block (change
`remove-var-diagnostic`, 2026-10-23): the migration diagnostic went, `Var`
became an ordinary name, and the construction kept failing with the generic
message of any unexpected text.

Marcelo Fortes asked for the removal on 2026-12-09, with the principle: the
parser recognizes the productions of the grammar, and a program that does
not match them is rejected by the ordinary mechanisms; an undeclared name is
the business of the semantic analysis.

Risk: low. No production of the grammar and no rule of the language changes.
Beyond the diagnostics, the removal fixes the rejection of valid programs:
the recognizers stood in front of ordinary names.

    Module Integer :
        Return 42
    ;

    Main :
        PutLn(Module)
    ;

On 4f7c1e7 the compiler answers `parse error: Inox has no 'Module' header: a
file is a module named after the file (r3.76); remove this line`. At
0.4.1.3.141 it compiles and prints 42. A `case` arm that names a Const
called `Otherwise` was rejected the same way (`the last arm of a case is
'else', not 'otherwise' (r3.74)`) and now selects its arm.

## What Changes

Removed from `parser/Parser.cpp` (and `rejectOldForStep` from `Parser.h`),
with their messages and the constant `kOldForStepMessage`, and from
`semantic/SemanticStatements.cpp` and `semantic/SemanticCalls.cpp` the two
migration hints of the same kind. Each construction is still rejected, by
the mechanism that already covered it:

| Construction | Rejected now by |
|---|---|
| `if C then` / `elif C then` | `expected line break after conditional header` |
| `X := if C then A else B` | `expected expression` |
| `With(S, X)` | `expected expression` (`with` starts a statement) |
| `Without(S, X)` | `unknown symbol: Without` |
| `for I in A..B (S)`, `A..B(S)` | `a number is not called`, `'N' is a value, not a function` |
| `case` arm `otherwise` | `unknown symbol: otherwise` |
| `On Name : Type` and `On Type Do` | `expected line break after conditional header` |
| `Module Name` | `invalid return type in function: Module` |
| `State X : Integer`, `Const N : Integer` | `expected a type or ':=' after the name` |

What stays: `pos then` of a contract (CANON-24), `Export Use` and `Use M as
A` (r3.99), `range`, `array`, `Fill`, `Self owned` reserved by CANON-9,
`Public` at the end of a header, the one `else` of a `case`, `variant` only
in a loop that may not end, `do` reserved by CANON-2, the `:` that a section
header does not take (`State :`, `Type :`, `Const :`), the bare `:` block
inside a routine, and every check of ownership, types, scopes, contracts and
invariants.

`tools/grammar_consistency.py`: three comments corrected. `then` is a
contextual word of `pos then`, not of a conditional expression; the list of
forbidden terminals in the docstring matches the code; `do` is reserved by
CANON-2, not kept to answer a construction that no longer exists.

## Impact

`src/compiler/parser/Parser.cpp` (-110 lines), `Parser.h`,
`semantic/SemanticStatements.cpp`, `semantic/SemanticCalls.cpp`,
`tools/grammar_consistency.py`, the nine `.err` expectations of the tests
that prove the rejection, `tests/semantic/valid/former-keywords-as-identifiers.inox`
(a routine named `Module`, variables named `Otherwise` and `Then`),
`docs/openspec/specs/language/sets/spec.md` (the scenario promised the old
name's message), CHANGELOG, revisions (0.4.1.3.141) and `Version.h`.

Of the 1203 programs the snapshots cover, none that the compiler lowers
changes its IR or its typed IR; the differences observed are the diagnostic
text of thirteen invalid programs, each declared in this change's
expectation files (the nine with an updated `.err`, the two State and Const
colon programs, and `tests/parser/invalid/on-binding-colon.inox` and
`on-legacy-do.inox`, which have no `.err` and only have to fail). The
programs the snapshots do not cover are the subject of the suite, which
passes unchanged. The rules the constitution states about these
constructions are untouched, and the scenarios that name these tests stay
true, so `docs/openspec/specs/constitution/spec.md` is not edited.
