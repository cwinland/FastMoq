const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');
const { after, before, test } = require('node:test');

const workflow = fs.readFileSync(path.join(__dirname, '..', 'workflows', 'publish_FastMoq.yml'), 'utf8');
const scriptBlock = workflow.match(/          script: \|\r?\n((?: {12}[^\r\n]*(?:\r?\n|$))+)/);
assert.ok(scriptBlock, 'The release CI gate script must exist');
const script = scriptBlock[1].replace(/^ {12}/gm, '');
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const gate = new AsyncFunction('github', 'context', 'core', 'process', 'Date', 'setTimeout', script);
const sha = 'a'.repeat(40);
const verificationBlock = workflow.match(/id: verify_tag\r?\n[\s\S]*?        run: \|\r?\n((?: {10}[^\r\n]*(?:\r?\n|$))+)/);
assert.ok(verificationBlock, 'The release tag verification script must exist');
const verificationScript = verificationBlock[1].replace(/^ {10}/gm, '');
const bash = process.platform === 'win32'
  ? path.resolve(execFileSync('git', ['--exec-path'], { encoding: 'utf8' }).trim(), '..', '..', '..', 'bin', 'bash.exe')
  : 'bash';
let fixtureRoot;
let fixtureRepository;
let fixtureEnvironment;
let taggedCommit;

function git(...args) {
  return execFileSync('git', args, {
    cwd: fixtureRepository, env: fixtureEnvironment, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe']
  }).trim();
}

before(() => {
  fixtureRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'fastmoq-release-tag-'));
  fixtureRepository = path.join(fixtureRoot, 'repository');
  fs.mkdirSync(fixtureRepository);
  fixtureEnvironment = {
    ...process.env,
    GIT_CONFIG_NOSYSTEM: '1',
    GIT_CONFIG_GLOBAL: path.join(fixtureRoot, 'empty-gitconfig'),
    GIT_TERMINAL_PROMPT: '0'
  };
  const remote = path.join(fixtureRoot, 'remote.git');
  git('init', '--bare', '--initial-branch=master', remote);
  git('init', '--initial-branch=master');
  git('config', 'user.name', 'Release workflow tests');
  git('config', 'user.email', 'release-tests@users.noreply.github.com');
  git('remote', 'add', 'origin', remote);
  fs.writeFileSync(path.join(fixtureRepository, 'source.txt'), 'tagged source');
  git('add', 'source.txt');
  git('commit', '-m', 'Tagged source');
  taggedCommit = git('rev-parse', 'HEAD');
  git('tag', '4.5.1');
  git('tag', '-a', 'v4.5.2', '-m', 'Annotated release');
  fs.writeFileSync(path.join(fixtureRepository, 'source.txt'), 'newer master source');
  git('commit', '-am', 'Newer master source');
  git('branch', '4.4.4');
  git('checkout', '-b', 'unmerged');
  fs.writeFileSync(path.join(fixtureRepository, 'source.txt'), 'unmerged source');
  git('commit', '-am', 'Unmerged source');
  git('tag', '9.9.9');
  git('checkout', 'master');
  git('push', 'origin', 'master', '--tags');
});

after(() => {
  if (fixtureRoot) {
    fs.rmSync(fixtureRoot, { recursive: true, force: true });
  }
});

function verifyTag(environment) {
  const output = path.join(fixtureRepository, 'release-output.txt');
  fs.writeFileSync(output, '');
  const result = spawnSync(bash, ['--noprofile', '--norc', '-c', verificationScript], {
    cwd: fixtureRepository,
    env: { ...fixtureEnvironment, GITHUB_OUTPUT: 'release-output.txt', ...environment },
    encoding: 'utf8'
  });
  assert.ifError(result.error);
  return { ...result, output: fs.readFileSync(output, 'utf8') };
}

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

test('manual dispatch resolves the existing tag rather than newer master source', () => {
  const result = verifyTag({
    GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REF: 'refs/heads/master', RELEASE_TAG: '4.5.1'
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.output, `version=4.5.1\ncommit=${taggedCommit}\n`);
  assert.notEqual(taggedCommit, git('rev-parse', 'HEAD'));
  assert.equal(git('rev-parse', 'refs/tags/4.5.1'), taggedCommit);
});

test('release events still resolve annotated v-prefixed tags to their commit', () => {
  const result = verifyTag({
    GITHUB_EVENT_NAME: 'release', GITHUB_REF: 'refs/tags/v4.5.2', RELEASE_TAG: ''
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.output, `version=4.5.2\ncommit=${taggedCommit}\n`);
});

test('blocks missing tags, branch-only names, unmerged tags, and invalid input', () => {
  for (const tag of ['4.0.0', '4.4.4', '9.9.9', '', '4.5.1; echo injected']) {
    const result = verifyTag({
      GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REF: 'refs/heads/master', RELEASE_TAG: tag
    });
    assert.notEqual(result.status, 0, `Unexpectedly accepted ${tag}`);
    assert.equal(result.output, '');
    assert.notEqual(result.stderr, '');
  }
});

test('blocks manual dispatch from a tag or a non-master branch', () => {
  for (const ref of ['refs/tags/4.5.1', 'refs/heads/unmerged']) {
    const result = verifyTag({
      GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REF: ref, RELEASE_TAG: '4.5.1'
    });
    assert.notEqual(result.status, 0);
    assert.equal(result.output, '');
  }
});
