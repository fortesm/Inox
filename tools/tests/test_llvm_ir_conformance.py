"""Tests for the LLVM IR conformance verifier, without building Inox.

They hold the two verdicts a reader of a passing run must be able to trust:
a timeout is a failure of the verifier and never a program without IR, and a
run that reads fewer programs than the gate states fails instead of
reporting a smaller number as success. A program that emits no IR by design
stays what it is: not this tool's subject.
"""
import importlib.util
import io
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / "llvm_ir_conformance.py"
spec = importlib.util.spec_from_file_location("llvm_ir_conformance", SOURCE)
conformance = importlib.util.module_from_spec(spec)
# The module declares a dataclass, which reads its own module while it is
# built, so the module is known before it runs.
sys.modules[spec.name] = conformance
spec.loader.exec_module(conformance)

ROOT = conformance.ROOT


def executable(directory: Path, name: str, script: str) -> str:
    path = directory / name
    path.write_text("#!/bin/sh\n" + script, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH)
    return str(path)


class ConformanceVerifierTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.program = ROOT / "tests" / "codegen" / "llvm-state-global-type-order-smoke.inox"
        self.module = b"%t = type { i64 }\n@g = internal global %t zeroinitializer\n"
        self.accepting = executable(self.directory, "accept", "exit 0\n")
        self.emitting = executable(self.directory, "emit", "printf '%s' '" + self.module.decode() + "'\n")

    def outcome(self, compiler: str, assembler: str) -> conformance.Outcome:
        return conformance.inspect(compiler, assembler, self.program, self.directory, "unit", timeout=1)

    def states(self, *outcomes: conformance.Outcome) -> list[str]:
        return [outcome.state for outcome in outcomes]

    def exit_status(self, outcomes: list[conformance.Outcome], minimum: int = 0) -> tuple[int, str]:
        written = io.StringIO()
        status = conformance.report(outcomes, minimum, "LLVM version 23.1.7", written)
        return status, written.getvalue()

    # A timeout is a failure, not a program without IR.

    def test_a_compiler_that_does_not_finish_is_a_failure(self):
        slow = executable(self.directory, "slow-compiler", "sleep 30\n")
        outcome = self.outcome(slow, self.accepting)
        self.assertEqual(outcome.state, conformance.TIMED_OUT)
        self.assertTrue(outcome.failed)
        self.assertIn("compiler did not finish", outcome.detail)

    def test_an_assembler_that_does_not_finish_is_a_failure(self):
        slow = executable(self.directory, "slow-assembler", "sleep 30\n")
        outcome = self.outcome(self.emitting, slow)
        self.assertEqual(outcome.state, conformance.TIMED_OUT)
        self.assertTrue(outcome.failed)
        self.assertIn("assembler did not finish", outcome.detail)

    def test_a_timeout_makes_the_run_fail_and_is_named(self):
        timed_out = conformance.Outcome(self.program, conformance.TIMED_OUT, "the assembler did not finish")
        status, written = self.exit_status([conformance.Outcome(self.program, conformance.ACCEPTED), timed_out])
        self.assertEqual(status, 1)
        self.assertIn("TIMEDOUT", written)
        self.assertIn("1 timed out", written)

    # A program that emits no IR by design is not this tool's subject.

    def test_a_program_without_ir_is_neither_accepted_nor_a_failure(self):
        silent = executable(self.directory, "no-ir", "exit 1\n")
        outcome = self.outcome(silent, self.accepting)
        self.assertEqual(outcome.state, conformance.WITHOUT_IR)
        self.assertFalse(outcome.failed)
        status, written = self.exit_status([outcome, conformance.Outcome(self.program, conformance.ACCEPTED)], 1)
        self.assertEqual(status, 0)
        self.assertIn("1 accepted", written)
        self.assertIn("1 without IR", written)

    def test_an_empty_module_is_a_program_without_ir(self):
        blank = executable(self.directory, "blank", "printf '%s' '   '\n")
        self.assertEqual(self.outcome(blank, self.accepting).state, conformance.WITHOUT_IR)

    # Reduced coverage fails instead of passing with a smaller number.

    def test_fewer_accepted_programs_than_required_fails(self):
        accepted = [conformance.Outcome(self.program, conformance.ACCEPTED) for _ in range(468)]
        status, written = self.exit_status(accepted, 469)
        self.assertEqual(status, 1)
        self.assertIn("COVERAGE 468 programs accepted, at least 469 expected", written)

    def test_the_required_number_of_accepted_programs_passes(self):
        accepted = [conformance.Outcome(self.program, conformance.ACCEPTED) for _ in range(469)]
        status, written = self.exit_status(accepted, 469)
        self.assertEqual(status, 0)
        self.assertNotIn("COVERAGE", written)

    def test_programs_without_ir_do_not_count_towards_the_coverage(self):
        outcomes = [conformance.Outcome(self.program, conformance.ACCEPTED)]
        outcomes += [conformance.Outcome(self.program, conformance.WITHOUT_IR) for _ in range(10)]
        self.assertEqual(self.exit_status(outcomes, 2)[0], 1)

    # The programs the tool runs are resolved and checked first.

    def test_an_assembler_named_like_an_llvm_assembler_is_resolved(self):
        for name in ("llvm-as", "llvm-as-23", "llvm-as-23.1.7"):
            path = executable(self.directory, name, "exit 0\n")
            resolved, complaint = conformance.resolved_program(path, conformance.ASSEMBLER_NAME)
            self.assertEqual((resolved, complaint), (path, ""))

    def test_an_assembler_with_another_name_is_refused(self):
        resolved, complaint = conformance.resolved_program(self.accepting, conformance.ASSEMBLER_NAME)
        self.assertIsNone(resolved)
        self.assertIn("not named like an LLVM assembler", complaint)

    def test_a_program_that_is_not_an_executable_file_is_refused(self):
        plain = self.directory / "not-executable"
        plain.write_text("", encoding="utf-8")
        self.assertIn("not an executable file", conformance.resolved_program(str(plain))[1])
        self.assertIn("was not found", conformance.resolved_program(str(self.directory / "absent"))[1])

    # What a rejection and an accepted module do.

    def test_a_rejected_module_is_a_failure_with_the_assembler_s_complaint(self):
        refusing = executable(self.directory, "refuse", "echo 'error: invalid type for null constant' >&2\nexit 1\n")
        outcome = self.outcome(self.emitting, refusing)
        self.assertEqual(outcome.state, conformance.REJECTED)
        self.assertIn("invalid type for null constant", outcome.detail)
        status, written = self.exit_status([outcome])
        self.assertEqual(status, 1)
        self.assertIn("REJECTED", written)

    def test_an_accepted_module_passes_and_leaves_no_file_behind(self):
        before = set(os.listdir(self.directory))
        self.assertEqual(self.outcome(self.emitting, self.accepting).state, conformance.ACCEPTED)
        self.assertEqual(set(os.listdir(self.directory)), before)
        self.assertEqual(self.exit_status([conformance.Outcome(self.program, conformance.ACCEPTED)])[0], 0)


if __name__ == "__main__":
    unittest.main()
