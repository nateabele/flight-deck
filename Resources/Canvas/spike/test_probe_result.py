"""The native probe must fail when a recorded invariant fails."""
import copy
import json
from pathlib import Path
import unittest

from probe_result import validate_result


class ProbeResultTests(unittest.TestCase):
    def setUp(self):
        self.result = json.loads((Path(__file__).parent / 'evidence/result.json').read_text())

    def test_recorded_success(self):
        validate_result(self.result)

    def test_each_required_invariant_can_fail_the_gate(self):
        corruptions = [
            lambda r: r.update(fingerprintRejected=False),
            lambda r: r.update(revokedRejected=False),
            lambda r: r.update(subframeRejected=False),
            lambda r: r.update(terminationDelegate=False),
            lambda r: r.update(terminatedPID=0),
            lambda r: r.update(visibleWindowsAfterOffscreen=1),
            lambda r: r.update(handlerAfterNavigation=True),
            lambda r: r['isolationBeforeNavigation'].update(fileRead=True),
            lambda r: r['isolationAfterNavigation'].update(handler=True),
            lambda r: r['duplicate'].update(sequence=2),
            lambda r: r['restart'].update(sequence=1),
            lambda r: r['offscreen'].update(nodes=999),
            lambda r: r['closed']['state'].update(focused=False),
            lambda r: r['restart']['state'].update(value='lost'),
            lambda r: r['offscreen']['samples'].pop(),
        ]
        for index, corrupt in enumerate(corruptions):
            with self.subTest(index=index):
                result = copy.deepcopy(self.result)
                corrupt(result)
                with self.assertRaises((ValueError, KeyError)):
                    validate_result(result)


if __name__ == '__main__':
    unittest.main()
