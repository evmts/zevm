"""Regression checks for the checked-in proof gate. Uses the real Z3 CLI."""
from __future__ import annotations

import contextlib
import io
import itertools
from pathlib import Path
import random
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import run_smt_suite as suite


LLVM_RUNNER = suite.REPO / "verify/llvm/llvm_ir_verify.py"
run_llvm_solver = runpy.run_path(str(LLVM_RUNNER))["run_solver"]


def llvm_status(code, output):
    result = subprocess.CompletedProcess(["solver"], code, output, "")
    with patch.object(subprocess, "run", return_value=result):
        try:
            return run_llvm_solver(["solver"], "(check-sat)")[0]
        except RuntimeError:
            return "error"


class GateHistory(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="zevm-gate-")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)

    def test_integer_queries_require_z3_even_when_bitwuzla_is_installed(self):
        # Auto mode prefers Bitwuzla. Neither integer logic is supported by that solver.
        integers = [t for t in suite.THEOREMS if t.logic in ("QF_LIA", "QF_NIA")]
        jobs = suite.build_jobs(integers, self.tmp, 8)
        self.assertIn("block_length_prefix_inverse", [t.name for t in integers])
        self.assertEqual(len(jobs), len(integers) + sum(bool(t.hyps) for t in integers))
        for label, _, _, _, solver in jobs:
            with self.subTest(query=label):
                self.assertEqual(solver, "z3")

    def test_gpu_gas_settlement_uses_z3_for_proof_and_vacuity(self):
        # The proof exceeds the gate's 30-second deadline on Bitwuzla 0.11.1.
        name = "gpu_final_gas_settlement"
        jobs = suite.build_jobs([t for t in suite.THEOREMS if t.name == name], self.tmp, 30)
        self.assertEqual(
            [(label, solver) for label, _, _, _, solver in jobs],
            [(name, "z3"), (f"{name} [vacuity]", "z3")],
        )

    def test_mixed_solver_batches_dispatch_each_proof_and_vacuity_once(self):
        # Checking build_jobs alone misses a lost override or duplicate in run_jobs.
        forced = {
            "block_length_prefix_inverse",
            "block_length_append_one_envelope",
            "block_length_request_field_and_osaka_ceiling",
            "gpu_final_gas_settlement",
        }
        control = next(t for t in suite.THEOREMS if t.logic == "QF_BV" and t.hyps and not t.solver)
        batch = [t for t in suite.THEOREMS if t.name in forced] + [control]
        jobs = suite.build_jobs(batch, self.tmp, 30)
        rng = random.Random(0x919D74AE)
        for solvers in (["bitwuzla"], ["z3"], ["bitwuzla", "z3"], ["z3", "bitwuzla"]):
            expected = [
                (solver, name + suffix)
                for name in sorted(forced | {control.name})
                for solver in (solvers if name == control.name else ["z3"])
                for suffix in (".smt2", ".vacuity.smt2")
            ]
            for workers in (1, 3):
                rng.shuffle(jobs)
                seen = []

                def record(solver, path, timeout):
                    seen.append((solver, path.name))
                    return ("sat" if path.name.endswith(".vacuity.smt2") else "unsat", 0, "")

                with self.subTest(solvers=solvers, workers=workers):
                    with patch.object(suite, "solve_file", record), contextlib.redirect_stdout(io.StringIO()):
                        result = suite.run_jobs(jobs, solvers, len(solvers) == 2, workers)
                    self.assertEqual(result, (len(expected), 0))
                    self.assertCountEqual(seen, expected)

    def test_z3_error_after_expected_result_is_not_a_proof(self):
        path = self.tmp / "query.smt2"
        for answer, assertion in [("unsat", "(assert false)"), ("sat", "(assert true)")]:
            for tail in ["", "(assert )", "(check-sat)"]:
                with self.subTest(answer=answer, tail=tail):
                    path.write_text(f"(set-logic QF_BV)\n{assertion}\n(check-sat)\n{tail}\n")
                    jobs = [("single query", path, answer, 8, "")]
                    with contextlib.redirect_stdout(io.StringIO()) as log:
                        result = suite.run_jobs(jobs, ["z3"], False, 1)
                    self.assertEqual(result, (1, int(bool(tail))), log.getvalue())

    def test_all_result_classes(self):
        # Exhaust the observable partition: zero/nonzero exit and the trimmed
        # stdout equal to exactly one status or anything else. Include both
        # orders of every pair of distinct verdicts and process signals.
        tokens = ["sat", "unsat", "unknown", "error", "", "(error)", "unsupported"]
        outputs = tokens + [a + "\n" + b for a, b in itertools.product(tokens, repeat=2)]
        for code, output in itertools.product([0, 1, 2, 127, -9], outputs):
            expected = output.strip() if (code, output.strip()) in {
                (0, "sat"), (0, "unsat"), (0, "unknown")
            } else "error"
            self.assertEqual(suite.solver_status(code, output), expected, (code, output))
            self.assertEqual(llvm_status(code, output), expected, (code, output))
        rng = random.Random(0x7387D12)
        for _ in range(512):
            junk = "".join(rng.choices("xyz0123456789", k=rng.randrange(1, 40)))
            answer = rng.choice(["sat", "unsat"])
            output = answer + rng.choice(["\n", "\r\n", " "]) + junk
            self.assertEqual(suite.solver_status(0, output), "error")
            self.assertEqual(llvm_status(0, output), "error")

    def test_llvm_verdicts_and_counterexamples(self):
        # Equivalent programs have no model. A get-model query after unsat
        # caused Z3 to fail even on a genuinely equivalent pair.
        path = self.tmp / "pair.ll"
        dump = self.tmp / "proofs"
        for solver in ("z3", "bitwuzla"):
            if solver == "bitwuzla" and not shutil.which(solver):
                continue
            for delta in [0, 1]:
                with self.subTest(solver=solver, delta=delta):
                    path.write_text("".join(
                        f"define i8 @add_{kind}(i8 %x) {{\nentry:\n"
                        f"  %v = add i8 %x, {amount}\n  ret i8 %v\n}}\n"
                        for kind, amount in (("ref", 1), ("fast", 1 + delta))
                    ))
                    check = subprocess.run(
                        [sys.executable, "-B", str(LLVM_RUNNER), str(path), "--solver", solver, "--dump-smt", str(dump)],
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertEqual(check.returncode, delta, check.stdout + check.stderr)
                    if delta:
                        self.assertIn("define-fun arg_0", check.stdout)
                    replay = subprocess.run([solver, str(dump / "add.equiv.smt2")],
                                            capture_output=True, text=True, timeout=8)
                    self.assertEqual(replay.returncode, 0, replay.stdout + replay.stderr)
                    self.assertEqual(replay.stdout.strip(), "sat" if delta else "unsat")

    def test_gate_model(self):
        # Read the decision table from the runner, including the classifier's
        # behavior on a valid first line with a malformed tail. The model
        # abstracts the exit code by zero/nonzero, and stdout by these six
        # trimmed classes. A separate CLI replay exercises actual processes.
        outputs = ("sat", "unsat", "unknown", "", "sat\n(error)", "unsat\nsat")
        cells = []
        for code, (i, text) in itertools.product([0, 1], enumerate(outputs)):
            result = suite.solver_status(code, text)
            self.assertEqual(result, llvm_status(code, text))
            if result in ("sat", "unsat"):
                zero = "ok" if code == 0 else "(not ok)"
                sat = "wantSat" if result == "sat" else "(not wantSat)"
                cells.append(f"(and {zero} {sat} (= output {i}))")
        # The second invariant models a location change without a body edit.
        # Prepending any positive number of lines shifts both rendered
        # locations. Checking the function hash alone cannot detect this.
        query = f"""
            (set-logic QF_LIA)
            (declare-const output Int)
            (declare-const ok Bool)
            (declare-const wantSat Bool)
            (declare-const line Int)
            (declare-const added Int)
            (declare-const pinMatches Bool)
            (define-fun trusted () Bool (or false {' '.join(cells)}))
            (define-fun expected () Bool (and ok (= output (ite wantSat 0 1))))
            (define-fun current () Bool (and pinMatches (= line (+ line added))))
            (assert (and (<= 0 output) (< output {len(outputs)}) (> line 0) (>= added 0)))
            (check-sat)
            (assert (or (distinct trusted expected)
                        (distinct current (and pinMatches (= added 0)))))
            (check-sat)
        """
        check = subprocess.run(["z3", "-in"], input=query, text=True, capture_output=True, timeout=8)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertEqual(check.stdout.split(), ["sat", "unsat"])

    def test_estimate_search_steps(self):
        # Exercise both probe rules and both outcomes on the generated model.
        thm = next(t for t in suite.THEOREMS if t.name == "simulation_history_gas_search_step")
        query = thm.render(vacuity=True).split("(check-sat)")[0]
        maximum = (1 << 64) - 1
        cases = [
            (21_000, 30_000_000, True, True, 21_000, 21_000),
            (23_206, 30_000_000, True, False, 23_207, 30_000_000),
            (maximum - 1, maximum, False, False, maximum, maximum),
            (0, maximum, False, True, 0, maximum // 2),
            (0, 10, False, False, 6, 10),
        ]
        for low, high, first, success, left, right in cases:
            query += f"""
                (push)
                (assert (= low {low})) (assert (= high {high}))
                (assert (= try_bound {str(first).lower()}))
                (assert (= success {str(success).lower()}))
                (assert (= next_low {left})) (assert (= next_high {right}))
                (check-sat)
                (pop)
            """
        result = subprocess.run(["z3", "-in"], input=query, text=True, capture_output=True, timeout=8)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.split(), ["sat"] * len(cases))

        # Keeping a failed probe inside the interval can loop forever.
        proof = thm.render(vacuity=False)
        self.assertEqual(proof.count("(+ mid 1)"), 1)
        broken = proof.replace("(+ mid 1)", "mid").replace(":status unsat", ":status sat")
        broken = broken.replace("(check-sat)", "(assert (= next_width width))\n(check-sat)")
        for text, verdict in [(proof, "unsat"), (broken, "sat")]:
            result = subprocess.run(["z3", "-in"], input=text, text=True, capture_output=True, timeout=8)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stdout.split(), [verdict])

    def test_source_location_shift_requires_both_fresh_proofs(self):
        # 1c7a0e2 moved createEnginePayloadJob by five lines without changing
        # the body pin. Replay the CLI with a real main and vacuity proof.
        here = self.tmp / "verify/smt"
        here.mkdir(parents=True)
        shutil.copy(suite.__file__, here)
        name = "engine_payload_id_counter_nonzero_and_monotone"
        harness = here / "check.py"
        harness.write_text(
            "import run_smt_suite as gate\n"
            f"gate.THEOREMS[:] = [t for t in gate.THEOREMS if t.name == {name!r}]\n"
            "assert len(gate.THEOREMS) == 1\n"
            "raise SystemExit(gate.main())\n"
        )
        source = self.tmp / "src/node/runtime.zig"
        source.parent.mkdir(parents=True)
        shutil.copy(suite.REPO / "src/node/runtime.zig", source)

        def invoke(*args, code=0):
            run = subprocess.run([sys.executable, "-B", str(harness), *args], cwd=self.tmp,
                                 capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, code, run.stdout + run.stderr)
            return run.stdout

        invoke("--update-pins", "--write-only")
        self.assertIn("2/2 queries passed", invoke("--check", "--solver", "z3"))
        protected = [here / "proofs", here / "model_pins.json"]
        initial = suite.tree_digest(protected)
        source.write_text("// insertion before function\n" * 5 + source.read_text())
        failed = invoke("--check", "--solver", "z3", code=1)
        self.assertEqual(failed.count("STALE committed proof"), 2, failed)
        self.assertIn("0 pin problem(s)", failed)
        self.assertEqual(initial, suite.tree_digest(protected))
        invoke("--write-only")
        self.assertIn("2/2 queries passed", invoke("--check", "--solver", "z3"))
        self.assertNotEqual(initial, suite.tree_digest(protected))

    def test_qualified_method_location_and_pin_are_independent(self):
        ref = suite.SourceRef("wire.zig", "StorageRanges.decode")
        # All combinations of two insertion sites of 0..15 lines. Changing
        # the unrelated method must never change the qualified body hash.
        for a, b in itertools.product(range(16), repeat=2):
            text = ("// comment\n" * a + "const Other = struct {\n"
                    f"    fn decode() u8 {{ return {a}; }}\n}};\n"
                    + "\n" * b + "pub const StorageRanges = struct {\n"
                    "    pub fn decode() u8 { return 9; }\n};\n")
            with patch.dict(suite._source_cache, {(suite.REPO, ref.path): text}):
                line, body = suite.extract_fn(ref)
                self.assertEqual(line, 5 + a + b)
                self.assertEqual(body.strip(), "pub fn decode() u8 { return 9; }")
                if a == b == 0:
                    initial = suite.fn_hash(ref)
                self.assertEqual(suite.fn_hash(ref), initial)
                with self.assertRaises(LookupError):
                    suite.extract_fn(suite.SourceRef(ref.path, "Missing.decode"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
