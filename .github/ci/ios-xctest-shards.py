#!/usr/bin/env python3
"""Bound one original test partition, then account for every discovered selector."""
import collections
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

MANIFEST = Path(__file__).with_name('ios-xctest-coverage.json')
ID = re.compile(r'iOSMerchandiseControl(?:UI)?Tests/[^/\s]+/test[^/\s]+')
# This finite16-selector exception records the user's2026-11-07 deferral.
# It changes CI dispatch only; source methods and complete discovery stay enabled.
T18_OS_OFFLINE = {
    f'iOSMerchandiseControlUITests/LocalAvailabilityRootUITests/testT18_{language}_{size}_{theme}_offline':
        f'ui-t18-{language}'
    for language in ('it', 'en', 'es', 'zh')
    for size in ('normal', 'max') for theme in ('light', 'dark')
}
USER_DEFERRAL = {
    'status': 'DEFERRED_USER', 'override': 'TASK146_USER_OVERRIDE_20261107',
    'reason': 'Questo lascialo per un altro momento, al momento non dispositivi fisici disponibili',
    'scope': 'CI_ONLY_REAL_IOS_OS_OFFLINE_T18',
}
QUALIFIED_STATUSES = {'PASS', 'COMPLETE_WITH_OPT_IN_SKIPS', 'COMPLETE_WITH_USER_DEFERRALS'}
XCTEST_STEP = 'XCTest exact coverage shard'


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


def load_manifest():
    manifest = json.loads(MANIFEST.read_text())
    shard_ids = [shard['id'] for shard in manifest['shards']]
    assert len(shard_ids) == len(set(shard_ids)), 'duplicate coverage shard'
    ids = [case for shard in manifest['shards'] for case in shard['expected']]
    assert ids and len(ids) == len(set(ids))
    assert all(ID.fullmatch(case) for case in ids)
    assert set(manifest['allowedOptInSkips']).issubset(ids)
    if 'userDeferredTests' in manifest:
        policy = manifest['userDeferredTests']
        assert policy == dict(USER_DEFERRAL, selectors=sorted(T18_OS_OFFLINE)), 'invalid user deferral scope/reason/selectors'
        assert not set(T18_OS_OFFLINE) & set(manifest['allowedOptInSkips']), 'deferral is not an opt-in skip'
        for selector, shard_id in T18_OS_OFFLINE.items():
            owner = next(row for row in manifest['shards'] if selector in row['expected'])
            assert owner['id'] == shard_id and selector in owner['onlyTesting'], 'wrong deferred selector shard'
    return manifest


def shard_selection(manifest, shard):
    policy = manifest.get('userDeferredTests')
    deferred = sorted(set(shard['expected']) & set(policy['selectors'])) if policy else []
    if deferred:
        assert set(shard['onlyTesting']) == set(shard['expected']), 'deferred shard requires exact selectors'
    return {
        'activeExpected': [case for case in shard['expected'] if case not in deferred],
        'deferredIds': deferred,
        'selectedOnlyTesting': [case for case in shard['onlyTesting'] if case not in deferred],
        'userDeferral': USER_DEFERRAL if deferred else None,
    }


def qualified_status(counts):
    if counts.get('DEFERRED_USER'):
        return 'COMPLETE_WITH_USER_DEFERRALS'
    return 'COMPLETE_WITH_OPT_IN_SKIPS' if counts.get('Skipped') else 'PASS'


FAST_SMOKE = ('iOSMerchandiseControlUITests/LocalAvailabilityRootUITests/'
              'testStableInvalidSupplierPreservesDependentIntentWhileIndependentProductSyncs')


def coverage_scope(shard_id):
    return {'fast': 'FAST_PR_MAIN', 'focused': 'FOCUSED_NOT_FINAL'}.get(shard_id, 'FULL_SHARD')


def selected_shard(manifest, shard_id):
    if shard_id == 'fast':
        unit = selected_shard(manifest, 'unit-target')
        assert unit['onlyTesting'] == ['iOSMerchandiseControlTests']
        assert unit['expected'] and all(case.startswith('iOSMerchandiseControlTests/') for case in unit['expected'])
        assert FAST_SMOKE in {case for row in manifest['shards'] for case in row['expected']}
        assert FAST_SMOKE not in manifest['allowedOptInSkips'] and FAST_SMOKE not in T18_OS_OFFLINE
        return {'id': 'fast', 'expected': unit['expected'] + [FAST_SMOKE],
                'onlyTesting': unit['onlyTesting'] + [FAST_SMOKE]}
    if shard_id != 'focused':
        return next(row for row in manifest['shards'] if row['id'] == shard_id)
    # Explicit hosted diagnostics reuse the same build, discovery and exports.
    # They never stand in for the complete acceptance matrix.
    assert os.environ.get('GITHUB_EVENT_NAME') == 'workflow_dispatch', 'focus requires explicit dispatch'
    assert os.environ.get('TASK144_A_CAMPAIGN') != 'true', 'focus and campaign are exclusive'
    selectors = json.loads(os.environ['TASK146_FOCUSED_TESTS'])
    assert isinstance(selectors, list) and 1 <= len(selectors) <= 16
    assert all(isinstance(case, str) and ID.fullmatch(case) for case in selectors)
    assert len(selectors) == len(set(selectors)), 'duplicate focused selector'
    active = {case for row in manifest['shards'] for case in row['expected']}
    active -= set(T18_OS_OFFLINE) | set(manifest['allowedOptInSkips'])
    assert set(selectors) <= active, 'focus must name active non-skipped frozen selectors'
    return {'id': 'focused', 'expected': selectors, 'onlyTesting': selectors}


def validate_focused(_):
    shard = selected_shard(load_manifest(), 'focused')
    print(json.dumps({'coverageScope': 'FOCUSED_NOT_FINAL', 'selected': shard['expected']}))
    return 0


def current_provenance():
    return {'head': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
            'runId': os.environ['GITHUB_RUN_ID'], 'runAttempt': os.environ['GITHUB_RUN_ATTEMPT'],
            'manifestSHA256': hashlib.sha256(MANIFEST.read_bytes()).hexdigest()}


def enumerated_ids(value):
    # Qualified against the original Xcode flat JSON export; never count disabled tests.
    assert isinstance(value, dict) and set(value) == {'errors', 'values'}
    assert value['errors'] == [] and isinstance(value['values'], list) and value['values']
    found = []
    for plan in value['values']:
        assert isinstance(plan, dict) and set(plan) == {'disabledTests', 'enabledTests', 'testPlan'}
        assert plan['disabledTests'] == [] and isinstance(plan['enabledTests'], list)
        assert plan['testPlan'] == 'iOSMerchandiseControl'
        for case in plan['enabledTests']:
            assert isinstance(case, dict) and set(case) == {'identifier'}
            assert isinstance(case['identifier'], str)
            normalized = case['identifier'].removesuffix('()')
            assert ID.fullmatch(normalized), 'invalid enabled test selector'
            found.append(normalized)
    assert len(found) == len(set(found)), 'duplicate enumerated selector'
    return set(found)


def bounded(argv, log, deadline):
    assert time.monotonic() < deadline, 'export-reservation cutoff reached before dispatch'
    process = None
    try:
        with log.open('wb') as stream:
            process = subprocess.Popen(argv, stdout=stream, stderr=subprocess.STDOUT,
                                       stdin=subprocess.DEVNULL, start_new_session=True)
            return process.wait(timeout=max(0, deadline - time.monotonic()))
    finally:
        if process is not None and process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()


def run(shard_id):
    manifest = load_manifest()
    shard = selected_shard(manifest, shard_id)
    selection = shard_selection(manifest, shard)
    output = Path(os.environ['RUNNER_TEMP']) / 'ios-xctest-shard'
    output.mkdir(exist_ok=False)
    record = dict(current_provenance(), shard=shard_id, status='NOT_RUN',
                  coverageScope=coverage_scope(shard_id),
                  expected=shard['expected'], **selection,
                  cases={case: 'DEFERRED_USER' if case in selection['deferredIds'] else 'NOT_RUN'
                         for case in shard['expected']})
    write(output / 'run.json', record)
    base = ['xcodebuild', '-project', 'iOSMerchandiseControl.xcodeproj',
            '-scheme', 'iOSMerchandiseControl', '-configuration', 'Debug',
            '-destination', 'platform=iOS Simulator,id=' + os.environ['DEVICE_ID'],
            'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-', 'test-without-building']
    reuse_plan = os.environ.get('TASK146_NATIVE_REUSE_PLAN')
    if reuse_plan:
        # The workflow admits only hash-verified Products with identical native
        # source trees/profile/toolchain. No SDK compile is claimed in this run.
        plan = Path(reuse_plan)
        assert plan.is_file() and not plan.is_symlink()
        receipt = json.loads((Path(os.environ['RUNNER_TEMP']) / 'task146-native-product-reuse.json').read_text())
        assert receipt['status'] == 'PASS_IDENTICAL_NATIVE_PRODUCTS' and receipt['plan'] == str(plan)
        assert receipt['consumerHead'] == record['head']
        if receipt['sameWorkflow']:
            assert receipt['isolatedShard'] == shard_id
        else:
            assert shard_id == 'focused'
        base = ['xcodebuild', 'test-without-building', '-xctestrun', str(plan),
                '-destination', 'platform=iOS Simulator,id=' + os.environ['DEVICE_ID']]
        record['nativeProductReuse'] = receipt
    cutoff_seconds = 4200 if shard_id == 'ui-core' else 3600
    cutoff = float((Path(os.environ['RUNNER_TEMP']) / 'ios-ci-start.monotonic').read_text()) + cutoff_seconds
    # Core used 61 minutes including preparation and was killed while finalizing
    # its result bundle. Allow 70 minutes from the recorded CI start for that
    # shard, with a nominal five-minute export/upload reserve in the 75-minute
    # job. Other shards retain 60 minutes from the same recorded start.
    record['xctestCutoffSecondsSinceRecordedCIStart'] = cutoff_seconds
    try:
        enumeration = output / 'enumeration.json'
        enum_argv = base + ['-enumerate-tests', '-test-enumeration-style', 'flat',
                            '-test-enumeration-format', 'json',
                            '-test-enumeration-output-path', str(enumeration)]
        record['enumerationArgv'] = enum_argv
        write(output / 'run.json', record)
        record['enumerationExit'] = bounded(enum_argv, output / 'enumeration.log',
                                             min(cutoff, time.monotonic() + 300))
        assert record['enumerationExit'] == 0
        discovered = enumerated_ids(json.loads(enumeration.read_text()))
        expected_all = {case for row in manifest['shards'] for case in row['expected']}
        record['discovery'] = {'missing': sorted(expected_all - discovered),
                               'unexpected': sorted(discovered - expected_all), 'count': len(discovered)}
        assert discovered == expected_all, 'runtime discovery differs from full coverage manifest'
        argv = base + ['-resultBundlePath', str(Path(os.environ['RUNNER_TEMP']) /
                                               'ios-merchandise-control-tests.xcresult')]
        argv += ['-only-testing:' + selector for selector in selection['selectedOnlyTesting']]
        record['testArgv'] = argv
        record['status'] = 'RUNNING'
        write(output / 'run.json', record)
        cache_selector = 'iOSMerchandiseControlUITests/LocalAvailabilityRootUITests/testIndependentHistoryWorkbookAndCatalogReadWhileAnotherDomainIsHeld'
        if cache_selector in selection['activeExpected']:
            # The ordinary-launch experiment delayed process birth >10s and
            # activate() replaced its PID. Restore the original XCTest launch;
            # the retained UI bundle already contains this unchanged fallback.
            # No broker creates an admission file in this fresh owned runner.
            record['measuredCacheLaunch'] = 'ORIGINAL_XCTEST_LAUNCH_ORIGINAL_T0_5S'
            write(output / 'run.json', record)
        record['xcodeExit'] = bounded(argv, output / 'xcodebuild.log', cutoff)
        record['status'] = 'AWAITING_RESULT_EXPORT'
    except (AssertionError, KeyError, ValueError, OSError, subprocess.TimeoutExpired, InterruptedError) as error:
        record['status'] = 'FAIL'
        record['error'] = type(error).__name__ + ': ' + str(error)
    finally:
        write(output / 'run.json', record)
    return 0 if record.get('xcodeExit') == 0 else 1


def test_cases(value):
    found = []
    skip_reasons = {}
    def visit(node, module=None):
        if isinstance(node, dict):
            if node.get('nodeType') in {'Unit test bundle', 'UI test bundle'}:
                module = node.get('name')
            if node.get('nodeType') == 'Test Case':
                selector = node['nodeIdentifier'].removesuffix('()')
                if not selector.startswith('iOSMerchandiseControl'):
                    selector = str(module) + '/' + selector
                assert ID.fullmatch(selector), 'unknown exported test selector'
                found.append((selector, node['result']))
                if node['result'] == 'Skipped':
                    prefix = 'Test skipped - '
                    # Xcode 27 reports skip reasons as Skip Message; older
                    # result bundles report the same text as Failure Message.
                    reasons = [child['name'][len(prefix):].strip() for child in node.get('children', [])
                               if child.get('nodeType') in {'Failure Message', 'Skip Message'}
                               and child.get('name', '').startswith(prefix)]
                    if len(reasons) == 1 and reasons[0]:
                        skip_reasons[selector] = reasons[0]
            for child in node.values():
                visit(child, module)
        elif isinstance(node, list):
            for child in node:
                visit(child, module)
    visit(value)
    assert len(found) == len(dict(found)), 'duplicate exported test selector'
    return dict(found), skip_reasons


def qualify(shard_id):
    manifest = load_manifest()
    shard = selected_shard(manifest, shard_id)
    expected = shard['expected']
    selection = shard_selection(manifest, shard)
    active = selection['activeExpected']
    output = Path(os.environ['RUNNER_TEMP']) / 'ios-xctest-shard'
    report = dict(current_provenance(), shard=shard_id, status='FAIL', **selection,
                  coverageScope=coverage_scope(shard_id),
                  expectedTotal=len(expected), observedTotal=0, deferredTotal=len(selection['deferredIds']),
                  cases={case: 'DEFERRED_USER' if case in selection['deferredIds'] else 'NOT_RUN'
                         for case in expected}, errors=[], skipReasons={})
    try:
        run_record = json.loads((output / 'run.json').read_text())
        assert {key: run_record[key] for key in current_provenance()} == current_provenance()
        assert run_record['coverageScope'] == coverage_scope(shard_id)
        assert run_record['shard'] == shard_id and run_record['expected'] == expected
        assert all(run_record[key] == value for key, value in selection.items()), 'wrong user deferral record'
        assert 'testArgv' in run_record, 'tests not started; run failure: ' + str(run_record.get('error', 'unknown'))[:2000]
        assert [arg.removeprefix('-only-testing:') for arg in run_record['testArgv']
                if arg.startswith('-only-testing:')] == selection['selectedOnlyTesting'], 'wrong active CI selection'
        discovery_count = sum(len(row['expected']) for row in manifest['shards'])
        assert run_record['discovery'] == {'missing': [], 'unexpected': [], 'count': discovery_count}
        exported = Path(os.environ['RUNNER_TEMP']) / 'ios-xctest-failure-summary'
        provenance = json.loads((exported / 'provenance.json').read_text())
        for name in ['summary.json', 'tests.json']:
            entry = next(item for item in provenance['exports'] if item['stdout'] == name)
            assert entry['complete'] is True, 'incomplete bounded result export'
        summary = json.loads((exported / 'summary.json').read_text())
        observed, report['skipReasons'] = test_cases(json.loads((exported / 'tests.json').read_text()))
        report['unexpected'] = sorted(set(observed) - set(active))
        report['missing'] = sorted(set(active) - set(observed))
        report['observedTotal'] = len(observed)
        for selector in set(active) & set(observed):
            report['cases'][selector] = observed[selector]
        counts = collections.Counter(observed.values())
        report['observedCounts'] = dict(counts)
        report['counts'] = dict(collections.Counter(report['cases'].values()))
        report['xcodeExit'] = run_record.get('xcodeExit')
        report['unexpectedSkips'] = sorted(case for case, result in observed.items()
                                           if result == 'Skipped' and case not in manifest['allowedOptInSkips'])
        assert not report['unexpected'] and not report['missing'], 'missing/unexpected active result cases'
        assert summary['totalTestCount'] == len(active)
        assert summary['passedTests'] == counts['Passed'] and summary['failedTests'] == counts['Failed']
        assert summary['skippedTests'] == counts['Skipped']
        assert set(counts).issubset({'Passed', 'Failed', 'Skipped'}), 'unterminated result case'
        assert not report['unexpectedSkips'], 'unapproved skip'
        assert set(report['skipReasons']) == {case for case in observed if observed[case] == 'Skipped'}, 'missing skip reason'
        assert run_record.get('xcodeExit') == 0 and counts['Failed'] == 0
        report['status'] = qualified_status(report['counts'])
    except (AssertionError, KeyError, ValueError, OSError, StopIteration, TypeError, AttributeError) as error:
        report['errors'].append(type(error).__name__ + ': ' + str(error))
    write(output / 'coverage.json', report)
    return 0 if report['status'] in QUALIFIED_STATUSES else 1


def latest_shard_jobs(path, expected_shards, run_id, max_attempt, head):
    pages = json.loads(path.read_text())
    assert isinstance(pages, list) and pages, 'invalid GitHub job pages'
    job_names = {f'XCTest ({shard})': shard for shard in expected_shards}
    recorded = collections.defaultdict(list)
    for page in pages:
        assert isinstance(page, dict) and isinstance(page.get('jobs'), list), 'invalid GitHub job page'
        for job in page['jobs']:
            assert isinstance(job, dict), 'invalid GitHub job record'
            shard = job_names.get(job.get('name'))
            if shard is not None:
                recorded[shard].append(job)

    latest, errors = {}, []
    for shard in expected_shards:
        try:
            latest[shard] = latest_shard_job(recorded[shard], run_id, max_attempt, head)
        except (AssertionError, KeyError, TypeError, ValueError) as error:
            errors.append(f'{shard}: shard attempt provenance: {type(error).__name__}: {error}')
    return latest, errors


def recorded_execution(job):
    unassigned = (job['conclusion'] == 'cancelled' and job['runner_id'] in (None, 0)
                  and not job['steps'] and job['started_at'] == job['created_at'])
    # GitHub can replace the execution placeholders of an unassigned queue
    # cancellation when presenting the record again in a partial rerun.
    runner_and_start = (None, None) if unassigned else (job['runner_id'], job['started_at'])
    fields = ('head_sha', 'status', 'conclusion', 'completed_at', 'steps')
    return tuple(job[key] for key in fields) + runner_and_start


def latest_shard_job(records, run_id, max_attempt, head):
    assert records, 'missing GitHub shard jobs'
    jobs = {}
    for job in records:
        attempt = job['run_attempt']
        assert str(job['run_id']) == run_id and job['head_sha'] == head, 'foreign GitHub run or head'
        assert type(attempt) is int and 1 <= attempt <= max_attempt, 'invalid job attempt'
        assert attempt not in jobs, 'duplicate GitHub job for one shard attempt'
        assert all(isinstance(job[key], str) for key in ('created_at', 'started_at', 'completed_at')), 'invalid job timestamps'
        assert isinstance(job['steps'], list) and all(isinstance(step, dict) for step in job['steps']), 'invalid job steps'
        assert job['runner_id'] is None or type(job['runner_id']) is int, 'invalid job runner'
        jobs[attempt] = job
    assert max_attempt in jobs, 'missing GitHub shard job for current attempt'
    job = jobs[max_attempt]
    assert job['status'] == 'completed', 'latest GitHub shard job still active'
    if job['completed_at'] < job['created_at']:
        # A copied record can use an older receipt only when it binds to one
        # exact execution. A fresh failed job always owns its attempt.
        originals = [previous for attempt, previous in jobs.items()
                     if attempt < job['run_attempt']
                     and previous['created_at'] <= previous['completed_at']
                     and recorded_execution(previous) == recorded_execution(job)]
        assert len(originals) == 1, 'cannot bind copied GitHub job to its original execution'
        job = originals[0]
    if job['conclusion'] == 'success':
        assert job['runner_id'] > 0, 'successful job has no runner'
        for name in (XCTEST_STEP, 'Account for every selected test'):
            steps = [step for step in job['steps'] if step.get('name') == name]
            assert (len(steps) == 1 and steps[0].get('status') == 'completed'
                    and steps[0].get('conclusion') == 'success'), f'missing successful {name} step'
    return job


def aggregate(directory):
    manifest = load_manifest()
    profile = os.environ.get('IOS_CI_PROFILE', 'extended')
    assert profile in ('fast', 'extended'), 'unknown CI profile'
    shards = [selected_shard(manifest, 'fast')] if profile == 'fast' else manifest['shards']
    expected_shards = {row['id']: set(row['expected']) for row in shards}
    selections = {row['id']: shard_selection(manifest, row) for row in shards}
    reports = {}
    attempts = {}
    errors = []
    run_id = os.environ['GITHUB_RUN_ID']
    max_attempt = int(os.environ['GITHUB_RUN_ATTEMPT'])
    head = os.environ['EXPECTED_HEAD']
    manifest_sha = hashlib.sha256(MANIFEST.read_bytes()).hexdigest()
    required_attempts = {}
    job_conclusions = {}
    if os.environ.get('SHARD_DOWNLOAD_OUTCOME') != 'success':
        errors.append('shard artifact download did not succeed')
    try:
        latest_jobs, job_errors = latest_shard_jobs(
            Path(os.environ['RUNNER_TEMP']) / 'ios-shard-jobs.json', expected_shards, run_id, max_attempt, head)
        errors.extend(job_errors)
        required_attempts = {shard: job['run_attempt'] for shard, job in latest_jobs.items()}
        job_conclusions = {shard: job['conclusion'] for shard, job in latest_jobs.items()}
    except (AssertionError, KeyError, OSError, TypeError, ValueError) as error:
        errors.append('shard attempt provenance: ' + type(error).__name__ + ': ' + str(error))
    for shard, conclusion in job_conclusions.items():
        if conclusion != 'success':
            errors.append(f'{shard}: latest GitHub job concluded {conclusion!r}')
    for shard, attempt in required_attempts.items():
        job = latest_jobs[shard]
        if shard == 'fast':
            for name in ('Build Debug', 'Verify shared contract hashes', 'Check canonical local device helpers',
                         'Account for every selected test', 'Analyze', 'Secret scan', 'Build Release'):
                if [step.get('conclusion') for step in job['steps'] if step.get('name') == name] != ['success']:
                    errors.append('fast: missing successful ' + name)
        executions = [step for step in job['steps'] if step.get('name') == XCTEST_STEP]
        if (not job['runner_id'] or len(executions) != 1 or executions[0].get('status') != 'completed'
                or executions[0].get('conclusion') not in {'success', 'failure', 'cancelled'}):
            continue
        artifact = f'task146-ci-coverage-{shard}-{run_id}-{attempt}'
        path = Path(directory) / artifact / 'coverage.json'
        try:
            report = json.loads(path.read_text())
            assert isinstance(report, dict), 'invalid coverage receipt'
            assert (report.get('shard') == shard and report.get('runAttempt') == str(attempt)
                    and report.get('runId') == run_id and report.get('head') == head
                    and report.get('manifestSHA256') == manifest_sha), 'wrong receipt provenance'
            assert report.get('coverageScope') == coverage_scope(shard), 'wrong receipt profile'
            cases = report.get('cases')
            assert isinstance(cases, dict) and all(isinstance(value, str) for value in cases.values()), 'invalid case map'
            if job['conclusion'] == 'success':
                assert type(report.get('xcodeExit')) is int and report['xcodeExit'] == 0, 'XCTest exit is unverified'
        except (AssertionError, OSError, TypeError, ValueError) as error:
            errors.append(artifact + ': ' + str(error))
            continue
        attempts[shard] = attempt
        reports[shard] = report
    all_cases, skip_reasons = {}, {}
    for shard, expected in expected_shards.items():
        selection = selections[shard]
        deferred = set(selection['deferredIds'])
        all_cases.update({case: 'DEFERRED_USER' if case in deferred else 'NOT_RUN' for case in expected})
        report = reports.get(shard)
        if not report:
            errors.append(shard + ': missing exact latest job report')
            continue
        cases = report['cases']
        errors_before = len(errors)
        allowed_statuses = {'Passed', 'Skipped', 'Failed', 'NOT_RUN', 'DEFERRED_USER'}
        if set(cases) != expected or set(cases.values()) - allowed_statuses:
            errors.append(shard + ': invalid coverage case identities or statuses')
        if any(report.get(key) != value for key, value in selection.items()):
            errors.append(shard + ': wrong user deferral scope/reason/selection')
        if {case for case, result in cases.items() if result == 'DEFERRED_USER'} != deferred:
            errors.append(shard + ': wrong deferred case identities')
        if any(result == 'Skipped' and case not in manifest['allowedOptInSkips'] for case, result in cases.items()):
            errors.append(shard + ': unapproved skip')
        local_reasons = report.get('skipReasons')
        skipped = {case for case, result in cases.items() if result == 'Skipped'}
        if (not isinstance(local_reasons, dict) or set(local_reasons) != skipped
                or not all(isinstance(reason, str) and reason.strip() for reason in local_reasons.values())):
            errors.append(shard + ': missing or invalid skip reasons')
        case_counts = collections.Counter(cases.values())
        observed_counts = collections.Counter(cases[case] for case in selection['activeExpected']
                                             if case in cases and cases[case] != 'NOT_RUN')
        if report.get('counts') != dict(case_counts) or report.get('observedCounts') != dict(observed_counts):
            errors.append(shard + ': inconsistent result counts')
        if (report.get('expectedTotal') != len(expected)
                or report.get('observedTotal') != sum(observed_counts.values())
                or report.get('deferredTotal') != len(deferred)):
            errors.append(shard + ': inconsistent observed/deferred totals')
        if len(errors) == errors_before:
            all_cases.update(cases)
            skip_reasons.update(local_reasons)
        if report.get('status') not in QUALIFIED_STATUSES:
            errors.append(shard + ': FAIL/NOT_RUN/incomplete')
        elif report.get('status') != qualified_status(case_counts):
            errors.append(shard + ': status does not preserve deferral/skip result')
        if report.get('errors') != []:
            errors.append(shard + ': qualification errors')
    counts = dict(collections.Counter(all_cases.values()))
    if os.environ['MATRIX_RESULT'] != 'success':
        errors.append('matrix job result: ' + os.environ['MATRIX_RESULT'])
    if set(counts) - {'Passed', 'Skipped', 'DEFERRED_USER'}:
        errors.append('FAIL/NOT_RUN/unknown case result')
    status = 'FAIL' if errors else qualified_status(counts)
    result = {'status': status, 'head': head, 'counts': counts, 'profile': profile,
              'manifestTotal': sum(len(row['expected']) for row in manifest['shards']),
              'outsideProfile': sum(len(row['expected']) for row in manifest['shards']) - len(all_cases),
              'errors': errors, 'cases': all_cases, 'skipReasons': skip_reasons,
              'shardAttempts': attempts, 'requiredShardAttempts': required_attempts,
              'latestShardJobConclusions': job_conclusions,
              'expectedTotal': len(all_cases),
              'observedTotal': sum(value != 'DEFERRED_USER' and value != 'NOT_RUN' for value in all_cases.values()),
              'deferredTotal': counts.get('DEFERRED_USER', 0),
              'deferredIds': sorted(case for case, value in all_cases.items() if value == 'DEFERRED_USER'),
              'userDeferral': manifest.get('userDeferredTests') if profile == 'extended' else None,
              'acceptanceLimit': 'Opt-in skips remain Skipped; DEFERRED_USER cases are not run or Passed. '
                                 'CI does not qualify deferred real iOS OS-offline or authenticated/native B6 acceptance.'}
    write(Path(directory) / 'aggregate.json', result)
    print(json.dumps({key: value for key, value in result.items() if key != 'cases'}))
    return 1 if errors else 0


if __name__ == '__main__':
    def interrupted(_signal, _frame):
        raise InterruptedError('runner cancellation; unobserved cases remain NOT_RUN')
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    sys.exit({'run': run, 'qualify': qualify, 'aggregate': aggregate,
              'validate-focused': validate_focused}[sys.argv[1]](sys.argv[2]))
