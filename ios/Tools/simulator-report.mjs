import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, lstatSync, readFileSync, readdirSync, realpathSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const requiredCases = [
  'testRussianInvitationLifecycleOnFreshSimulator',
  'testRussianSetupCancelAndPersistenceOnFreshSimulator',
  'testRussianInvitationPreviewOnFreshSimulator',
  'testRussianKeyComparisonOnFreshSimulator',
  'testRussianLocalRequestOnFreshSimulator',
  'testRussianIncomingRequestOnFreshSimulator',
];

export function checkLog(method, log) {
  // XCTest repeats totals at class, bundle and suite level. Each must agree.
  const totals = [...log.matchAll(/Executed (\d+) tests?, with (\d+) failures?/g)];
  const starts = [...log.matchAll(/^Test Case '([^']+)' started\./gm)];
  const passes = [...log.matchAll(/^Test Case '([^']+)' passed \(([\d.]+) seconds?\)\./gm)];
  const expected = '-[MeshGramUITests.FriendshipUITests ' + method + ']';
  const passed = starts.length === 1 && starts[0][1] === expected
    && passes.length === 1 && passes[0][1] === expected && starts[0].index < passes[0].index
    && totals.length > 0 && totals.every(([, count, failures]) => count === '1' && failures === '0');
  return {
    executed: totals.length ? Math.max(...totals.map(row => Number(row[1]))) : 0,
    failures: totals.length ? Math.max(...totals.map(row => Number(row[2]))) : null,
    seconds: passed ? Number(passes[0][2]) : null,
    passed,
  };
}

function collectScreenshots(dir, output, method, images) {
  if (!existsSync(dir)) return;
  assert.ok(lstatSync(dir).isDirectory());
  for (const name of readdirSync(dir).sort()) {
    const source = join(dir, name);
    const stat = lstatSync(source);
    assert.ok(!stat.isSymbolicLink());
    if (stat.isDirectory()) {
      collectScreenshots(source, output, method, images);
    } else if (name.endsWith('.png')) {
      assert.ok(stat.isFile() && stat.size <= 12 * 1024 ** 2 && images.length < 2 * requiredCases.length);
      const data = readFileSync(source);
      assert.ok(data.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex')));
      const target = 'friendship-ui-' + String(images.length + 1).padStart(2, '0') + '.png';
      writeFileSync(join(output, target), data, { flag: 'wx' });
      images.push({ name: target, method, bytes: data.length, sha256: createHash('sha256').update(data).digest('hex') });
    }
  }
}

export function buildReport(work, commit) {
  assert.match(commit, /^[a-f0-9]{40}$/);
  const output = join(work, 'artifacts');
  const screenshots = [];
  const cases = requiredCases.map(method => {
    const dir = join(work, method);
    const status = readFileSync(join(dir, 'status.txt'), 'utf8').trim();
    assert.match(status, /^\d+ \d+$/);
    const [exitCode, exportExitCode] = status.split(' ').map(Number);
    const result = checkLog(method, readFileSync(join(dir, 'ui-test.log'), 'utf8'));
    const before = screenshots.length;
    collectScreenshots(join(dir, 'raw-attachments'), output, method, screenshots);
    return { method, exitCode, exportExitCode, ...result, screenshotCount: screenshots.length - before };
  });
  const casePassed = cases.every(c => c.passed);
  return {
    ...JSON.parse(readFileSync(join(work, 'selection.json'), 'utf8')),
    commit, cases, screenshots, casePassed,
    exitCode: Math.max(...cases.map(c => c.exitCode)),
    exportExitCode: Math.max(...cases.map(c => c.exportExitCode)),
    uiTestCases: cases.reduce((total, c) => total + c.executed, 0),
    uiFailures: cases.some(c => c.failures === null) ? null : cases.reduce((total, c) => total + c.failures, 0),
    passed: casePassed && cases.every(c => c.exitCode === 0 && c.exportExitCode === 0 && c.screenshotCount === 2),
    ownerDevicesUsed: false, ownerCredentialsUsed: false, fullResultUploaded: false,
  };
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const work = process.env.MESHGRAM_UI_WORK;
  const report = buildReport(work, process.env.GITHUB_SHA);
  writeFileSync(join(work, 'artifacts', 'ui-summary.json'), JSON.stringify(report, null, 2), { flag: 'wx' });
  assert.ok(report.passed, 'Не прошли все обязательные проверки интерфейса или выгрузка снимков');
}
