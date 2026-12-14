const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');

const workflow = fs.readFileSync(path.join(__dirname, '..', 'workflows', 'publish_FastMoq.yml'), 'utf8');
const scriptBlock = workflow.match(/          script: \|\r?\n((?: {12}[^\r\n]*(?:\r?\n|$))+)/);
assert.ok(scriptBlock, 'The release CI gate script must exist');
const script = scriptBlock[1].replace(/^ {12}/gm, '');
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const gate = new AsyncFunction('github', 'context', 'core', 'process', 'Date', 'setTimeout', script);
const sha = 'a'.repeat(40);

function run(overrides = {}) {
  return {
    head_sha: sha,
    head_branch: 'master',
    event: 'push',
    run_number: 1,
    run_attempt: 1,
    status: 'completed',
    conclusion: 'success',
    html_url: 'https://github.com/cwinland/FastMoq/actions/runs/1',
    ...overrides
  };
}

async function execute(responses) {
  let requests = 0;
  let elapsed = 0;
  const github = {
    rest: {
      actions: {
        async listWorkflowRuns(parameters) {
          assert.deepEqual(parameters, {
            owner: 'cwinland', repo: 'FastMoq', workflow_id: 'ci_master.yml',
            branch: 'master', event: 'push', head_sha: sha, per_page: 100
          });
          const response = responses[Math.min(requests++, responses.length - 1)];
          if (response instanceof Error) {
            throw response;
          }
          return { data: { workflow_runs: response } };
        }
      }
    }
  };
  await gate(
    github, { repo: { owner: 'cwinland', repo: 'FastMoq' } }, { info() {} },
    { env: { RELEASE_COMMIT: sha } }, { now: () => elapsed },
    (resolve, milliseconds) => { elapsed += milliseconds; resolve(); }
  );
  return requests;
}

test('reuses successful CI without waiting', async () => {
  assert.equal(await execute([[run()]]), 1);
});

test('waits for in-progress CI and queued CI to succeed', async () => {
  assert.equal(await execute([
    [run({ status: 'queued', conclusion: null })],
    [run({ status: 'in_progress', conclusion: null })],
    [run()]
  ]), 3);
});

test('does not reuse an older success while a newer run is pending', async () => {
  assert.equal(await execute([
    [run(), run({ run_number: 2, status: 'in_progress', conclusion: null })],
    [run(), run({ run_number: 2 })]
  ]), 2);
});

test('uses the latest attempt when responses contain multiple attempts', async () => {
  assert.equal(await execute([[
    run({ conclusion: 'failure' }), run({ run_attempt: 2 })
  ]]), 1);
});

for (const conclusion of ['failure', 'cancelled', 'skipped', 'timed_out', 'neutral', 'action_required']) {
  test(`blocks CI concluded ${conclusion}`, async () => {
    await assert.rejects(execute([[run({ conclusion })]]), /Publishing is blocked/);
  });
}

test('blocks missing CI and CI for another commit, branch, or event', async () => {
  for (const runs of [
    [], [run({ head_sha: 'b'.repeat(40) })],
    [run({ head_branch: 'other' })], [run({ event: 'pull_request' })]
  ]) {
    await assert.rejects(execute([runs]), /No CI \(master\) run exists/);
  }
});

test('blocks a pending run after 30 minutes', async () => {
  await assert.rejects(
    execute([[run({ status: 'in_progress', conclusion: null })]]),
    /Timed out waiting 30 minutes/
  );
});

test('surfaces API errors instead of treating them as successful CI', async () => {
  const error = new Error('GitHub API unavailable');
  await assert.rejects(execute([error]), error);
});
