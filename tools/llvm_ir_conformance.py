#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Marcelo Fortes and Inox contributors. All rights reserved.
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
"""Check that an LLVM assembler accepts the IR Inox emits for every program.

Inox emits textual LLVM IR and hands it to clang (CANON-23, E11). What that
text may contain is the LLVM version's rule, and the rule changes between
versions: LLVM 21 began rejecting a value whose named struct type is not yet
defined where the value stands ("invalid type for null constant"), which the
compiler's own suites cannot see. This tool reads the IR of every program of
tests/, examples/ and stdlib/ with a chosen assembler, so the version the
maintainer builds with reports its verdict here instead of on one machine.
The reference for IR conformance is the LLVM 23.1.7 release, which a CI job
reads the IR with.

Usage:  python3 tools/llvm_ir_conformance.py path/to/inox [--assembler llvm-as]
                [--minimum-accepted N] [--timeout SECONDS]

The assembler is `llvm-as` on PATH unless `--assembler` or INOX_LLVM_AS names
another one (a full path, `llvm-as-23`). The compiler and the assembler are
resolved to executable files before they are run, and the assembler is held
to the name of an LLVM assembler.

A program the compiler does not lower emits no IR and is not this tool's
subject: the suites check what such a program reports, and here it is counted
as without IR. Everything else is read by the assembler, and the exit status
is 1 when any program's IR is rejected, when the compiler or the assembler
does not finish within the timeout, when fewer than `--minimum-accepted`
programs are accepted, or when the assembler is absent. A timeout is a
failure of this tool, never a program without IR: it hides whether the IR
would have been accepted, and it would otherwise lower the coverage in
silence. `--minimum-accepted` is how a gate states the coverage it knows:
the CI job passes the number this repository's programs reach, so a run that
reads fewer programs fails instead of reporting a smaller number as success.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ("tests", "examples", "stdlib")
TIMEOUT_SECONDS = 60

# The two programs this tool runs come from the command line or the
# environment, so each is resolved to an executable file before it is run,
# and the assembler is also held to the name of an LLVM assembler
# (`llvm-as`, `llvm-as-23`, `llvm-as-23.1.7`, with `.exe` on Windows).
ASSEMBLER_NAME = re.compile(r"llvm-as(-[0-9]+(\.[0-9]+)*)?(\.exe)?$")

ACCEPTED = "accepted"
REJECTED = "rejected"
TIMED_OUT = "timed out"
WITHOUT_IR = "without IR"


@dataclass(frozen=True)
class Outcome:
    """What reading one program's IR established."""

    program: Path
    state: str
    detail: str = ""

    @property
    def failed(self) -> bool:
        return self.state in (REJECTED, TIMED_OUT)


def resolved_program(named: str, expected: re.Pattern[str] | None = None) -> tuple[str | None, str]:
    """The path of the program to run, or None and what is wrong with it."""
    found = shutil.which(named) or (named if Path(named).is_file() else None)
    if found is None:
        return None, named + " was not found"
    path = Path(found).resolve()
    if not path.is_file() or not os.access(path, os.X_OK):
        return None, str(path) + " is not an executable file"
    if expected is not None and not expected.fullmatch(path.name):
        return None, str(path) + " is not named like an LLVM assembler"
    return str(path), ""


def programs() -> list[Path]:
    found: list[Path] = []
    for folder in SOURCES:
        found.extend(sorted((ROOT / folder).rglob("*.inox")))
    return found


def emitted_ir(compiler: str, program: Path, timeout: float = TIMEOUT_SECONDS) -> tuple[bytes | None, bool]:
    """One program's module, and whether the compiler ran out of time.

    The module is None when the compiler emits no IR for the program, which
    a program the compiler rejects or does not lower does by design.
    """
    environment = dict(os.environ, INOX_STDLIB=str(ROOT / "stdlib"))
    try:
        result = subprocess.run([compiler, "--emit-llvm", program.name], cwd=program.parent,
                                capture_output=True, timeout=timeout, env=environment)
    except subprocess.TimeoutExpired:
        return None, True
    module = result.stdout if result.returncode == 0 and result.stdout.strip() else None
    return module, False


def rejection(assembler: str, module: bytes, directory: Path, name: str,
              timeout: float = TIMEOUT_SECONDS) -> tuple[str | None, bool]:
    """The assembler's first complaint, and whether it ran out of time."""
    source = directory / (name + ".ll")
    source.write_bytes(module)
    try:
        result = subprocess.run([assembler, "-o", os.devnull, str(source)],
                                capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, True
    finally:
        source.unlink(missing_ok=True)
    if result.returncode == 0:
        return None, False
    complaint = result.stderr.decode("utf-8", "replace").strip().splitlines()
    return (complaint[0] if complaint else "exit code " + str(result.returncode)), False


def inspect(compiler: str, assembler: str, program: Path, directory: Path, name: str,
            timeout: float = TIMEOUT_SECONDS) -> Outcome:
    module, expired = emitted_ir(compiler, program, timeout)
    if expired:
        return Outcome(program, TIMED_OUT, "the compiler did not finish within " + str(timeout) + "s")
    if module is None:
        return Outcome(program, WITHOUT_IR)
    complaint, expired = rejection(assembler, module, directory, name, timeout)
    if expired:
        return Outcome(program, TIMED_OUT, "the assembler did not finish within " + str(timeout) + "s")
    if complaint is not None:
        return Outcome(program, REJECTED, complaint)
    return Outcome(program, ACCEPTED)


def report(outcomes: list[Outcome], minimum_accepted: int, label: str,
           output=sys.stdout) -> int:
    """Print what each failure was and the counts; answer the exit status."""
    counted = {state: [outcome for outcome in outcomes if outcome.state == state]
               for state in (ACCEPTED, REJECTED, TIMED_OUT, WITHOUT_IR)}
    for outcome in outcomes:
        if outcome.failed:
            print(outcome.state.upper().replace(" ", "") + " "
                  + outcome.program.relative_to(ROOT).as_posix() + ": " + outcome.detail, file=output)
    accepted = len(counted[ACCEPTED])
    short = accepted < minimum_accepted
    if short:
        print("COVERAGE " + str(accepted) + " programs accepted, at least "
              + str(minimum_accepted) + " expected", file=output)
    print("llvm_ir_conformance: " + str(accepted) + " accepted, " + str(len(counted[REJECTED]))
          + " rejected, " + str(len(counted[TIMED_OUT])) + " timed out, "
          + str(len(counted[WITHOUT_IR])) + " without IR (" + label + ")", file=output)
    return 1 if short or counted[REJECTED] or counted[TIMED_OUT] else 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", help="the Inox compiler to read the IR of")
    parser.add_argument("--assembler", default=os.environ.get("INOX_LLVM_AS", "llvm-as"),
                        help="the LLVM assembler to read the IR with (default: llvm-as)")
    parser.add_argument("--minimum-accepted", type=int, default=0, metavar="N",
                        help="fail when fewer than N programs are accepted (default: 0)")
    parser.add_argument("--timeout", type=float, default=TIMEOUT_SECONDS, metavar="SECONDS",
                        help="how long the compiler and the assembler may take per program")
    arguments = parser.parse_args(argv)

    assembler, complaint = resolved_program(arguments.assembler, ASSEMBLER_NAME)
    if assembler is None:
        print("llvm_ir_conformance: " + complaint, file=sys.stderr)
        return 1
    version = subprocess.run([assembler, "--version"], capture_output=True, text=True)
    label = next((line.strip() for line in version.stdout.splitlines() if "version" in line), assembler)

    compiler, complaint = resolved_program(arguments.compiler)
    if compiler is None:
        print("llvm_ir_conformance: " + complaint, file=sys.stderr)
        return 1
    sources = programs()
    with tempfile.TemporaryDirectory() as workspace:
        directory = Path(workspace)

        def verdict(index_and_program: tuple[int, Path]) -> Outcome:
            index, program = index_and_program
            return inspect(compiler, assembler, program, directory, str(index), arguments.timeout)

        with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
            outcomes = list(pool.map(verdict, enumerate(sources)))

    return report(outcomes, arguments.minimum_accepted, label)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
