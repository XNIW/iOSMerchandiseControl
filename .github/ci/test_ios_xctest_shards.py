import contextlib
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest import mock


CI = runpy.run_path(str(Path(__file__).with_name('ios-xctest-shards.py')))
HEAD = 'a' * 40
RUN = '42'
SHARDS = {
    'ui-core': 'iOSMerchandiseControlUITests/ExampleTests/testCore',
    'ui-tab-cycles': 'iOSMerchandiseControlUITests/ExampleTests/testTabs',
}
STEPS = [dict(name=name, status='completed', conclusion='success') for name in (
    'XCTest exact coverage shard', 'Account for every selected test',
)]


def job(shard, attempt=1, **overrides):
    return dict({
        'name': f'XCTest ({shard})', 'head_sha': HEAD, 'run_id': int(RUN),
        'run_attempt': attempt, 'runner_id': 67, 'status': 'completed', 'conclusion': 'success',
        'created_at': '2026-12-15T12:00:00Z', 'started_at': '2026-12-15T12:00:02Z',
        'completed_at': '2026-12-15T12:01:00Z', 'steps': copy.deepcopy(STEPS),
    }, **overrides)


class XCTestResultExportTests(unittest.TestCase):
    def test_skip_reasons_from_supported_xcode_exports(self):
        test = {
            'nodeType': 'Test Case', 'nodeIdentifier': 'ExampleTests/testCore()',
            'result': 'Skipped',
        }
        bundle = {'nodeType': 'UI test bundle', 'name': 'iOSMerchandiseControlUITests', 'children': [test]}
        reason = 'Requires explicit test environment admission.'
        cases = (
            ([{'nodeType': 'Failure Message', 'name': 'Test skipped - ' + reason}], True),
            ([{'nodeType': 'Skip Message', 'name': 'Test skipped - ' + reason}], True),
            ([{'nodeType': 'Skip Message', 'name': 'Test skipped - '}], False),
            ([
                {'nodeType': 'Failure Message', 'name': 'Test skipped - ' + reason},
                {'nodeType': 'Skip Message', 'name': 'Test skipped - conflicting reason'},
            ], False),
        )
        for children, valid in cases:
            with self.subTest(children=children):
                test['children'] = children
                exported, reasons = CI['test_cases'](bundle)
                self.assertEqual(exported, {SHARDS['ui-core']: 'Skipped'})
                self.assertEqual(reasons, {SHARDS['ui-core']: reason} if valid else {})


class CoverageReceiptTests(unittest.TestCase):
    def setUp(self):
        suite = tempfile.TemporaryDirectory()
        self.addCleanup(suite.cleanup)
        self.root = Path(suite.name)
        self.manifest = self.root / 'manifest.json'
        CI['write'](self.manifest, {
            'allowedOptInSkips': [SHARDS['ui-core']],
            'shards': [dict(id=shard, expected=[case], onlyTesting=[case]) for shard, case in SHARDS.items()],
        })
        self.settings = dict(RUNNER_TEMP=suite.name, GITHUB_RUN_ID=RUN, GITHUB_RUN_ATTEMPT='1',
                             EXPECTED_HEAD=HEAD, MATRIX_RESULT='success', SHARD_DOWNLOAD_OUTCOME='success')

    def write_receipt(self, shard, attempt=1, result='Passed', **overrides):
        case = SHARDS[shard]
        status = {'Passed': 'PASS', 'Skipped': 'COMPLETE_WITH_OPT_IN_SKIPS', 'Failed': 'FAIL'}[result]
        record = {
            'head': HEAD, 'runId': RUN, 'runAttempt': str(attempt), 'shard': shard,
            'manifestSHA256': hashlib.sha256(self.manifest.read_bytes()).hexdigest(),
            'coverageScope': 'FULL_SHARD', 'activeExpected': [case], 'deferredIds': [],
            'userDeferral': None, 'selectedOnlyTesting': [case], 'status': status, 'cases': {case: result},
            'counts': {result: 1}, 'observedCounts': {result: 1}, 'xcodeExit': 65 if result == 'Failed' else 0,
            'expectedTotal': 1, 'observedTotal': 1, 'deferredTotal': 0, 'errors': [], 'skipReasons': {},
        }
        path = self.root / f'task146-ci-coverage-{shard}-{RUN}-{attempt}' / 'coverage.json'
        CI['write'](path, dict(record, **overrides))
        return path

    def evaluate(self, records):
        CI['write'](self.root / 'ios-shard-jobs.json', [{'jobs': records}])
        globals_ = CI['aggregate'].__globals__
        with (mock.patch.dict(globals_, {'MANIFEST': self.manifest}), mock.patch.dict(os.environ, self.settings),
              contextlib.redirect_stdout(io.StringIO())):
            exit_code = CI['aggregate'](self.root)
        return exit_code, json.loads((self.root / 'aggregate.json').read_text())

    def test_fast_profile_preserves_unit_target_and_only_active_smoke(self):
        manifest = CI['load_manifest']()
        unit = CI['selected_shard'](manifest, 'unit-target')
        fast = CI['selected_shard'](manifest, 'fast')
        self.assertEqual(fast['expected'], unit['expected'] + [CI['FAST_SMOKE']])
        self.assertEqual(fast['onlyTesting'], ['iOSMerchandiseControlTests', CI['FAST_SMOKE']])
        self.assertFalse(CI['shard_selection'](manifest, fast)['deferredIds'])
        manifest['allowedOptInSkips'].append(CI['FAST_SMOKE'])
        with self.assertRaises(AssertionError):
            CI['selected_shard'](manifest, 'fast')

    def test_fast_profile_rejects_missing_smoke_wrong_scope_and_missing_release(self):
        self.settings['IOS_CI_PROFILE'] = 'fast'
        unit = 'iOSMerchandiseControlTests/ExampleTests/testUnit'
        smoke = CI['FAST_SMOKE']
        CI['write'](self.manifest, {
            'allowedOptInSkips': [],
            'shards': [dict(id='unit-target', expected=[unit], onlyTesting=['iOSMerchandiseControlTests']),
                       dict(id='ui-core', expected=[smoke, SHARDS['ui-core']], onlyTesting=[smoke, SHARDS['ui-core']])],
        })
        steps = STEPS + [dict(name=name, status='completed', conclusion='success') for name in (
            'Build Debug', 'Verify shared contract hashes', 'Check canonical local device helpers',
            'Analyze', 'Secret scan', 'Build Release')]
        with mock.patch.dict(SHARDS, fast=unit):
            for scope, missing, release, expected in [('FAST_PR_MAIN', False, True, 0),
                                                      ('FAST_PR_MAIN', True, True, 1),
                                                      ('FULL_SHARD', False, True, 1),
                                                      ('FOCUSED_NOT_FINAL', False, True, 1),
                                                      ('FAST_PR_MAIN', False, False, 1)]:
                cases = [unit] if missing else [unit, smoke]
                self.write_receipt('fast', coverageScope=scope, activeExpected=[unit, smoke],
                                   selectedOnlyTesting=['iOSMerchandiseControlTests', smoke],
                                   cases=dict.fromkeys(cases, 'Passed'), expectedTotal=2, observedTotal=len(cases),
                                   counts={'Passed': len(cases)}, observedCounts={'Passed': len(cases)})
                exit_code, report = self.evaluate([job('fast', steps=steps if release else steps[:-1])])
                self.assertEqual(exit_code, expected, report['errors'])
                self.assertEqual(report['outsideProfile'], 1)
                self.assertEqual(report['profile'], 'fast')
                self.assertNotIn(SHARDS['ui-core'], report['cases'])


    def test_consumes_only_proven_receipts_and_preserves_allowed_skip_reason(self):
        reason = 'Requires explicit test environment admission.'
        self.write_receipt('ui-core', result='Skipped', skipReasons={SHARDS['ui-core']: reason})
        self.write_receipt('ui-tab-cycles')
        code, result = self.evaluate([job(shard) for shard in SHARDS])
        self.assertEqual(code, 0)
        self.assertEqual(result['counts'], {'Passed': 1, 'Skipped': 1})
        self.assertEqual(result['skipReasons'], {SHARDS['ui-core']: reason})

    def test_malformed_receipt_retains_the_other_shard(self):
        path = self.write_receipt('ui-core')
        path.write_text('[]')
        self.write_receipt('ui-tab-cycles')
        code, result = self.evaluate([job(shard) for shard in SHARDS])
        self.assertEqual((code, result['counts']), (1, {'NOT_RUN': 1, 'Passed': 1}))
        self.assertTrue(any('invalid coverage receipt' in error for error in result['errors']))

    def test_invalid_or_missing_job_records_fail_only_the_affected_shard(self):
        self.write_receipt('ui-core')
        self.write_receipt('ui-tab-cycles')
        good = job('ui-tab-cycles')
        invalid_records = ([], [job('ui-core'), job('ui-core')],
                           [job('ui-core', head_sha='b' * 40)], [job('ui-core', steps=['malformed'])])
        for invalid in invalid_records:
            with self.subTest(invalid=invalid):
                code, result = self.evaluate(invalid + [good])
                self.assertEqual((code, result['counts']), (1, {'NOT_RUN': 1, 'Passed': 1}))

    def test_fresh_failed_attempt_owns_result_and_cannot_reuse_old_success(self):
        self.settings['GITHUB_RUN_ATTEMPT'] = '2'
        self.write_receipt('ui-core')
        self.write_receipt('ui-tab-cycles')
        self.write_receipt('ui-core', attempt=2, result='Failed')
        copied_pass = job('ui-tab-cycles', 2, created_at='2026-12-15T13:00:00Z')
        fresh_failure = job('ui-core', 2, conclusion='failure')
        code, result = self.evaluate([job(shard) for shard in SHARDS] + [fresh_failure, copied_pass])
        self.assertEqual((code, result['counts']), (1, {'Failed': 1, 'Passed': 1}))
        self.assertEqual(result['shardAttempts']['ui-core'], 2)

    def test_partial_rerun_retains_a_real_execution_and_keeps_unassigned_cancelled(self):
        self.settings['GITHUB_RUN_ATTEMPT'] = '2'
        self.write_receipt('ui-core')  # Must be ignored, since this job never ran.
        self.write_receipt('ui-tab-cycles')
        original_cancel = job('ui-core', conclusion='cancelled', runner_id=0, steps=[],
                              started_at='2026-12-15T12:00:00Z')
        copied_cancel = dict(original_cancel, run_attempt=2, runner_id=None,
                             created_at='2026-12-15T13:00:00Z', started_at='2026-12-15T13:00:00Z')
        original_pass = job('ui-tab-cycles')
        copied_pass = dict(original_pass, run_attempt=2, created_at='2026-12-15T13:00:00Z')
        code, result = self.evaluate([original_cancel, copied_cancel, original_pass, copied_pass])
        self.assertEqual((code, result['counts']), (1, {'NOT_RUN': 1, 'Passed': 1}))
        self.assertEqual(result['shardAttempts'], {'ui-tab-cycles': 1})

    def test_missing_current_record_cannot_use_an_old_success(self):
        self.settings['GITHUB_RUN_ATTEMPT'] = '2'
        self.write_receipt('ui-core')
        self.write_receipt('ui-tab-cycles', attempt=2)
        code, result = self.evaluate([job('ui-core'), job('ui-tab-cycles', 2)])
        self.assertEqual((code, result['counts']), (1, {'NOT_RUN': 1, 'Passed': 1}))

    def test_unverified_case_map_or_unstarted_xctest_cannot_claim_observations(self):
        self.write_receipt('ui-tab-cycles')
        self.write_receipt('ui-core', observedCounts={'Passed': 4})
        records = [job(shard) for shard in SHARDS]
        code, result = self.evaluate(records)
        self.assertEqual((code, result['counts']), (1, {'NOT_RUN': 1, 'Passed': 1}))

        self.write_receipt('ui-core')
        records[0]['conclusion'] = 'failure'
        records[0]['steps'][0]['conclusion'] = 'skipped'
        code, result = self.evaluate(records)
        self.assertEqual((code, result['counts']), (1, {'NOT_RUN': 1, 'Passed': 1}))

    def test_incomplete_execution_scope_or_skip_reason_cannot_qualify(self):
        self.write_receipt('ui-tab-cycles')
        records = [job(shard) for shard in SHARDS]
        for result, overrides in (('Passed', {'xcodeExit': None}),
                                  ('Passed', {'coverageScope': 'FOCUSED_NOT_FINAL'}), ('Skipped', {})):
            with self.subTest(result=result, overrides=overrides):
                self.write_receipt('ui-core', result=result, **overrides)
                self.assertEqual(self.evaluate(records)[0], 1)
        self.write_receipt('ui-core')
        self.assertEqual(self.evaluate([job('ui-core', steps=[]), records[1]])[0], 1)

    def test_reason_is_read_from_the_actual_xctest_export_shape(self):
        node = {'nodeType': 'Test Case', 'nodeIdentifier': SHARDS['ui-core'] + '()', 'result': 'Skipped',
                'children': [{'nodeType': 'Failure Message', 'name': 'Test skipped - Fixture gated.'}]}
        self.assertEqual(CI['test_cases'](node), ({SHARDS['ui-core']: 'Skipped'}, {SHARDS['ui-core']: 'Fixture gated.'}))


if __name__ == '__main__':
    unittest.main()
