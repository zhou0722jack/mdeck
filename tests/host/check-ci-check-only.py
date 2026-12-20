#!/usr/bin/env python3
"""Require explicit manual authorization before any IPA/runtime build job can run."""
from pathlib import Path
import json
import os
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
workflow = (root / '.github/workflows/build.yml').read_text()
assert re.search(r'workflow_dispatch:\s+inputs:\s+build_ipa:.*?type: boolean\s+required: false\s+default: false', workflow, re.S)
assert re.search(
    r"runner:\s+description: [^\n]+\n\s+type: choice\s+required: false\s+default: 'xcode-27'\s+options:\s+- xcode-27\s+- macos-26",
    workflow,
    re.S,
)
assert "build: ${{ github.event_name == 'workflow_dispatch' && inputs.build_ipa && 'true' || 'false' }}" in workflow
assert "inputs.build_ipa && 'build' || 'check'" in workflow, 'check runs must not cancel an explicitly requested build'
assert "${{ inputs.runner || 'xcode-27' }}" in workflow.split('concurrency:\n', 1)[1].split('\n\n', 1)[0]
assert "inputs.verify_components && !inputs.build_ipa && 'verify' || 'normal'" in workflow
parts = re.split(r'^  ([a-z0-9_-]+):\n', workflow.split('jobs:\n', 1)[1], flags=re.M)
jobs = dict(zip(parts[1::2], parts[2::2]))
assert set(jobs) == {'plan', 'checks', 'reuse', 'llvm', 'fex', 'i386', 'runtime', 'app'}
for name, job in jobs.items():
    runs_on = re.search(r'^    runs-on: (.+)$', job, re.M)
    assert runs_on and runs_on[1] == "${{ inputs.runner || 'xcode-27' }}", (name, runs_on and runs_on[1])
    if name in {'plan', 'checks'}:
        assert 'tools/build-ipa.sh' not in job and 'cmake --build' not in job
        continue
    gate = re.search(r'^    if: (.+)$', job, re.M)
    expected = "build" if name == "reuse" else "compile"
    assert gate and f"needs.plan.outputs.{expected} == 'true' &&" in gate[1], name
assert "compile: ${{ github.event_name == 'workflow_dispatch' && (inputs.build_ipa || inputs.verify_components) && 'true' || 'false' }}" in workflow
assert 'verify_components:' in workflow and 'default: false' in workflow.split('verify_components:', 1)[1].split('rerun_checks:', 1)[0]
assert """- name: Build IPA
        if: needs.plan.outputs.build == 'true'
        id: package""" in jobs['app']
assert """- uses: actions/upload-artifact@v4
        if: needs.plan.outputs.build == 'true'
        with:
          name: Madeira-ipa""" in jobs['app']
assert 'MADEIRA_VERIFY_ONLY: "1"' in jobs['app'] and 'test ! -e dist/Madeira.ipa' in jobs['app']
package = (root / 'tools/build/package-ipa.sh').read_text()
assert package.index('runtime-components.py" bundle') < package.index('MADEIRA_VERIFY_ONLY') < package.index('exit 0') < package.index('/usr/bin/zip')

for event in ['push', 'pull_request', 'workflow_dispatch']:
    for enabled in [False, True]:
        authorized = event == 'workflow_dispatch' and enabled
        if event != 'workflow_dispatch' or not enabled:
            assert not authorized

# LLVM overlaps checks. Neither IPA delivery path can bypass a failed group.
assert 'tests/host/' not in jobs['plan'] and 'submodule update' not in jobs['plan']
assert 'needs: plan' in jobs['checks']
assert 'group: [frontend, runtime, build]' in jobs['checks']
assert "verify_voile:" in workflow and 'default: false' in workflow.split('verify_voile:', 1)[1].split('rerun_checks:', 1)[0]
assert "if: github.event_name == 'workflow_dispatch' && inputs.verify_voile && matrix.group == 'runtime'" in jobs['checks']
assert 'python3 tests/host/check-linux-runtime.py "$archive"' in jobs['checks']
assert 'MADEIRA_TEST_IPA' not in workflow and 'MADEIRA_OBELISK_PAYLOAD' not in workflow
assert 'fail-fast: false' in jobs['checks']
for name in ['app', 'reuse']:
    needs = re.search(r'^    needs: \[([^\]]+)\]', jobs[name], re.M)
    assert needs and 'checks' in [item.strip() for item in needs[1].split(',')], name
    assert 'always()' not in re.search(r'^    if: (.+)$', jobs[name], re.M)[1]
# Standard GitHub Free macOS concurrency is five. Check the actual
# dependency graph and both matrix widths, not just the individual caps.
from itertools import combinations
width = {job: 1 for job in jobs}
for name, parallel in [('checks', 3), ('runtime', 4)]:
    strategy = jobs[name].split('    strategy:\n', 1)[1].split('      matrix:', 1)[0]
    width[name] = int(re.search(r'^      max-parallel: (\d+)$', strategy, re.M)[1])
    assert width[name] == parallel
assert 'needs: plan' in jobs['llvm'] and 'needs: plan' in jobs['fex']
assert 'needs: [plan, llvm]' in jobs['i386']
assert 'needs: [plan, checks, llvm, fex]' in jobs['runtime']
def dependencies(name):
    line = re.search(r'^    needs: (.+)$', jobs[name], re.M)
    direct = set(re.findall(r'[a-z0-9_-]+', line[1])) if line else set()
    return direct.union(*(dependencies(dep) for dep in direct))
deps = {name: dependencies(name) for name in jobs}
for branch in ['reuse','build']:
    active = ['plan','checks','reuse'] if branch == 'reuse' else [n for n in jobs if n != 'reuse']
    peak = max(sum(width[n] for n in group)
               for size in range(1, len(active)+1) for group in combinations(active, size)
               if all(deps[n].isdisjoint(group) for n in group))
    assert peak <= 5, (branch, peak)
    print('PASS macOS concurrency', branch, peak)
checks = jobs['checks']
assert 'HEAD^{tree}' in checks and 'steps.sdk.outputs.ipa' in checks
assert 'sw_vers; xcrun swiftc --version; python3 --version' in checks
assert 'restore-keys:' not in checks and 'if: ${{ !inputs.rerun_checks }}' in checks
assert "run: python3 tools/build/ci-checks.py '${{ matrix.group }}' --verify" in checks
assert checks.index('name: Run check group') < checks.index('name: Retain successful check receipt')
groups = json.loads((root / 'tools/build/ci-check-groups.json').read_text())
assert set(groups) == {'frontend', 'runtime', 'build'}
names = [name for group in groups.values() for name in group]
assert len(names) == len(set(names)) == 90
assert {"check-config-catalog.py", "check-obelisk.py", "check-linux-session.py", "check-port-business.py",
        "check-port-policies.py", "check-ini-editor.py", "check-game-setup-share.py"} <= set(groups["frontend"])
assert 'check-d3d12-fences.py' in groups['runtime']
assert 'check-dock-contract.py' in groups['frontend']
assert 'git submodule update --init --depth 1 madeira-dock' in checks
assert {'check-graphics-216.py', 'check-ios-app-sources.py'} <= set(groups['build'])
assert "check-fex-bridge.py" in groups["runtime"]
# check-cs2-graphics.py archives the pinned DXMT tree before applying patches.
runtime_fetch = checks.split("matrix.group == 'runtime'", 1)[1].split('      - ', 1)[0]
assert re.search(r'git submodule update .*\bdxmt\b', runtime_fetch)
assert checks.index('git submodule update --init --depth 1 wine FEX dxmt') < checks.index('python3 tests/host/check-dircache.py')
for name in names:
    assert (root / 'tests/host' / name).is_file(), name

# The runner must never create/reuse a pass receipt after any check fails.
with tempfile.TemporaryDirectory(prefix='mdeck-check-groups-') as tmp:
    repo = Path(tmp)
    (repo / 'tools/build').mkdir(parents=True)
    (repo / 'tests/host').mkdir(parents=True)
    runner = repo / 'tools/build/ci-checks.py'
    runner.write_text((root / 'tools/build/ci-checks.py').read_text())
    manifest = repo / 'tools/build/ci-check-groups.json'
    manifest.write_text(json.dumps({'fixture': ['first.py', 'second.py']}))
    (repo / 'tests/host/first.py').write_text('print("first passed")\n')
    second = repo / 'tests/host/second.py'
    second.write_text('print("second passed")\n')
    subprocess.run(['git', 'init', '-q', str(repo)], check=True)
    subprocess.run(['git', '-C', str(repo), 'add', '.'], check=True)
    subprocess.run(['git', '-C', str(repo), '-c', 'user.name=CI fixture',
                    '-c', 'user.email=ci@example.invalid', 'commit', '-qm', 'fixture'], check=True)
    env = dict(os.environ, GITHUB_ACTIONS='true', GITHUB_STEP_SUMMARY=str(repo / 'summary'))
    command = [sys.executable, str(runner), 'fixture']
    def run(extra=()):
        return subprocess.run(command + list(extra), cwd=repo, env=env, capture_output=True, text=True)
    receipt = repo / '.ci-checks/fixture.json'
    assert run().returncode == 0 and receipt.exists()
    assert run(['--verify']).returncode == 0
    saved = json.loads(receipt.read_text());saved['tree'] = 'wrong'
    receipt.write_text(json.dumps(saved))
    assert run(['--verify']).returncode != 0
    assert run().returncode == 0
    saved = json.loads(receipt.read_text());saved['checks'].pop()
    receipt.write_text(json.dumps(saved))
    assert run(['--verify']).returncode != 0
    first = repo / 'tests/host/first.py'
    first.write_text('raise SystemExit(41)\n')
    failed = run()
    assert failed.returncode != 0 and 'second passed' in failed.stdout and not receipt.exists()
    first.write_text('print("first passed")\n')
    second.write_text('raise SystemExit(42)\n')
    assert run().returncode != 0 and not receipt.exists()
    assert run(['--verify']).returncode != 0
print('PASS: explicit build authorization, parallel check gates, exact pass receipts and fail-closed check runner')
