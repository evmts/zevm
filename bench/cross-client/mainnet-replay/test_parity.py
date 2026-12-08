import unittest

import parity


class ParityTests(unittest.TestCase):
    def test_plan_uses_separate_physical_cores_on_one_socket(self):
        topology = {i: (0, i // 2) for i in range(16)}
        self.assertEqual(parity.plan(topology), (list(range(0, 12, 2)), [12, 14]))

    def test_plan_uses_first_socket_with_eight_cores(self):
        topology = {i: (0 if i < 4 else 1, i) for i in range(12)}
        self.assertEqual(parity.plan(topology), (list(range(4, 10)), [10, 11]))

    def test_plan_rejects_only_seven_available_cores(self):
        with self.assertRaisesRegex(ValueError, "eight"):
            parity.plan({i: (0, i // 2) for i in range(14)})

    def test_rejects_sibling_overlap_and_reused_logical_cpus(self):
        for drivers in ([(6, 0, 2), (7, 0, 6)], [(2, 0, 6), (7, 0, 7)]):
            with self.assertRaisesRegex(ValueError, "distinct"):
                parity.validate_placement([(i, 0, i) for i in range(6)], drivers)
