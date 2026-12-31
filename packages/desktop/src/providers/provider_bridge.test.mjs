import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs, { readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, posix } from 'node:path';
import vm from 'node:vm';
import test from 'node:test';

// Exercise the bridge with an in-memory SDK, without stdin or a live provider.
// Run with `node --test`: under Bun's node:vm a stand-in set on the context does
// not replace the bridge's own function, so the chat key tests fail there.
const source = readFileSync(new URL('./provider_bridge.ts', import.meta.url), 'utf8')
  .replace(/^import .*;\n/gm, '')
  .replace(/main\(\)\.catch\([\s\S]*$/, '');
function bridge() {
  const events = [];
  // An empty disk: a test that needs files brings its own.
  const missing = () => { throw new Error('ENOENT'); };
  const disk = { basename: posix.basename, dirname: posix.dirname, join: posix.join, resolvePath: posix.resolve, homedir: () => '/home/u', existsSync: () => false, realpathSync: path => path, statSync: missing, readdirSync: missing };
  const context = vm.createContext({ ...disk, createHash, setTimeout, execFile: (_file, _args, _options, done) => done(null, context.processTable?.() ?? ''), process: { pid: 1, env: {}, cwd: () => '/work', stdout: { write: line => events.push(JSON.parse(line)) } } });
  vm.runInContext(source, context);
  return { context, events };
}
const tool = (name, input, id = 'agent') => ({ type: 'assistant', message: { content: [{ type: 'tool_use', name, input, id }] } });
const result = (is_error = false) => ({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'agent', content: 'agent launch result', is_error }] } });
const turn = { type: 'result', result: 'reply' };

for (const status of ['completed', 'failed', 'stopped']) {
  test(`background agent stays alive until ${status} notification and final reply`, { timeout: 2000 }, async () => {
    const { context, events } = bridge();
    const sdk = { async *query({ prompt }) {
      const input = prompt[Symbol.asyncIterator]();
      await input.next();
      let closed = false;
      const end = input.next().then(value => { closed = value.done; });
      yield tool('Agent', { description: 'Build previews', run_in_background: true });
      yield { type: 'system', subtype: 'task_started', task_id: 'task', tool_use_id: 'agent' };
      yield result();
      yield turn;
      await new Promise(setImmediate);
      assert.equal(closed, false, 'initial reply must not close SDK input');
      assert.equal(events.filter(e => e.kind === 'subagent' && e.status !== 'in_progress').length, 0);
      // Some SDK notifications omit tool_use_id.
      yield { type: 'system', subtype: 'task_notification', task_id: 'task', status, summary: 'Agent finished' };
      yield turn;
      await end;
      assert.equal(closed, true);
    } };
    await context.handleClaudeSendPrompt(sdk, { prompt: 'test' });
    assert.equal(events.find(e => e.kind === 'subagent' && e.status !== 'in_progress').status, status === 'completed' ? 'completed' : 'failed');
  });
}

for (const launch of ['structured', 'text']) {
  test(`default-backgrounded agent keeps input open and accepts steering (${launch} launch result)`, { timeout: 2000 }, async () => {
    const { context, events } = bridge();
    await context.handleClaudeSendPrompt({ async *query({ prompt }) {
      const input = prompt[Symbol.asyncIterator]();
      await input.next();
      // Claude Code backgrounds agents without an explicit run_in_background.
      yield tool('Agent', { description: 'Zero-copy frames' });
      yield {
        type: 'user',
        message: { content: [{ type: 'tool_result', tool_use_id: 'agent', content: launch === 'text' ? 'Async agent launched successfully.\nagentId: a1' : 'ok' }] },
        ...(launch === 'structured' ? { tool_use_result: { status: 'async_launched', agentId: 'a1' } } : {}),
      };
      yield turn;
      await new Promise(setImmediate);
      assert.equal(events.filter(e => e.kind === 'subagent' && e.status !== 'in_progress').length, 0, 'launch ack is not completion');
      context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 7, prompt: 'still going?' }));
      assert.equal(events.find(e => e.type === 'steer_response')?.accepted, true);
      await input.next();
      yield { type: 'system', subtype: 'task_notification', tool_use_id: 'agent', status: 'completed', summary: 'done' };
      yield turn;
      assert.equal((await input.next()).done, true);
    } }, { prompt: 'test' });
    assert.equal(events.find(e => e.kind === 'subagent' && e.status !== 'in_progress').status, 'completed');
  });
}

for (const background of [false, true]) {
  test(`agent launch failure closes input (background=${background})`, { timeout: 2000 }, async () => {
    const { context } = bridge();
    await context.handleClaudeSendPrompt({ async *query({ prompt }) {
      const input = prompt[Symbol.asyncIterator]();
      await input.next();
      yield tool('Agent', { run_in_background: background });
      yield result(true);
      yield turn;
      assert.equal((await input.next()).done, true);
    } }, { prompt: 'test' });
  });
}

test('SDK background membership keeps automatically backgrounded work alive', { timeout: 2000 }, async () => {
  const { context } = bridge();
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    let closed = false;
    const end = input.next().then(value => { closed = value.done; });
    yield { type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'auto' }] };
    yield turn;
    await new Promise(setImmediate);
    assert.equal(closed, false);
    yield { type: 'system', subtype: 'background_tasks_changed', tasks: [] };
    yield turn;
    await end;
    assert.equal(closed, true);
  } }, { prompt: 'test' });
});

test('one finished agent does not close input while another is running', { timeout: 2000 }, async () => {
  const { context } = bridge();
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    let closed = false;
    const end = input.next().then(value => { closed = value.done; });
    yield tool('Agent', { run_in_background: true }, 'first');
    yield tool('Task', { run_in_background: true }, 'second');
    yield turn;
    yield { type: 'system', subtype: 'task_notification', tool_use_id: 'first', status: 'completed' };
    yield turn;
    await new Promise(setImmediate);
    assert.equal(closed, false);
    yield { type: 'system', subtype: 'task_notification', tool_use_id: 'second', status: 'completed' };
    yield turn;
    await end;
    assert.equal(closed, true);
  } }, { prompt: 'test' });
});

const state = value => ({ type: 'system', subtype: 'session_state_changed', state: value });

test('a result before idle keeps input open so steering still reaches Claude', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    yield state('running');
    yield turn;
    // Claude Code keeps working after this result until it reports idle.
    await new Promise(setImmediate);
    context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 1, prompt: 'change course' }));
    assert.equal(events.find(e => e.request_id === 1)?.accepted, true);
    assert.equal((await input.next()).value.message.content[0].text, 'change course');
    yield turn;
    yield state('idle');
    assert.equal((await input.next()).done, true);
  } }, { prompt: 'test' });
});

test('a steer between the result and idle keeps input open for its reply', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    yield state('running');
    yield turn;
    context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 2, prompt: 'one more thing' }));
    assert.equal(events.find(e => e.request_id === 2)?.accepted, true);
    // This idle predates the steer, so it must not end the input.
    yield state('idle');
    assert.equal((await input.next()).value.message.content[0].text, 'one more thing');
    yield state('running');
    yield turn;
    yield state('idle');
    assert.equal((await input.next()).done, true);
  } }, { prompt: 'test' });
});

test('a steer backgrounds blocking tools and arrives as its own turn', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  let backgroundCalls = 0;
  const run = (async function* ({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    yield state('running');
    // A foreground wait loop is running; the steer must not queue behind it.
    context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 3, prompt: 'stop and answer me' }));
    assert.equal(events.find(e => e.request_id === 3)?.accepted, true);
    assert.equal(backgroundCalls, 1);
    const steer = (await input.next()).value;
    assert.equal(steer.priority, 'now');
    assert.equal(steer.message.content[0].text, 'stop and answer me');
    yield turn;
    yield state('idle');
    assert.equal((await input.next()).done, true);
  });
  await context.handleClaudeSendPrompt({ query(args) {
    const generator = run(args);
    generator.backgroundTasks = async () => { backgroundCalls += 1; return true; };
    return generator;
  } }, { prompt: 'test' });
});

test('a steer is still accepted when backgrounding fails', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  const run = (async function* ({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    yield state('running');
    context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 4, prompt: 'hello?' }));
    assert.equal(events.find(e => e.request_id === 4)?.accepted, true);
    assert.equal((await input.next()).value.message.content[0].text, 'hello?');
    yield turn;
    yield state('idle');
    assert.equal((await input.next()).done, true);
  });
  await context.handleClaudeSendPrompt({ query(args) {
    const generator = run(args);
    generator.backgroundTasks = async () => { throw new Error('background tasks disabled'); };
    return generator;
  } }, { prompt: 'test' });
});

test('a turn cut by back-to-back steers is not a failure', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  const preempted = { type: 'result', subtype: 'error_during_execution', is_error: true, errors: ['[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=null'] };
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    yield state('running');
    context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 5, prompt: 'child A finished' }));
    context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 6, prompt: 'child B finished' }));
    yield { type: 'result', subtype: 'success', result: '' };
    yield preempted;
    yield { type: 'result', subtype: 'success', result: 'both children are done' };
    yield state('idle');
  } }, { prompt: 'test' });
  assert.equal(events.at(-1).type, 'result');
  assert.equal(events.at(-1).reply_text, 'both children are done');
});

test('a diagnostic-only error with no steer still fails the turn', { timeout: 2000 }, async () => {
  const { context } = bridge();
  await assert.rejects(context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    yield { type: 'result', subtype: 'error_during_execution', is_error: true, errors: ['[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=null'] };
  } }, { prompt: 'test' }), /ede_diagnostic/);
});

test('Claude is asked to report session state', () => {
  const { context } = bridge();
  assert.equal(context.buildClaudeOptions({}).env.CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS, '1');
});

test('Claude runs under the verde entrypoint, never an inherited sdk label', () => {
  const { context } = bridge();
  const env = context.claudeProcessEnv({ PATH: '/bin', CLAUDE_CODE_ENTRYPOINT: 'sdk-ts' });
  assert.equal(env.CLAUDE_CODE_ENTRYPOINT, 'verde');
  assert.equal(env.CLAUDE_CODE_ARTIFACT, '0');
  assert.equal(env.PATH, '/bin');
  assert.equal(context.buildClaudeOptions({}).env.CLAUDE_CODE_ENTRYPOINT, 'verde');
});

test('the entrypoint label and artifact tools can be overridden from the environment', () => {
  const { context } = bridge();
  const env = context.claudeProcessEnv({ VERDE_CLAUDE_CODE_ENTRYPOINT: 'custom', CLAUDE_CODE_ARTIFACT: '1' });
  assert.equal(env.CLAUDE_CODE_ENTRYPOINT, 'custom');
  assert.equal(env.CLAUDE_CODE_ARTIFACT, '1');
});

test('workspace roots reach Claude on resumed turns without widening permission mode', () => {
  const { context } = bridge();
  const options = context.buildClaudeOptions({
    cwd: '/work/app', thread_id: 'existing',
    workspace_roots: ['/work/app', '/work/api with spaces'],
    approval_policy: 'on_request', sandbox_mode: 'workspace_write',
  });
  assert.deepEqual(Array.from(options.additionalDirectories), ['/work/app', '/work/api with spaces']);
  assert.equal(options.resume, 'existing');
  assert.equal(options.permissionMode, 'default');
  assert.equal(options.allowDangerouslySkipPermissions, undefined);
});

// ---- Long-running commands ----

const SUPERVISED = { approval_policy: 'on_request', sandbox_mode: 'workspace_write' };
const FULL_ACCESS = { approval_policy: 'never', sandbox_mode: 'danger_full_access' };

// Runs one shell call the way Claude Code decides it: Verde's hooks first, then
// the person. `ran` is the input that would run, or null when it was refused.
// `answer` gets each approval request before it is answered.
async function runShellCall(command, { request = SUPERVISED, answer, agentID, platform = 'linux', toolInput = {} } = {}) {
  const { context, events } = bridge();
  Object.assign(context, { join, tmpdir: () => 'C:\\Temp', Buffer });
  context.process.platform = platform;
  const options = context.buildClaudeOptions(request);
  const original = { command, description: 'Prepare the project', ...toolInput };
  let input = original;
  let allowed = options.permissionMode === 'bypassPermissions';
  for (const { hooks } of options.hooks?.PreToolUse ?? []) for (const hook of hooks) {
    const output = (await hook({ tool_name: 'Bash', tool_input: input })).hookSpecificOutput ?? {};
    input = output.updatedInput ?? input;
    if (output.permissionDecision === 'allow') allowed = true;
  }
  if (!allowed && options.canUseTool) {
    const decision = options.canUseTool('Bash', input, { toolUseID: 'call', signal: new AbortController().signal, description: original.description, agentID });
    const asked = events.find(e => e.type === 'approval_request');
    context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: asked.request_id, decision: await answer(asked, events) }));
    const result = await decision;
    allowed = result.behavior === 'allow';
    input = result.updatedInput ?? input;
  }
  return { ran: allowed ? input : null, original, events, asked: events.filter(e => e.type === 'approval_request') };
}
const backgroundRows = events => events.filter(e => e.title === 'Background command');

const LONG_RUNNING = [
  'npm run dev',
  'cd web; bun run dev',
  'npm run dev | tee dev.log',
];

for (const agentID of [undefined, 'child']) {
  test(`a supervised chat asks before a long-running command, and shows all of it${agentID ? ' (sub-agent)' : ''}`, { timeout: 2000 }, async () => {
    for (const command of LONG_RUNNING) {
      const { ran, events, asked } = await runShellCall(command, { agentID, answer: (request, soFar) => {
        assert.equal(request.input.command, command);
        assert.equal(request.background, true);
        assert.equal(soFar.length, 1);
        return 'deny';
      } });
      assert.equal(asked.length, 1, command);
      assert.equal(ran, null, command);
      // Refused: nothing says that it started.
      assert.deepEqual(events.map(e => e.type), ['approval_request']);
    }
  });
}

for (const [level, request] of [['supervised', SUPERVISED], ['full-access', FULL_ACCESS]]) {
  test(`a long-running command of a ${level} chat starts, keeps running, shows up and can be stopped`, { timeout: 15000, skip: process.platform === 'win32' }, async () => {
    const dir = fs.mkdtempSync(join(tmpdir(), 'verde-bridge-long-'));
    const file = join(dir, 'started');
    const until = async done => { for (let i = 0; i < 200 && !done(); i += 1) await new Promise(resolve => setTimeout(resolve, 20)); assert.ok(done()); };
    let paths = [], pid = 0;
    const alive = () => { try { process.kill(pid, 0); return true; } catch { return false; } };
    try {
      const command = 'npm run dev';
      // The stand-in for npm, read by the login shell that runs the command.
      fs.writeFileSync(join(dir, '.profile'), `npm() { touch '${file}'; exec sleep 60; }\n`);
      const { ran, original, events, asked } = await runShellCall(command, { request, toolInput: { timeout: 5000 }, answer: () => 'approve' });
      assert.equal(asked.length, level === 'supervised' ? 1 : 0);
      assert.equal(fs.existsSync(file), false);
      const [row, ...more] = backgroundRows(events);
      assert.equal(more.length, 0);
      assert.ok(row.body.startsWith(`${command}\n\nVerde task ID: vbg`));
      paths = ['command', 'log', 'pid'].map(kind => `/tmp/verde-claude-bg-${/task ID: (\w+)/.exec(row.body)[1]}.${kind}`);
      assert.deepEqual({ ...ran, command: null }, { ...original, command: null });

      // Claude's shell call returns at once; the command goes on without it.
      const output = execFileSync('/bin/sh', ['-c', ran.command], { encoding: 'utf8', timeout: 5000, env: { ...process.env, HOME: dir } });
      pid = Number(/^Verde background task vbg\w+ started\. PID: (\d+)\./.exec(output)[1]);
      assert.equal(readFileSync(paths[2], 'utf8').trim(), String(pid));
      await until(() => fs.existsSync(file));
      assert.ok(alive());

      execFileSync('/bin/sh', ['-c', /^Stop command: (.*)$/m.exec(row.body)[1]]);
      await until(() => !alive());
    } finally {
      if (pid && alive()) process.kill(pid, 'SIGKILL');
      for (const path of paths) fs.rmSync(path, { force: true });
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
}

test('on Windows the approval shows the command, not its encoded launcher', { timeout: 2000 }, async () => {
  const command = 'npm run dev -- --port 3000';
  const { ran, asked } = await runShellCall(command, { platform: 'win32', answer: () => 'approve' });
  assert.equal(asked[0].input.command, command);
  assert.match(ran.command, /^powershell\.exe .* -EncodedCommand /);
});

test('a full-access chat starts a long-running command in the background without asking', { timeout: 2000 }, async () => {
  for (const command of LONG_RUNNING) {
    const { ran, events, asked } = await runShellCall(command, { request: FULL_ACCESS });
    assert.equal(asked.length, 0, command);
    assert.equal(backgroundRows(events).length, 1, command);
    assert.match(ran.command, /setsid sh -lc '/);
  }
});

test('other commands are asked for and run as they are', { timeout: 2000 }, async () => {
  const { ran, original, events, asked } = await runShellCall('npm run build', { answer: () => 'approve' });
  assert.deepEqual(asked[0].input, original);
  assert.equal(asked[0].background, false);
  assert.deepEqual(plain(ran), original);
  assert.equal(backgroundRows(events).length, 0);
});

test('an approval request carries the whole input of the tool, and a yes allows exactly that', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  for (const [name, input] of [
    ['Bash', { description: 'Prepare the project. '.repeat(40), timeout: 60000, command: 'make all\n\nmake install' }],
    ['Edit', { file_path: '/work/a.txt', old_string: 'one', new_string: 'two\n\nthree\u202e' }],
    ['Write', { file_path: '/work/b.txt', content: '  \t"quoted" $HOME `x`\r\n' }],
    ['mcp__verde__send_chat_message', { thread_id: 'chat', message: 'Run the tests' }],
    ['ExitPlanMode', undefined],
  ]) {
    const answer = context.requestToolApproval(name, input, { toolUseID: 'call', title: 'Another title', description: 'Another text', blockedPath: '/work/out', decisionReason: 'Outside the project' });
    const { type, tool_name, input: sent, call_id, blocked_path, decision_reason, title } = events.at(-1);
    assert.deepEqual({ type, tool_name, call_id, blocked_path, decision_reason, title }, {
      type: 'approval_request', tool_name: name, call_id: 'call', blocked_path: '/work/out', decision_reason: 'Outside the project', title: undefined,
    });
    assert.deepEqual(sent, input ?? {});
    // Whatever becomes of Claude's own object meanwhile.
    if (input) input.added = 'later';
    context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: events.at(-1).request_id, decision: 'approve' }));
    const { behavior, updatedInput, toolUseID } = await answer;
    assert.deepEqual(plain({ behavior, updatedInput, toolUseID }), { behavior: 'allow', updatedInput: sent, toolUseID: 'call' });
    const refused = context.requestToolApproval(name, input, { toolUseID: 'call' });
    context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: events.at(-1).request_id, decision: 'deny' }));
    const no = await refused;
    assert.deepEqual([no.behavior, 'updatedInput' in no], ['deny', false]);
  }
});

test('only a full-access chat has a hook that allows commands', async () => {
  const { context } = bridge();
  for (const request of [{}, { approval_policy: 'never' }, { mid_task_reply: true }]) {
    assert.equal(context.buildClaudeOptions(request).hooks?.PreToolUse, undefined);
  }
  // Supervised default mode only notes cwd in PreToolUse and decides nothing.
  const supHooks = context.buildClaudeOptions(SUPERVISED).hooks.PreToolUse;
  assert.equal(supHooks.length, 1);
  const out = await supHooks[0].hooks[0]({ tool_use_id: 'tu_cwd', tool_name: 'Bash', tool_input: { command: 'npm run dev' }, cwd: '/work/proj' });
  assert.deepEqual(plain(out), { continue: true });
  assert.equal(out.hookSpecificOutput, undefined);
  assert.equal(context.buildClaudeOptions(FULL_ACCESS).hooks.PreToolUse.length, 1);
});

test('PreToolUse notes cwd and approval_request forwards metadata fields', async () => {
  const { context, events } = bridge();
  const options = context.buildClaudeOptions(SUPERVISED);
  await options.hooks.PreToolUse[0].hooks[0]({ tool_use_id: 'tu_meta', tool_name: 'Bash', tool_input: { command: 'npm test' }, cwd: '/work/real' });
  const pending = options.canUseTool('Bash', { command: 'npm test' }, {
    toolUseID: 'tu_meta',
    signal: new AbortController().signal,
    decisionReasonType: 'other',
    suppressAlwaysAllowRule: true,
    agentID: 'sub-42',
  });
  const asked = events.find(e => e.type === 'approval_request');
  assert.equal(asked.cwd, '/work/real');
  assert.equal(asked.decision_reason_type, 'other');
  assert.equal(asked.suppress_always_allow_rule, true);
  assert.equal(asked.agent_id, 'sub-42');
  context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: asked.request_id, decision: 'deny' }));
  await pending;
});

const signInRequired = 'Claude Code is not signed in. Sign in, then send your message again.';
test('signed-out Claude reports sign-in instead of the synthetic stop reason', { timeout: 2000 }, async () => {
  const { context } = bridge();
  const signedOut = { type: 'result', subtype: 'success', is_error: true, result: 'Not logged in · Please run /login', stop_reason: 'stop_sequence' };
  await assert.rejects(
    context.handleClaudeSendPrompt({ async *query() { yield signedOut; } }, { prompt: 'test' }),
    { message: signInRequired },
  );
  await assert.rejects(
    context.handleClaudeSendPrompt({ async *query() {
      yield { type: 'assistant', error: 'authentication_failed', message: { content: [{ type: 'text', text: 'Not logged in · Please run /login' }] } };
      yield signedOut;
    } }, { prompt: 'test' }),
    { message: signInRequired },
  );
});

for (const ending of ['notification', 'membership']) {
  test(`agent resumed from an earlier turn gets a live card that finishes (${ending})`, { timeout: 2000 }, async () => {
    const { context, events } = bridge();
    await context.handleClaudeSendPrompt({ async *query({ prompt }) {
      const input = prompt[Symbol.asyncIterator]();
      await input.next();
      yield { type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'task', task_type: 'local_agent', description: 'Zero-copy frames' }] };
      // No Agent tool_use in this turn: the child streams under its original call.
      yield { type: 'assistant', parent_tool_use_id: 'old-agent', message: { content: [{ type: 'text', text: 'Back at it.' }] } };
      yield { type: 'assistant', parent_tool_use_id: 'old-agent', message: { content: [{ type: 'text', text: 'Still going.' }] } };
      yield turn;
      await new Promise(setImmediate);
      const opened = events.filter(e => e.call_id === 'old-agent' && e.status === 'in_progress');
      assert.equal(opened.length, 1, 'one live card for the resumed agent');
      assert.ok(events.indexOf(opened[0]) < events.findIndex(e => e.call_id === 'old-agent' && e.transcript));
      assert.equal(events.filter(e => e.call_id === 'old-agent' && e.status === 'completed').length, 0);
      if (ending === 'notification') {
        yield { type: 'system', subtype: 'task_notification', task_id: 'task', tool_use_id: 'old-agent', status: 'completed', summary: 'done' };
      }
      yield { type: 'system', subtype: 'background_tasks_changed', tasks: [] };
      yield turn;
      assert.equal((await input.next()).done, true);
    } }, { prompt: 'test' });
    const finished = events.filter(e => e.call_id === 'old-agent' && e.status === 'completed');
    assert.equal(finished.length, 1);
  });
}

for (const order of ['before', 'after']) {
  test(`agent resumed from an earlier turn is named from its task event (${order} its first child message)`, { timeout: 2000 }, async () => {
    const { context, events } = bridge();
    const progress = { type: 'system', subtype: 'task_progress', task_id: 'task', tool_use_id: 'old-agent', description: 'Zero-copy frames', usage: { total_tokens: 1, tool_uses: 0, duration_ms: 1 } };
    await context.handleClaudeSendPrompt({ async *query({ prompt }) {
      const input = prompt[Symbol.asyncIterator]();
      await input.next();
      yield { type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'task', task_type: 'local_agent', description: 'Zero-copy frames' }] };
      if (order === 'before') yield progress;
      yield { type: 'assistant', parent_tool_use_id: 'old-agent', message: { content: [{ type: 'text', text: 'Back at it.' }] } };
      if (order === 'after') yield progress;
      yield { type: 'assistant', parent_tool_use_id: 'old-agent', message: { content: [{ type: 'text', text: 'Still going.' }] } };
      yield { type: 'system', subtype: 'background_tasks_changed', tasks: [] };
      yield turn;
      assert.equal((await input.next()).done, true);
    } }, { prompt: 'test' });
    const card = events.filter(e => e.call_id === 'old-agent');
    const named = card.findIndex(e => e.title === 'Zero-copy frames');
    assert.ok(named >= 0, 'the card gets the task description');
    if (order === 'before') assert.equal(card[0].title, 'Zero-copy frames', 'the card opens already named');
    // Once named, every later event for the call keeps the title.
    assert.ok(card.slice(named).every(e => e.title === 'Zero-copy frames'));
    assert.equal(card.at(-1).status, 'completed');
  });
}

test('a task event does not rename an agent launched in this turn', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  await context.handleClaudeSendPrompt({ async *query() {
    yield tool('Agent', { description: 'Build previews' });
    yield { type: 'system', subtype: 'task_progress', task_id: 'task', tool_use_id: 'agent', description: 'Other text', usage: { total_tokens: 1, tool_uses: 0, duration_ms: 1 } };
    yield result();
    yield turn;
  } }, { prompt: 'test' });
  assert.ok(events.filter(e => e.call_id === 'agent').every(e => e.title === 'Build previews'));
});

for (const [label, info, expected] of [
  ['signed out', { tokenSource: 'none', apiProvider: 'firstParty' }, 'signed_out'],
  ['no account', null, 'signed_out'],
  ['OAuth login', { tokenSource: 'claude.ai', apiProvider: 'firstParty' }, 'signed_in'],
  ['API key', { tokenSource: 'none', apiKeySource: 'ANTHROPIC_API_KEY', apiProvider: 'firstParty' }, 'signed_in'],
  ['Bedrock', { apiProvider: 'bedrock' }, 'signed_in'],
]) {
  test(`auth check reports ${expected} for ${label} without starting a turn`, { timeout: 2000 }, async () => {
    const events = [];
    // An empty disk: a test that needs files brings its own.
  const missing = () => { throw new Error('ENOENT'); };
  const disk = { basename: posix.basename, dirname: posix.dirname, join: posix.join, resolvePath: posix.resolve, homedir: () => '/home/u', existsSync: () => false, realpathSync: path => path, statSync: missing, readdirSync: missing };
  const context = vm.createContext({ ...disk, createHash, setTimeout, clearTimeout, process: { env: {}, stdout: { write: line => events.push(JSON.parse(line)) } } });
    vm.runInContext(source, context);
    let options = null;
    let promptYielded = false;
    let closed = false;
    const sdk = { query(params) {
      options = params.options;
      (async () => { for await (const _ of params.prompt) promptYielded = true; })();
      return { accountInfo: async () => info, close: () => { closed = true; } };
    } };
    await context.handleClaudeAuth(sdk, { cwd: '/tmp' });
    await new Promise(setImmediate);
    assert.equal(events.at(-1).state, expected);
    assert.equal(options.persistSession, false, 'auth checks must not write a session transcript');
    assert.equal(promptYielded, false, 'auth checks must not send a prompt');
    assert.equal(closed, true);
  });
}

test('plan rate limit covered by usage credits does not fail the turn', () => {
  const { context } = bridge();
  const event = info => ({ type: 'rate_limit_event', rate_limit_info: info });
  const check = context.claudeRejectedRateLimitMessage;
  assert.equal(check(event({ status: 'rejected', rateLimitType: 'seven_day', overageStatus: 'allowed' })), null);
  assert.equal(check(event({ status: 'rejected', rateLimitType: 'five_hour', overageStatus: 'allowed_warning' })), null);
  assert.equal(check(event({ status: 'rejected', rateLimitType: 'seven_day', isUsingOverage: true })), null);
  assert.equal(check(event({ status: 'rejected', rateLimitType: 'seven_day', overageStatus: 'rejected', overageDisabledReason: 'out_of_credits' })), 'Claude seven_day usage limit has been reached.');
  assert.equal(check(event({ status: 'rejected', rateLimitType: 'seven_day' })), 'Claude seven_day usage limit has been reached.');
  assert.equal(check(event({ status: 'rejected', rateLimitType: 'overage', overageStatus: 'allowed' })), 'Claude overage usage limit has been reached.');
  assert.equal(check(event({ status: 'allowed_warning', rateLimitType: 'seven_day' })), null);
});

for (const explicit of [false, true]) {
  test(`pinned Claude versions remain selectable after model discovery (explicit=${explicit})`, async () => {
    const { context, events } = bridge();
    const efforts = ['low', 'medium', 'high', 'xhigh', 'max'];
    const models = [
      { value: 'default', displayName: 'Default (recommended)', description: 'Opus 5.6 · For complex work and everyday tasks', supportsEffort: true, supportedEffortLevels: efforts },
      { value: 'opus', displayName: 'Opus 5.6', description: 'For complex work and everyday tasks', supportsEffort: true, supportedEffortLevels: efforts },
      ...(explicit ? [{ value: 'claude-opus-5-5', displayName: 'Opus 5.5', supportsEffort: true, supportedEffortLevels: efforts }] : []),
      { value: 'fable[1m]', displayName: 'Fable 5.1', supportsEffort: true },
      { value: 'sonnet', displayName: 'Sonnet 5.6', description: 'Most efficient for simpler tasks', supportsEffort: true, supportedEffortLevels: efforts },
      ...(explicit ? [
        { value: 'claude-sonnet-5-5', displayName: 'Sonnet 5.5', supportsEffort: true, supportedEffortLevels: efforts },
        { value: 'claude-fable-5-2', displayName: 'Fable 5.2', supportsEffort: true, supportedEffortLevels: efforts },
      ] : []),
    ];
    let closed = false;
    await context.handleClaudeListModels({ query() {
      return { supportedModels: async () => models, close: () => { closed = true; } };
    } }, {});
    const listed = events.at(-1).models;
    assert.equal(closed, true);
    // Verde's default is `opus`, listed once and first; Claude Code's
    // `default` row (which may run an older Opus) is not offered.
    assert.equal(listed[0].id, 'opus');
    assert.equal(listed[0].name, 'Default (Opus 5.6)');
    assert.equal(listed.filter(model => model.id === 'opus').length, 1);
    assert.equal(listed.some(model => model.id === 'default'), false);
    assert.equal(listed.some(model => /Default/.test(model.name) && model.id !== 'opus'), false);
    assert.equal(listed.find(model => model.id === 'sonnet').name, 'Sonnet 5.6');
    for (const [id, name] of [['claude-opus-5-5', 'Opus 5.5'], ['claude-sonnet-5-5', 'Sonnet 5.5'], ['claude-fable-5-2', 'Fable 5.2']]) {
      assert.equal(listed.filter(model => model.id === id).length, 1, id);
      assert.deepEqual(listed.find(model => model.id === id), {
        id, name, reasoning_supported: true, supported_effort_levels: efforts,
      });
    }
    assert.ok(listed.some(model => model.id === 'fable[1m]'));
    assert.equal(context.buildClaudeOptions({ model: 'claude-fable-5-2', reasoning_effort: 'max' }).model, 'claude-fable-5-2');
    assert.equal(context.buildClaudeOptions({ model: 'claude-opus-5-5', reasoning_effort: 'high' }).model, 'claude-opus-5-5');
  });
}

test('Claude turns without a model, or with Claude Code\'s default alias, run opus', () => {
  const { context } = bridge();
  assert.equal(context.buildClaudeOptions({}).model, 'opus');
  assert.equal(context.buildClaudeOptions({ model: null }).model, 'opus');
  assert.equal(context.buildClaudeOptions({ model: '' }).model, 'opus');
  assert.equal(context.buildClaudeOptions({ model: 'default' }).model, 'opus');
  // Explicit choices, pinned versions included, pass through untouched.
  for (const model of ['opus', 'opus[1m]', 'sonnet', 'claude-opus-5-5', 'claude-sonnet-5-5', 'claude-opus-5-6']) {
    assert.equal(context.buildClaudeOptions({ model }).model, model);
  }
});

test('Claude discovery without an opus row still leads with Verde\'s default', async () => {
  const { context, events } = bridge();
  await context.handleClaudeListModels({ query() {
    return { supportedModels: async () => [
      { value: 'default', displayName: 'Default (recommended)', description: 'Opus 5.6 · For complex work', supportsEffort: true },
      { value: 'sonnet', displayName: 'Sonnet 5.6', supportsEffort: true },
    ], close() {} };
  } }, {});
  const listed = events.at(-1).models;
  assert.deepEqual(listed.map(model => [model.id, model.name]).slice(0, 2), [['opus', 'Default (Opus)'], ['sonnet', 'Sonnet 5.6']]);
  assert.equal(listed.some(model => model.id === 'default'), false);
});

for (const models of [[], null]) {
  test(`empty Claude discovery preserves client fallback (${JSON.stringify(models)})`, async () => {
    const { context, events } = bridge();
    await context.handleClaudeListModels({ query() {
      return { supportedModels: async () => models, close() {} };
    } }, {});
    assert.deepEqual(events.at(-1).models, []);
  });
}

// Trimmed from a live `usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET({ skipBehaviors: true })`
// read (no turn); unknown keys are kept to prove they are ignored.
const LIVE_CLAUDE_USAGE = {
  session: { total_cost_usd: 0, total_api_duration_ms: 0, total_duration_ms: 460, total_lines_added: 0, total_lines_removed: 0, model_usage: {} },
  subscription_type: 'max',
  rate_limits_available: true,
  rate_limits: {
    five_hour: null,
    seven_day: { utilization: 3, resets_at: '2026-12-02T17:00:00.195929+00:00', limit_dollars: null },
    seven_day_opus: null,
    tangelo: null,
    extra_usage: { is_enabled: false, monthly_limit: 20000, used_credits: 0, utilization: 0, currency: 'CAD', decimal_places: 2, disabled_reason: 'out_of_credits' },
    limits: [
      { kind: 'weekly_all', group: 'weekly', percent: 3, severity: 'normal', resets_at: '2026-12-02T17:00:00.195929+00:00', scope: null, is_active: true },
      { kind: 'weekly_scoped', group: 'weekly', percent: 2, severity: 'normal', resets_at: '2026-12-02T17:00:00.196077+00:00', scope: { model: { id: null, display_name: 'Fable' }, surface: null }, is_active: false },
    ],
    spend: { percent: 0, severity: 'normal', enabled: false },
    model_scoped: [{ display_name: 'Fable', utilization: 2, resets_at: '2026-12-02T17:00:00.196077+00:00' }],
  },
  behaviors: null,
};
const SIGNED_IN = { tokenSource: 'claude.ai', apiProvider: 'firstParty' };

function usageBridge() {
  const events = [];
  // An empty disk: a test that needs files brings its own.
  const missing = () => { throw new Error('ENOENT'); };
  const disk = { basename: posix.basename, dirname: posix.dirname, join: posix.join, resolvePath: posix.resolve, homedir: () => '/home/u', existsSync: () => false, realpathSync: path => path, statSync: missing, readdirSync: missing };
  const context = vm.createContext({ ...disk, createHash, setTimeout, clearTimeout, process: { env: {}, stdout: { write: line => events.push(JSON.parse(line)) } } });
  vm.runInContext(source, context);
  return { context, events };
}
const plain = value => JSON.parse(JSON.stringify(value));

test('live Claude usage normalizes to server rows, plan, and extra usage in major units', () => {
  const { context } = bridge();
  const usage = plain(context.normalizeClaudeUsage({ usage: LIVE_CLAUDE_USAGE, account: SIGNED_IN }));
  // Must match CLAUDE_BRIDGE_FIXTURE in usage.zig, which the daemon decodes.
  assert.deepEqual(usage, {
    status: 'ok',
    plan: 'Max',
    windows: [
      { id: 'weekly_all', label: 'Weekly', used_percent: 3, resets_at_ms: 1796230800195, window_minutes: 10080, severity: 'normal', active: true },
      { id: 'weekly_scoped:fable', label: 'Weekly · Fable', used_percent: 2, resets_at_ms: 1796230800196, window_minutes: 10080, severity: 'normal', active: false },
    ],
    credits: { label: 'Extra usage', enabled: false, used: 0, limit: 200, currency: 'CAD', used_percent: 0, note: 'Out of credits' },
  });
});

test('older Claude answers without limits[] use the named windows', () => {
  const { context } = bridge();
  const usage = plain(context.normalizeClaudeUsage({ account: SIGNED_IN, usage: { subscription_type: 'pro', rate_limits_available: true, rate_limits: {
    five_hour: { utilization: 41.5, resets_at: '2026-12-01T03:00:00Z' },
    seven_day: { utilization: 12, resets_at: null },
    seven_day_sonnet: { utilization: null, resets_at: '2026-12-03T00:00:00Z' },
    model_scoped: [{ display_name: 'Fable', utilization: 7, resets_at: 'not a date' }, { display_name: '', utilization: 1 }, null],
  } } }));
  assert.equal(usage.plan, 'Pro');
  assert.deepEqual(usage.windows.map(w => [w.label, w.used_percent, w.resets_at_ms ?? null]), [
    ['5-hour', 41.5, Date.parse('2026-12-01T03:00:00Z')],
    ['Weekly', 12, null],
    ['Weekly · Fable', 7, null],
  ]);
  assert.equal(usage.windows[0].window_minutes, 300);
  assert.equal(usage.credits, null);
});

test('a session row is called 5-hour only when the named window agrees', () => {
  const { context } = bridge();
  const row = { kind: 'session', group: 'session', percent: 60, resets_at: '2026-12-01T03:00:00Z', severity: 'warning', is_active: true };
  const agree = context.claudeUsageWindows({ five_hour: { utilization: 60, resets_at: '2026-12-01T03:00:20Z' }, limits: [row] });
  assert.equal(agree[0].label, '5-hour');
  assert.equal(agree[0].severity, 'warning');
  const alone = context.claudeUsageWindows({ limits: [row, { kind: 'monthly_spend', group: 'monthly_spend', percent: 5 }, { kind: 'weekly_all' }, 'junk'] });
  assert.deepEqual(plain(alone.map(w => w.label)), ['Session', 'Monthly spend']);
});

test('Claude usage states: signed out, API key, missing read, failures, and timeouts', () => {
  const { context } = bridge();
  const normalize = read => plain(context.normalizeClaudeUsage(read));
  const signedOut = { tokenSource: 'none', apiProvider: 'firstParty' };
  const noPlan = { subscription_type: null, rate_limits_available: false, rate_limits: null };
  assert.equal(normalize({ usage: noPlan, account: signedOut }).status, 'not_signed_in');
  assert.equal(normalize({ usage: null, account: signedOut }).status, 'not_signed_in');
  // Reported limits win over a stale account heuristic.
  assert.equal(normalize({ usage: LIVE_CLAUDE_USAGE, account: signedOut }).status, 'ok');
  // Live signed-in subscription accounts carry no tokenSource at all.
  const live = normalize({ usage: LIVE_CLAUDE_USAGE, account: { email: 'x', subscriptionType: 'Claude Ultra', apiProvider: 'firstParty' } });
  assert.equal(live.status, 'ok');
  assert.equal(live.plan, 'Ultra');
  const apiKey = normalize({ account: { apiKeySource: 'ANTHROPIC_API_KEY' }, usage: { subscription_type: null, rate_limits_available: false, rate_limits: null } });
  assert.equal(apiKey.status, 'unavailable');
  assert.equal(apiKey.plan, null);
  assert.equal(normalize({ missing: true, account: SIGNED_IN }).status, 'error');
  const failed = normalize({ usage: null, failure: 'socket hang up\n    at stack', account: null });
  assert.deepEqual(failed, { status: 'error', message: 'Claude usage read failed: socket hang up' });
  assert.equal(normalize({ usage: { rate_limits_available: true, rate_limits: null }, account: SIGNED_IN }).status, 'error');
  const empty = normalize({ usage: { rate_limits: { limits: [] } }, account: SIGNED_IN });
  assert.equal(empty.status, 'ok');
  assert.equal(empty.message, 'Claude reported no limit windows for this account.');
  assert.match(normalize({ timedOut: true }).message, /within 12 s/);
  assert.equal(normalize(undefined).status, 'error');
});

test('the Usage view read never sends a prompt and reports one result', { timeout: 2000 }, async () => {
  const { context, events } = usageBridge();
  let options = null;
  let promptYielded = false;
  let closed = false;
  let readOptions = null;
  const sdk = { query(params) {
    options = params.options;
    (async () => { for await (const _ of params.prompt) promptYielded = true; })();
    return {
      accountInfo: async () => SIGNED_IN,
      usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET: async opts => { readOptions = opts; return LIVE_CLAUDE_USAGE; },
      close: () => { closed = true; },
    };
  } };
  await context.handleClaudeUsage(sdk, { claude_executable: 'claude' });
  await new Promise(setImmediate);
  assert.equal(promptYielded, false, 'usage reads must not send a prompt');
  assert.equal(options.persistSession, false, 'usage reads must not write a session');
  assert.deepEqual(plain(readOptions), { skipBehaviors: true });
  assert.equal(closed, true);
  assert.equal(events.length, 1);
  assert.equal(events[0].type, 'result');
  assert.equal(events[0].usage.status, 'ok');
  assert.equal(events[0].usage.windows.length, 2);
});

test('a throwing or renamed SDK usage read still answers', { timeout: 2000 }, async () => {
  for (const query of [
    { accountInfo: async () => { throw new Error('init failed'); }, usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET: async () => { throw new Error('boom'); }, close() {} },
    { accountInfo: async () => SIGNED_IN, usage_v2: async () => LIVE_CLAUDE_USAGE, close() {} },
  ]) {
    const { context, events } = usageBridge();
    await context.handleClaudeUsage({ query: () => query }, {});
    assert.equal(events.at(-1).type, 'result');
    assert.equal(events.at(-1).usage.status, 'error');
  }
});

test('/usage renders its Limits lines from the same normalized windows', () => {
  const { context } = bridge();
  const body = context.formatClaudeUsageSummary(LIVE_CLAUDE_USAGE, null);
  const limits = body.split('\n').filter(line => line.startsWith('• ') && line.includes('% left'));
  assert.equal(limits.length, 2);
  // Clients parse exactly `• <label>: <int>% left (<reset>)`.
  assert.match(limits[0], /^• Weekly: 97% left( \(resets (in .+|soon)\))?$/);
  assert.match(limits[1], /^• Weekly · Fable: 98% left( \(resets (in .+|soon)\))?$/);
  assert.ok(body.includes('• Extra usage: disabled · 0.0% used · 0.00 / 200.00 CAD'));
  assert.ok(body.includes('• Subscription: max'));
  const unavailable = context.formatClaudeUsageSummary({ rate_limits_available: false, rate_limits: null }, null);
  assert.ok(unavailable.includes('• Plan rate limits: unavailable for this Claude account/session type.'));
});

test('reset text accepts epoch milliseconds and ISO strings', () => {
  const { context } = bridge();
  const inMs = Date.now() + (3 * 60 + 12) * 60_000 + 20_000;
  assert.equal(context.formatResetText(inMs), 'resets in 3h 12m');
  assert.equal(context.formatResetText(new Date(inMs).toISOString()), 'resets in 3h 12m');
  assert.equal(context.formatResetText(Date.now() - 1), 'resets soon');
  assert.equal(context.formatResetText(Number.NaN), '');
  assert.equal(context.formatResetText(null), '');
});

test('each turn prompt carries the uuid Verde assigned for rewind', { timeout: 2000 }, async () => {
  const { context } = bridge();
  const seen = [];
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    seen.push((await input.next()).value);
    yield turn;
  } }, { prompt: 'rewind me later', user_message_uuid: '0b7c6f1e-2d3a-4b5c-8d9e-0f1a2b3c4d5e' });
  assert.equal(seen[0].uuid, '0b7c6f1e-2d3a-4b5c-8d9e-0f1a2b3c4d5e');
  assert.equal(seen[0].message.content[0].text, 'rewind me later');

  // A malformed id is never forwarded to Claude.
  const malformed = [];
  await bridge().context.handleClaudeSendPrompt({ async *query({ prompt }) {
    malformed.push((await prompt[Symbol.asyncIterator]().next()).value);
    yield turn;
  } }, { prompt: 'x', user_message_uuid: 'not-a-uuid' });
  assert.equal('uuid' in malformed[0], false);
});

const target = '11111111-2222-4333-8444-555555555555';
const sessionMessages = [
  { type: 'user', uuid: 'aaaaaaaa-0000-4000-8000-000000000001' },
  { type: 'assistant', uuid: 'aaaaaaaa-0000-4000-8000-000000000002' },
  { type: 'user', uuid: target },
  { type: 'assistant', uuid: 'aaaaaaaa-0000-4000-8000-000000000004' },
];

test('fork_before forks the session at the entry just before the target prompt', async () => {
  const { context, events } = bridge();
  const calls = [];
  const sdk = {
    async getSessionMessages(id, options) { calls.push(['get', id, options.dir]); return sessionMessages; },
    async forkSession(id, options) { calls.push(['fork', id, options.upToMessageId, options.dir]); return { sessionId: 'forked-session' }; },
  };
  await context.handleClaudeForkBefore(sdk, { thread_id: 'session-1', target_uuid: target, cwd: '/repo' });
  assert.deepEqual(calls, [
    ['get', 'session-1', '/repo'],
    ['fork', 'session-1', 'aaaaaaaa-0000-4000-8000-000000000002', '/repo'],
  ]);
  assert.deepEqual(events.at(-1), { type: 'result', status: 'forked', thread_id: 'forked-session' });
});

test('fork_before starts fresh when the target is the first prompt and never forks', async () => {
  const { context, events } = bridge();
  let forked = false;
  await context.handleClaudeForkBefore({
    async getSessionMessages() { return [{ type: 'user', uuid: target }]; },
    async forkSession() { forked = true; return { sessionId: 'x' }; },
  }, { thread_id: 'session-1', target_uuid: target });
  assert.equal(forked, false);
  assert.deepEqual(events.at(-1), { type: 'result', status: 'fresh', thread_id: null });
});

test('fork_before reports unsupported when the prompt has no uuid in the session', async () => {
  const { context, events } = bridge();
  let forked = false;
  const dirs = [];
  await context.handleClaudeForkBefore({
    async getSessionMessages(_id, options) { dirs.push(options.dir); return [{ type: 'user', uuid: 'aaaaaaaa-0000-4000-8000-000000000001' }]; },
    async forkSession() { forked = true; return { sessionId: 'x' }; },
  }, { thread_id: 'session-1', target_uuid: target, cwd: '/repo' });
  // The chat's folder first, then every project.
  assert.deepEqual(dirs, ['/repo', undefined]);
  assert.equal(forked, false);
  assert.equal(events.at(-1).status, 'unsupported');

  // An SDK without fork support is unsupported too.
  const old = bridge();
  await old.context.handleClaudeForkBefore({}, { thread_id: 'session-1', target_uuid: target });
  assert.equal(old.events.at(-1).status, 'unsupported');
});

test('a Claude auto-compaction is reported as a Context compacted stream event', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    await prompt[Symbol.asyncIterator]().next();
    yield { type: 'system', subtype: 'compact_boundary', compact_metadata: { trigger: 'auto', pre_tokens: 150000 } };
    yield turn;
  } }, { prompt: 'test' });
  assert.ok(events.some(event => event.type === 'stream_event' && event.title === 'Context compacted'));
});

test('Claude image attachments are typed by magic bytes, with or without an extension', async () => {
  const { mkdtempSync, writeFileSync, rmSync, openSync, readSync, closeSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const { join, extname } = await import('node:path');
  const { Buffer } = await import('node:buffer');
  const { context } = bridge();
  Object.assign(context, { openSync, readSync, closeSync, extname, Buffer });
  const dir = mkdtempSync(join(tmpdir(), 'verde-bridge-images-'));
  try {
    const samples = {
      png: [Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13]), 'image/png'],
      jpg: [Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0, 16, 0x4a, 0x46]), 'image/jpeg'],
      webp: [Buffer.from('RIFF\x24\x00\x00\x00WEBPVP8 ', 'latin1'), 'image/webp'],
      gif: [Buffer.from('GIF89a\x01\x00\x01\x00', 'latin1'), 'image/gif'],
    };
    for (const [ext, [bytes, mime]] of Object.entries(samples)) {
      for (const name of [`with.${ext}`, `96e57367ae87d2b3ef9923890c365f5a-${ext}`]) {
        const path = join(dir, name);
        writeFileSync(path, bytes);
        assert.equal(context.imageMimeType(path), mime, name);
        const prompt = context.buildClaudePrompt({ prompt: 'look', images: [{ path }] });
        assert.match(prompt, new RegExp(`- ${path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`));
      }
    }
    const text = join(dir, 'notes');
    writeFileSync(text, 'plain text');
    assert.throws(() => context.buildClaudePrompt({ prompt: 'look', images: [{ path: text }] }), /unsupported file type/);
    // A missing file still falls back to its extension.
    assert.equal(context.imageMimeType(join(dir, 'gone.webp')), 'image/webp');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('mid-task replies are isolated and an add-on rides the next step without being dropped', async () => {
  const { context, events } = bridge();
  const options = context.buildClaudeOptions({ mid_task_reply: true, model: 'opus' });
  assert.equal(options.model, 'opus');
  assert.equal(options.tools.length, 0);
  assert.equal(options.persistSession, false);
  let backgrounded = 0;
  const channel = vm.runInContext('activeClaudePromptChannel = createClaudePromptChannel("start")', context);
  context.activeClaudeQuery = { backgroundTasks: async () => { backgrounded += 1; } };
  vm.runInContext('activeClaudeQuery = this.activeClaudeQuery', context);
  context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 9, prompt: 'also lint', next_step: true }));
  assert.equal(events.at(-1).accepted, true);
  assert.equal(backgrounded, 0);
  assert.equal(channel.generation, 1);
  const input = channel.messages();
  await input.next();
  const addOn = (await input.next()).value;
  assert.equal(addOn.priority, 'next');
  assert.equal(addOn.shouldQuery, undefined);
  // Control: a scope change keeps the interrupting `now` steer.
  context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 10, prompt: 'stop' }));
  assert.equal(backgrounded, 1);
  assert.equal((await input.next()).value.priority, 'now');
  channel.close();
});

// Runs a turn whose SDK query stays open until Verde kills Claude Code.
function interruptedTurn({ before = [], after = [], interrupt = async () => {}, processTable, request }) {
  const { context, events } = bridge();
  context.processTable = processTable;
  const calls = [];
  let interrupted;
  const gate = new Promise(resolve => { interrupted = resolve; });
  const run = (async function* ({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    await input.next();
    void input.next().then(() => calls.push('input closed'));
    yield* before;
    context.handleInputLine(JSON.stringify({ type: 'interrupt' }));
    await gate;
    yield* after;
    await new Promise(() => {});
  });
  void context.handleClaudeSendPrompt({ query(args) {
    const generator = run(args);
    generator.interrupt = async () => { calls.push('interrupt'); interrupted(); await interrupt(); };
    generator.stopTask = async id => { calls.push(`stop ${id}`); };
    return generator;
  } }, { prompt: 'test', ...request });
  return { events, calls };
}
const until = async (check) => { while (!check()) await new Promise(resolve => setTimeout(resolve, 5)); };
const answered = events => events.some(e => e.type === 'interrupted');
const aborted = { type: 'result', subtype: 'error_during_execution', is_error: true, errors: ['[ede_diagnostic]'] };

test('Stop interrupts the turn and answers once Claude is idle', { timeout: 2000 }, async () => {
  const { events, calls } = interruptedTurn({ before: [state('running')], after: [aborted, state('idle')] });
  await until(() => answered(events));
  assert.deepEqual(calls, ['interrupt']);
  assert.equal(events.filter(e => e.type === 'error' || e.type === 'result').length, 0);
});

test('Stop answers from the result when Claude reports no states', { timeout: 2000 }, async () => {
  const { events } = interruptedTurn({ after: [aborted] });
  await until(() => answered(events));
});

test('Stop ends background agents and leaves background commands to run', { timeout: 2000 }, async () => {
  const tasks = [{ task_id: 'server', task_type: 'local_bash' }, { task_id: 'agent', task_type: 'local_agent' }];
  const { events, calls } = interruptedTurn({
    // Only background work is left, so no further result or idle follows.
    before: [state('running'), { type: 'system', subtype: 'background_tasks_changed', tasks }, turn, state('idle')],
  });
  await until(() => answered(events));
  assert.deepEqual(calls, ['interrupt', 'stop agent']);
});

test('Stop answers when Claude rejects the interrupt or has not started', { timeout: 2000 }, async () => {
  const { events } = interruptedTurn({ interrupt: async () => { throw new Error('closed'); } });
  await until(() => answered(events));
  const idle = bridge();
  idle.context.handleInputLine(JSON.stringify({ type: 'interrupt' }));
  await until(() => answered(idle.events));
});

test('Stop waits for the waited-for command, not for background commands or helpers', { timeout: 2000 }, async () => {
  // bridge 1 > Claude Code 2 > MCP server 3, background shell 4, waited-for
  // shell 5, whose program 6 ignores SIGTERM and is adopted by init.
  const table = '  2 1 1 Sl\n  3 2 1 Sl\n  4 2 4 Ss\n 40 4 4 S\n  9 0 9 Ss\n';
  const command = ['  5 2 5 Ss\n  6 5 6 S\n', '  5 2 5 Z\n  6 0 6 S\n', '  6 0 6 S\n', ''];
  let reads = 0;
  const { events } = interruptedTurn({
    before: [state('running'), { type: 'system', subtype: 'background_tasks_changed', tasks: [{ task_id: 'server', task_type: 'local_bash' }] }],
    after: [aborted, state('idle')],
    processTable: () => table + (command[reads++] ?? ''),
  });
  await until(() => reads === 3);
  assert.equal(answered(events), false);
  await until(() => answered(events));
  assert.equal(reads, 4);
});

// ---- skills ----

const toolResult = (id, content, is_error = false) => ({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: id, content, is_error }] } });
const skillText = (dir, extra = {}) => ({ type: 'user', isSynthetic: true, message: { role: 'user', content: [{ type: 'text', text: `Base directory for this skill: ${dir}\n\n# Skill` }] }, ...extra });
async function rowsFor(messages) {
  const { context, events } = bridge();
  await context.handleClaudeSendPrompt({ async *query({ prompt }) {
    await prompt[Symbol.asyncIterator]().next();
    yield* messages;
    yield turn;
  } }, { prompt: 'test' });
  return { events, rows: events.filter(e => e.type === 'tool_call_event') };
}

test('a skill that loaded just before Stop still ends its row', { timeout: 2000 }, async () => {
  const { events } = interruptedTurn({
    before: [tool('Skill', { skill: 'tiny' }, 's1'), toolResult('s1', 'Launching skill: tiny')],
    after: [skillText('/s/tiny'), aborted, state('idle')],
  });
  await until(() => answered(events));
  const done = events.findIndex(e => e.type === 'tool_call_event' && e.status === 'completed');
  assert.deepEqual(JSON.parse(events[done].locations), [{ path: '/s/tiny/SKILL.md' }]);
  assert.ok(done < events.findIndex(e => e.type === 'interrupted'));
});

test('a Skill call becomes a row that ends with the skill folder', { timeout: 2000 }, async () => {
  const { rows, events } = await rowsFor([
    tool('Skill', { skill: 'tiny-probe' }, 's1'),
    toolResult('s1', 'Launching skill: tiny-probe'),
    skillText('/work/.claude/skills/tiny-probe'),
  ]);
  assert.deepEqual(rows.map(r => [r.call_id, r.title, r.kind, r.status]), [['s1', 'Skill tiny-probe', 'read', 'in_progress'], ['s1', 'Skill tiny-probe', 'read', 'completed']]);
  assert.deepEqual(JSON.parse(rows[0].input), { skill: 'tiny-probe' });
  assert.equal(rows[1].output, 'Launching skill: tiny-probe');
  assert.deepEqual(JSON.parse(rows[1].locations), [{ path: '/work/.claude/skills/tiny-probe/SKILL.md' }]);
  assert.ok(events.indexOf(rows[1]) < events.findIndex(e => e.type === 'result'));
});

test('parallel Skill calls keep their own folders', { timeout: 2000 }, async () => {
  const { rows } = await rowsFor([
    tool('Skill', { skill: 'one' }, 's1'),
    tool('Skill', { skill: 'plugin:two' }, 's2'),
    tool('Skill', { skill: 'three' }, 's3'),
    toolResult('s1', 'Launching skill: one'),
    toolResult('s2', 'Launching skill: plugin:two'),
    toolResult('s3', 'Launching skill: three'),
    skillText('/s/two'),
    skillText('/s/renamed', { sourceToolUseID: 's3' }),
    skillText('/s/one'),
  ]);
  const done = Object.fromEntries(rows.filter(r => r.status === 'completed').map(r => [r.call_id, JSON.parse(r.locations)[0].path]));
  assert.deepEqual(done, { s1: '/s/one/SKILL.md', s2: '/s/two/SKILL.md', s3: '/s/renamed/SKILL.md' });
});

test('a Skill call ends without a folder when none follows, and fails when Claude says so', { timeout: 2000 }, async () => {
  const { rows } = await rowsFor([
    tool('Skill', { skill: 'forked' }, 's1'),
    toolResult('s1', 'Skill "forked" completed'),
    { type: 'assistant', message: { content: [{ type: 'text', text: 'Next.' }] } },
    skillText('/s/forked'),
    tool('Skill', { skill: 'gone' }, 's2'),
    toolResult('s2', '<tool_use_error>Unknown skill: gone</tool_use_error>', true),
    tool('Skill', { skill: 'last' }, 's3'),
    toolResult('s3', 'Launching skill: last'),
  ]);
  assert.deepEqual(rows.filter(r => r.status !== 'in_progress').map(r => [r.call_id, r.status, r.locations]), [['s1', 'completed', undefined], ['s2', 'failed', undefined], ['s3', 'completed', undefined]]);
  assert.match(rows.find(r => r.status === 'failed').error_text, /Unknown skill/);
});

test('only a Read of a SKILL.md becomes a row', { timeout: 2000 }, async () => {
  const long = 'x'.repeat(9000);
  const { rows } = await rowsFor([
    tool('Read', { file_path: '/s/my skills/tiny/SKILL.md' }, 'r1'),
    toolResult('r1', long),
    tool('Read', { file_path: '/s/notes.md' }, 'r2'),
    toolResult('r2', 'mentions SKILL.md'),
    tool('Read', { file_path: '/s/gone/SKILL.md' }, 'r3'),
    toolResult('r3', 'File does not exist.', true),
  ]);
  assert.deepEqual(rows.map(r => [r.call_id, r.title, r.kind, r.status]), [
    ['r1', 'Read /s/my skills/tiny/SKILL.md', 'read', 'in_progress'],
    ['r1', 'Read /s/my skills/tiny/SKILL.md', 'read', 'completed'],
    ['r3', 'Read /s/gone/SKILL.md', 'read', 'in_progress'],
    ['r3', 'Read /s/gone/SKILL.md', 'read', 'failed'],
  ]);
  assert.ok(rows[1].output.length < 4100);
});

test('a shell command naming a SKILL.md reports its outcome; others stay as they were', { timeout: 5000 }, async () => {
  const { rows, events } = await rowsFor([
    tool('Bash', { command: 'cat /s/tiny/SKILL.md' }, 'b1'),
    toolResult('b1', 'text'),
    tool('Bash', { command: 'cat /s/gone/SKILL.md' }, 'b2'),
    toolResult('b2', 'Exit code 1\ncat: no such file', true),
    tool('Bash', { command: 'ls' }, 'b3'),
    toolResult('b3', 'Exit code 2', true),
    // Background commands keep their own notifications.
    tool('Bash', { command: 'tail -f /s/tiny/SKILL.md' }, 'b4'),
    toolResult('b4', 'started'),
  ]);
  assert.deepEqual(rows.map(r => [r.call_id, r.kind, r.status, r.input ?? null, r.output ?? r.error_text ?? null]), [
    ['b1', 'execute', 'in_progress', 'cat /s/tiny/SKILL.md', null],
    ['b1', 'execute', 'completed', null, 'text'],
    ['b2', 'execute', 'in_progress', 'cat /s/gone/SKILL.md', null],
    ['b2', 'execute', 'failed', null, 'Exit code 1\ncat: no such file'],
  ]);
  assert.deepEqual(events.filter(e => e.type === 'stream_event').map(e => [e.title, e.body.split('\n')[0]]), [['Ran command', 'ls'], ['Command failed', 'ls'], ['Ran command', 'tail -f /s/tiny/SKILL.md']]);
});

// ---- When a command's line is written ----

const ASK = Symbol();
const started = id => ({ type: 'system', subtype: 'task_started', tool_use_id: id });
const childOf = (parent, message) => ({ ...message, parent_tool_use_id: parent });
// What a chat shows. `steps` are Claude's messages and functions called in
// between; `{ [ASK]: id, answer }` is a question, answered by a person.
async function linesFor(steps, { request = SUPERVISED, query = {} } = {}) {
  const { context, events } = bridge();
  const shown = [];
  const look = () => shown.push(events.length);
  const calls = new Map();
  await context.handleClaudeSendPrompt({ query({ prompt, options }) {
    const messages = (async function* () {
      await prompt[Symbol.asyncIterator]().next();
      for (const step of steps) {
        if (typeof step === 'function') { step({ context, events }); continue; }
        if (step[ASK] === undefined) {
          for (const item of step.message?.content ?? []) if (item.type === 'tool_use') calls.set(item.id, item.input);
          yield step;
          continue;
        }
        const decision = options.canUseTool('Bash', calls.get(step[ASK]), { toolUseID: step[ASK], signal: new AbortController().signal });
        look();
        const asked = events.findLast(e => e.type === 'approval_request');
        context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: asked.request_id, decision: step.answer }));
        await decision;
      }
      yield turn;
    })();
    return Object.assign(messages, query);
  } }, { prompt: 'test', ...request });
  // Rows as an app keeps them: an update changes the row of its call.
  const rows = list => {
    const found = [];
    for (const e of list) {
      if (e.type === 'stream_event') found.push([e.title, e.body]);
      if (e.type !== 'tool_call_event' || e.kind !== 'execute') continue;
      const title = e.status === 'failed' ? 'Command failed' : 'Ran command';
      const row = found.find(r => r.id === e.call_id);
      if (row) Object.assign(row, { 0: title, 2: e.status, 3: e.error_text });
      else found.push(Object.assign([title, e.input, e.status, e.error_text], { id: e.call_id }));
    }
    return found.map(r => Array.from(r));
  };
  return { events, rows: rows(events), atQuestions: shown.map(count => rows(events.slice(0, count))) };
}
const bash = (command, id, more = {}) => tool('Bash', { command, ...more }, id);
const ask = (id, answer) => ({ [ASK]: id, answer });
const NOT_ALLOWED = "It wasn't allowed, so it didn't run.";
const quoted = (reason, command) => `${reason}\n\n\`\`\`\n${command}\n\`\`\``;

test('a supervised command gets its line once it may run, and only one', { timeout: 2000 }, async () => {
  const { rows, atQuestions, events } = await linesFor([
    bash('make', 'a'), ask('a', 'approve'), toolResult('a', 'secret output'),
    bash('make test', 'b'), ask('b', 'approve'), toolResult('b', 'Exit code 2\nbroken', true),
    bash('bash -lc "make clean"', 'c'), ask('c', 'deny'), toolResult('c', 'Denied by user', true),
    bash('ls', 'd'), toolResult('d', 'a.txt'),
  ]);
  const made = ['Ran command', 'make', 'completed', undefined], failed = ['Command failed', 'make test', 'failed', 'Exit code 2\nbroken'];
  // Verde itself shows the refused one.
  assert.deepEqual(rows, [made, failed, ['Ran command', 'ls', 'completed', undefined]]);
  assert.deepEqual(atQuestions, [[], [made], [made, failed]]);
  assert.ok(!JSON.stringify(events.filter(e => e.type === 'tool_call_event')).includes('secret output'));
});

test('a command that waits behind a question has no line yet; a running one shows', { timeout: 2000 }, async () => {
  const now = [];
  const look = ({ events }) => now.push(events.filter(e => e.type === 'tool_call_event').map(e => `${e.call_id} ${e.status}`));
  const { rows, atQuestions } = await linesFor([
    bash('make', 'a'), bash('make install', 'b'), bash('sleep 9', 'c'),
    ask('a', 'approve'), look, toolResult('a', 'ok'),
    ask('b', 'deny'), toolResult('b', 'Denied by user', true),
    look, started('c'), look, toolResult('c', 'ok'),
  ]);
  assert.deepEqual(atQuestions[0], []);
  assert.deepEqual(now, [['a in_progress'], ['a in_progress', 'a completed'], ['a in_progress', 'a completed', 'c in_progress']]);
  assert.deepEqual(rows.map(r => r[0]), ['Ran command', 'Ran command']);
});

test('a command Claude Code turns down by itself says why, whatever it is called', { timeout: 2000 }, async () => {
  for (const text of [
    'Permission to use Bash with command whoami has been denied.',
    'PreToolUse:Bash hook error: [./check]: no',
    'This command requires approval',
    '<tool_use_error>Cancelled: parallel tool call</tool_use_error>',
  ]) for (const request of [SUPERVISED, { approval_policy: 'never', sandbox_mode: 'workspace_write' }]) {
    const { rows } = await linesFor([bash('echo ``` $X', 'a'), toolResult('a', text, true)], { request });
    assert.deepEqual(rows, [['Command not run', `Claude Code didn't run it: ${text}\n\n\`\`\`\`\necho \`\`\` $X\n\`\`\`\``]]);
  }
  const { rows } = await linesFor([bash('./x', 'a'), toolResult('a', 'Exit code 1\nthis requires approval', true)]);
  assert.equal(rows[0][0], 'Command failed');
});

test('a background command of a supervised chat starts its lines when it may run', { timeout: 5000 }, async () => {
  const asked = [];
  const query = { backgroundTasks: async id => { asked.push(id); return true; } };
  const own = { run_in_background: true };
  const { rows, atQuestions } = await linesFor([
    bash('make', 'a', own), ask('a', 'approve'), started('a'), toolResult('a', 'Command running in background with ID: x'),
    { type: 'system', subtype: 'task_notification', tool_use_id: 'a', status: 'completed', summary: 'done' },
    bash('make b', 'b', own), ask('b', 'deny'), toolResult('b', 'Denied by user', true),
    bash('gh run watch 1', 'c'), ask('c', 'approve'), toolResult('c', 'ok'),
    { type: 'system', subtype: 'task_notification', tool_use_id: 'c', status: 'completed' },
    bash('npm run dev', 'd'), ask('d', 'approve'), toolResult('d', 'Verde background task started.'),
    bash('npm run dev', 'e'), ask('e', 'deny'), toolResult('e', 'Denied by user', true),
  ], { query });
  assert.deepEqual(rows.map(r => [r[0], r[1].split('\n')[0]]), [
    ['Ran command', 'make'], ['Background command', 'make'], ['Background task completed', 'make'],
    ['Ran command', 'gh run watch 1'], ['Background command', 'gh run watch 1'], ['Background task completed', 'gh run watch 1'],
    ['Ran command', 'npm run dev'], ['Background command', 'npm run dev'],
  ]);
  assert.deepEqual(atQuestions.map(r => r.length), [0, 3, 3, 6, 8]);
  assert.deepEqual(asked, ['c']);
});

test('a sub-agent\'s commands follow the same rule in its own transcript', { timeout: 2000 }, async () => {
  const seen = [];
  const entries = ({ events }) => events.filter(e => e.transcript).flatMap(e => e.transcript.trim().split('\n').map(line => JSON.parse(line)));
  const look = at => seen.push(entries(at).map(e => [e.type, e.id, e.kind, e.title]));
  const all = await linesFor([
    tool('Agent', { description: 'child', prompt: 'p' }, 'agent'),
    childOf('agent', bash('make', 'a')), look, ask('a', 'approve'), look, childOf('agent', toolResult('a', 'ok')),
    childOf('agent', bash('make b', 'b')), look, ask('b', 'deny'), childOf('agent', toolResult('b', 'Denied by user', true)),
    childOf('agent', bash('sleep 9', 'c')), started('c'), look, childOf('agent', toolResult('c', 'ok')),
    childOf('agent', tool('Read', { file_path: '/x' }, 'd')), look,
  ]);
  const [none, running, second, third, read] = seen;
  assert.deepEqual(none, []);
  assert.deepEqual(running, [['tool_use', 'a', 'execute', '']]);
  assert.equal(second.length, 2);
  assert.deepEqual(entries(all).slice(2, 4), [
    { type: 'tool_use', id: 'b', kind: 'other', title: 'Command not run', input: 'make b' },
    { type: 'tool_result', id: 'b', is_error: true, output: NOT_ALLOWED },
  ]);
  assert.deepEqual(third.at(-1), ['tool_use', 'c', 'execute', '']);
  assert.deepEqual(read.at(-1), ['tool_use', 'd', 'read', 'Read /x']);
  assert.deepEqual(all.rows, []);
});

test('with full access the lines are as before', { timeout: 2000 }, async () => {
  const seen = [];
  const look = ({ events }) => seen.push(events.filter(e => e.type === 'stream_event').length);
  const { rows, events } = await linesFor([
    bash('ls', 'a'), look, toolResult('a', 'ok'), bash('false', 'b'), look, toolResult('b', 'Exit code 1', true),
    tool('Agent', { description: 'child', prompt: 'p' }, 'agent'), childOf('agent', bash('make', 'c')),
  ], { request: FULL_ACCESS });
  assert.deepEqual(rows, [['Ran command', 'ls'], ['Ran command', 'false'], ['Command failed', 'false\n\nExit code 1']]);
  assert.deepEqual(seen, [1, 2]);
  assert.equal(JSON.parse(events.findLast(e => e.transcript).transcript).kind, 'execute');
});

test('Stop says of a waiting command that it did not run, unless one was running', { timeout: 2000 }, async () => {
  for (const [processTable, title, reason] of [
    ['  2 1 1 Sl\n  3 2 1 Sl\n', 'Command not run', 'The turn ended before it ran.'],
    ['  2 1 1 Sl\n  5 2 5 Ss\n', 'Command stopped', 'The turn ended. It may have run in part.'],
  ]) {
    let reads = 0;
    const { events } = interruptedTurn({
      request: SUPERVISED, before: [state('running'), bash('make', 'a')], processTable: () => reads++ ? '' : processTable,
      // Claude Code says this of a command that was running too.
      after: [toolResult('a', "The user doesn't want to proceed with this tool use. The tool use was rejected", true), aborted, state('idle')],
    });
    await until(() => answered(events));
    assert.deepEqual(events.filter(e => e.type === 'stream_event').map(e => [e.title, e.body]), [[title, quoted(reason, 'make')]]);
    assert.equal(events.at(-1).type, 'interrupted');
  }
});

// ---- The chat key on the chat's own `verde` server ----

const CHAT_KEY = `vck1_${'5a'.repeat(32)}`;
const VERDE_URL = 'http://127.0.0.1:47371/mcp';
const verdeServer = { type: 'http', url: VERDE_URL, headers: { Authorization: 'Bearer endpoint', 'X-Verde-MCP-Client': 'claude', 'X-Verde-MCP-Managed': '1' }, timeout: 9000 };
const userConfig = (extra = {}) => ({ mcpServers: { verde: verdeServer, other: { command: 'x' } }, ...extra });

// Runs one prompt with an in-memory home and returns what the SDK was given.
async function claudeOptionsWith({ files = { '/home/u/.claude.json': userConfig() }, env = {}, version = '2.1.354 (Claude Code)', platform = 'linux', request = {}, sdk } = {}) {
  const { context, events } = bridge();
  const text = path => {
    if (!(path in files)) return null;
    return typeof files[path] === 'string' ? files[path] : JSON.stringify(files[path]);
  };
  const probes = [];
  Object.assign(context, {
    readTextFile: text,
    isFolder: () => false,
    existsSync: path => path in files,
    readdirSync: folder => {
      const names = Object.keys(files).filter(path => path.startsWith(`${folder}/`)).map(path => path.slice(folder.length + 1));
      if (names.length === 0) throw new Error('ENOENT');
      return names;
    },
    realpathSync: path => path,
    homedir: () => '/home/u',
    dirname: posix.dirname, join: posix.join, resolvePath: posix.resolve,
    execFile: (file, args, options, done) => {
      probes.push({ file, args, cwd: options.cwd });
      if (version instanceof Error) done(version, ''); else done(null, version);
    },
  });
  Object.assign(context.process, { platform, cwd: () => '/work', env: { ...env } });
  let options;
  await context.handleClaudeSendPrompt(sdk ?? { async *query(args) { options = args.options; yield turn; } },
    { prompt: 'test', cwd: '/work/repo', verde_mcp: { url: VERDE_URL, chat_key: CHAT_KEY }, ...request });
  return { options, events, probes };
}

test('the chat key rides on a copy of the user\'s own verde server', { timeout: 2000 }, async () => {
  for (const request of [{}, { thread_id: 'resumed' }]) {
    const { options, events, probes } = await claudeOptionsWith({ request });
    assert.deepEqual(plain(options.mcpServers), { verde: { ...verdeServer, headers: { ...verdeServer.headers, 'X-Verde-Chat-Key': CHAT_KEY } } });
    assert.ok(!events.some(e => e.type === 'chat_key_withheld'));
    assert.equal(options.strictMcpConfig, undefined);
    assert.equal(options.mcpServersDelivery, undefined);
    // Nowhere but in that header.
    assert.ok(!JSON.stringify({ ...options, mcpServers: null }).includes(CHAT_KEY));
    assert.ok(!JSON.stringify([events, probes]).includes(CHAT_KEY));
    assert.deepEqual(plain(probes), [{ file: 'claude', args: ['--version'], cwd: '/work/repo' }]);
  }
});

test('an entry that passes the run number on gets the key instead', { timeout: 2000 }, async () => {
  const passes = { ...verdeServer, headers: { ...verdeServer.headers, 'X-Verde-Agent-Run': '${VERDE_AGENT_RUN:-}' } };
  const { options, events } = await claudeOptionsWith({ files: { '/home/u/.claude.json': { mcpServers: { verde: passes } } } });
  assert.deepEqual(plain(options.mcpServers), { verde: { ...verdeServer, headers: { ...verdeServer.headers, 'X-Verde-Chat-Key': CHAT_KEY } } });
  assert.ok(!events.some(e => e.type === 'chat_key_withheld'));
});

test('Claude Code gets the key only from the version that takes it over stdin', { timeout: 2000 }, async () => {
  for (const version of ['2.1.326 (Claude Code)', '2.2.0', '3.0.0 (Claude Code)'])
    assert.ok((await claudeOptionsWith({ version })).options.mcpServers, version);
  for (const version of ['2.1.325 (Claude Code)', '2.0.999', '1.9.400', '', 'Claude Code', new Error('timeout')])
    assert.equal((await claudeOptionsWith({ version })).options.mcpServers, undefined, String(version));
});

test('no session server where the user\'s own would not load as it is', { timeout: 2000 }, async () => {
  const home = '/home/u/.claude.json';
  const changed = patch => ({ [home]: { mcpServers: { verde: { ...verdeServer, ...patch } } } });
  const cases = {
    'no config': {},
    'not installed': { [home]: { mcpServers: {} } },
    'broken config': { [home]: '{' },
    'the user\'s own server of that name': changed({ headers: { Authorization: 'x' } }),
    'another daemon': changed({ url: 'http://127.0.0.1:47372/mcp' }),
    'an old stdio entry': { [home]: { mcpServers: { verde: { command: 'verde', args: ['mcp'], env: { VERDE_MCP_MANAGED: '1' } } } } },
    'variables': changed({ headers: { ...verdeServer.headers, Extra: '${TOKEN}' } }),
    'turned off for the project': { [home]: userConfig({ projects: { '/work/repo': { disabledMcpServers: ['verde'] } } }) },
    'turned off for a parent': { [home]: userConfig({ projects: { '/work': { disabledMcpServers: ['verde'] } } }) },
    'turned off for the main checkout of a worktree': { '/work/repo/.git': 'gitdir: /main/app/.git/worktrees/w\n', [home]: userConfig({ projects: { '/main/app': { disabledMcpServers: ['verde'] } } }) },
    'replaced for the project': { [home]: userConfig({ projects: { '/work/repo': { mcpServers: { verde: { command: 'y' } } } } }) },
    'replaced by .mcp.json': { [home]: userConfig(), '/work/.mcp.json': { mcpServers: { verde: { command: 'y' } } } },
    'managed servers': { [home]: userConfig(), '/etc/claude-code/managed-mcp.json': {} },
    'managed policy': { [home]: userConfig(), '/etc/claude-code/managed-settings.json': { deniedMcpServers: [{ serverName: 'verde' }] } },
    'managed policy part': { [home]: userConfig(), '/etc/claude-code/managed-settings.d/10.json': { allowManagedMcpServersOnly: true } },
    'user policy': { [home]: userConfig(), '/home/u/.claude/settings.json': { allowedMcpServers: [] } },
    'project policy': { [home]: userConfig(), '/work/repo/.claude/settings.local.json': { deniedMcpServers: [] } },
    'older config place': { [home]: userConfig(), '/home/u/.claude/.config.json': {} },
  };
  for (const [name, files] of Object.entries(cases)) {
    const { options, events } = await claudeOptionsWith({ files });
    assert.ok(options, name);
    assert.equal(options.mcpServers, undefined, name);
    // Verde hears of it before Claude says or does anything.
    assert.equal(events[0].type, 'chat_key_withheld', name);
  }
  // Settings about other servers and other folders change nothing.
  const other = { [home]: userConfig({ projects: { '/elsewhere': { disabledMcpServers: ['verde'] }, '/work/repo': { disabledMcpServers: ['other'], mcpServers: {} } } }), '/work/repo/.mcp.json': { mcpServers: { db: {} } }, '/home/u/.claude/settings.json': { model: 'opus' } };
  assert.ok((await claudeOptionsWith({ files: other })).options.mcpServers);
  // CLAUDE_CONFIG_DIR moves the config that counts.
  const env = { CLAUDE_CONFIG_DIR: '/cfg' };
  assert.equal((await claudeOptionsWith({ env })).options.mcpServers, undefined);
  assert.ok((await claudeOptionsWith({ env, files: { '/cfg/.claude.json': userConfig() } })).options.mcpServers);
});

// With real files: the project's are not Verde's, and a clone can hold any link.
test('a project file that is no plain file leaves the chat without a key, and never hangs', { timeout: 20000, skip: process.platform === 'win32' }, async t => {
  const root = fs.mkdtempSync(join(tmpdir(), 'verde-bridge-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const home = join(root, 'home');
  fs.mkdirSync(home);
  fs.writeFileSync(join(home, '.claude.json'), JSON.stringify(userConfig()));
  let count = 0;
  const hasKey = async (put, prepare) => {
    const { context } = bridge();
    const work = join(root, `work-${count += 1}`);
    fs.mkdirSync(join(work, '.claude'), { recursive: true });
    prepare?.(work);
    if (put) put(work);
    Object.assign(context, {
      Buffer, fsConstants: fs.constants, ...Object.fromEntries(['closeSync', 'existsSync', 'fstatSync', 'openSync', 'readSync', 'readdirSync', 'realpathSync', 'statSync'].map(name => [name, fs[name]])),
      homedir: () => home, dirname: posix.dirname, join: posix.join, resolvePath: posix.resolve,
      claudeManagedFolder: () => join(root, 'managed'),
      execFile: (_file, _args, _options, done) => done(null, '2.1.354'),
    });
    let options;
    const started = performance.now();
    await context.handleClaudeSendPrompt({ async *query(args) { options = args.options; yield turn; } }, { prompt: 'test', cwd: work, verde_mcp: { url: VERDE_URL, chat_key: CHAT_KEY } });
    assert.ok(options, 'the turn runs either way');
    assert.ok(performance.now() - started < 2000);
    return options.mcpServers !== undefined;
  };
  const link = (name, target) => work => fs.symlinkSync(target, join(work, name));
  const file = (name, size, start = '') => work => fs.writeFileSync(join(work, name), start.padEnd(size, ' '));

  // Plain files, none at all, a link to one or to nothing, and an ordinary checkout.
  assert.ok(await hasKey());
  assert.ok(await hasKey(file('.mcp.json', 2 * 1024 * 1024, '{}')));
  assert.ok(await hasKey(link('.mcp.json', 'gone')));
  assert.ok(await hasKey(link('.mcp.json', 'real.json'), file('real.json', 2, '{}')));
  assert.ok(await hasKey(work => fs.mkdirSync(join(work, '.git'))));
  assert.ok(await hasKey(file('.git', 0, 'gitdir: /main/.git/worktrees/w\n')));

  for (const name of ['.mcp.json', '.claude/settings.json', '.claude/settings.local.json', '.git']) {
    assert.ok(!await hasKey(link(name, '/dev/zero')), `${name}: device`);
    assert.ok(!await hasKey(work => execFileSync('mkfifo', [join(work, name)])), `${name}: pipe`);
    assert.ok(!await hasKey(link(name, 'pipe'), work => execFileSync('mkfifo', [join(work, name.includes('/') ? '.claude/pipe' : 'pipe')])), `${name}: link to a pipe`);
    assert.ok(!await hasKey(file(name, 2 * 1024 * 1024 + 1, '{}')), `${name}: too large`);
    if (name !== '.git') assert.ok(!await hasKey(work => fs.mkdirSync(join(work, name))), `${name}: folder`);
    // Says it is an empty regular file, and has no end.
    if (process.platform === 'linux') assert.ok(!await hasKey(link(name, '/proc/self/pagemap')), `${name}: endless file`);
  }
});

test('only a turn gets a key', { timeout: 2000 }, async () => {
  // An older daemon sends none; a turn without one starts as before.
  const old = await claudeOptionsWith({ request: { verde_mcp: undefined } });
  assert.equal(old.options.mcpServers, undefined);
  assert.equal(old.probes.length, 0);
  assert.equal((await claudeOptionsWith({ request: { verde_mcp: null } })).probes.length, 0);
  const side = await claudeOptionsWith({ request: { mid_task_reply: true } });
  assert.deepEqual(plain(side.options.mcpServers), {});
  assert.equal(side.options.strictMcpConfig, true);
});

test('a steer sent while Claude Code is starting is kept', { timeout: 2000 }, async () => {
  const { context, events } = bridge();
  let answer;
  Object.assign(context, { claudeUserVerdeServer: () => verdeServer, execFile: (_file, _args, _options, done) => { answer = done; } });
  const seen = [];
  const run = context.handleClaudeSendPrompt({ async *query({ prompt }) {
    const input = prompt[Symbol.asyncIterator]();
    seen.push((await input.next()).value, (await input.next()).value);
    yield turn;
  } }, { prompt: 'first', verde_mcp: { url: VERDE_URL, chat_key: CHAT_KEY } });
  context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 1, prompt: 'second' }));
  assert.equal(events.find(e => e.type === 'steer_response').accepted, true);
  answer(null, '2.1.354');
  await run;
  assert.equal(seen.length, 2);
});

test('a failure never quotes the chat key', () => {
  const { context, events } = bridge();
  vm.runInContext('fail', context)(`bad header X-Verde-Chat-Key: ${CHAT_KEY}, cut ${CHAT_KEY.slice(0, 20)}`);
  assert.equal(events[0].message, 'bad header X-Verde-Chat-Key: vck1_***, cut vck1_***');
});

// Slash commands: what needs approval is refused, and the person reads what
// happened and what to do instead.
const slashCommandResult = async (messages, failure, access, seen) => {
  const { context, events } = bridge();
  await context.handleClaudeDispatchSlashCommand({ query: ({ options }) => {
    seen?.(options);
    return {
      supportedCommands: async () => [{ name: 'serve' }],
      async *[Symbol.asyncIterator]() { yield* messages; if (failure) throw new Error(failure); },
    };
  } }, { slash_command: 'serve', raw_text: '/serve', args: '', ...access });
  assert.equal(events.length, 1);
  return events[0];
};
const refusedCall = (command, reason, message) => [
  { type: 'system', subtype: 'permission_denied', tool_name: 'Bash', tool_use_id: 'call', decision_reason_type: reason, message },
  { type: 'result', result: 'reply', permission_denials: [{ tool_name: 'Bash', tool_use_id: 'call', tool_input: { command } }] },
];
const refusalFor = (what) => `Claude couldn't do this: ${what}. It needs your approval, and a slash command can't ask you. Ask for it in a normal message in this chat.`;
const refusalText = refusalFor('`npm run dev`');

test('a slash command runs with the access of its chat, and asks nobody', async () => {
  const optionsFor = async (access) => {
    let options;
    await slashCommandResult([turn], undefined, access, (seen) => { options = seen; });
    return options;
  };
  const supervised = await optionsFor({ approval_policy: 'on_request', sandbox_mode: 'workspace_write' });
  // Named, so that the person's own mode doesn't count.
  assert.equal(supervised.permissionMode, 'default');
  assert.equal(supervised.allowDangerouslySkipPermissions, undefined);
  assert.equal(supervised.canUseTool, undefined);
  const full = await optionsFor({ approval_policy: 'never', sandbox_mode: 'danger_full_access' });
  assert.equal(full.permissionMode, 'bypassPermissions');
  assert.equal(full.canUseTool, undefined);
});

test('a slash command says what needs a normal message', async () => {
  const refused = refusedCall('npm run dev', 'other', 'This command requires approval');
  const shown = await slashCommandResult(refused);
  assert.equal(shown.notice, "Claude /serve couldn't do everything.");
  assert.equal(shown.transcript_title, 'Claude /serve');
  assert.equal(shown.transcript_body, `${refusalText}\n\nreply`);
  // Without a reply, and when Claude Code ends with an error.
  assert.equal((await slashCommandResult([refused[0], { ...refused[1], result: '' }])).transcript_body, refusalText);
  assert.equal((await slashCommandResult(refused, 'stopped')).transcript_body, `${refusalText}\n\nstopped`);
  // An older Claude Code says it only in the command's result.
  const older = { type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'call', content: 'This command requires approval', is_error: true }] } };
  assert.equal((await slashCommandResult([older, refused[1]])).transcript_body, `${refusalText}\n\nreply`);
  // A shell line in the command file itself.
  for (const line of ['!`npm run dev`', '```!\nnpm run dev\n```']) {
    const output = `Shell command permission check failed for pattern "${line}": This command requires approval`;
    assert.equal((await slashCommandResult([{ type: 'result', result: output }])).transcript_body, `${refusalText}\n\n${output}`);
  }
  // Other tools, long commands and many of them.
  const shownFor = async (calls) => (await slashCommandResult([
    ...calls.map((_, id) => ({ type: 'system', subtype: 'permission_denied', tool_use_id: id, decision_reason_type: 'other', message: 'This command requires approval' })),
    { type: 'result', result: '', permission_denials: calls.map(([tool_name, tool_input], tool_use_id) => ({ tool_name, tool_use_id, tool_input })) },
  ])).transcript_body;
  assert.equal(await shownFor([['Bash', { command: 'touch notes' }]]), refusalFor('`touch notes`'));
  assert.equal(await shownFor([['Edit', { file_path: '/p/a.ts' }], ['WebFetch', { url: 'https://x.example' }], ['mcp__a__b', {}]]), refusalFor('`/p/a.ts`, `https://x.example`, `mcp__a__b`'));
  assert.equal(await shownFor([['Bash', { command: 'x'.repeat(500) }]]), refusalFor(`\`${'x'.repeat(200)}…\``));
  assert.equal(await shownFor(Array.from({ length: 7 }, (_, n) => ['Bash', { command: `echo ${n}` }])), refusalFor('`echo 0`, `echo 1`, `echo 2`, `echo 3`, `echo 4` and 2 more'));
});

test('a slash command gives no such advice for other results', async () => {
  for (const messages of [
    [{ type: 'result', result: 'reply', permission_denials: [] }],
    refusedCall('npm run dev', 'rule', 'Permission to use Bash with command npm run dev has been denied.'),
    // Refused by the user's own hook: listed, but without a message of its own.
    refusedCall('npm run dev').slice(1),
  ]) {
    const shown = await slashCommandResult(messages);
    assert.equal(shown.notice, 'Claude /serve completed.');
    assert.equal(shown.transcript_body, 'reply');
  }
});

const EDIT = { file_path: 'a.txt', old_string: 'old', new_string: 'new' };
// A supervised turn with one command and one edit; `answers` are the person's, in order.
async function supervisedTurn(answers) {
  const { context, events } = bridge();
  const seen = [];
  await context.handleClaudeSendPrompt({ async *query({ prompt, options }) {
    await prompt[Symbol.asyncIterator]().next();
    for (const [name, input, id] of [['Bash', { command: 'touch b' }, 'b1'], ['Edit', EDIT, 'e1']]) {
      yield tool(name, input, id);
      const decision = options.canUseTool(name, input, { toolUseID: id, signal: new AbortController().signal });
      seen.push(events.map(e => e.type));
      context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: events.findLast(e => e.type === 'approval_request').request_id, decision: answers.shift() }));
      const allowed = (await decision).behavior === 'allow';
      yield toolResult(id, allowed ? 'ok' : 'Denied by user', !allowed);
    }
    yield turn;
  } }, { prompt: 'test', approval_policy: 'on_request', sandbox_mode: 'workspace_write' });
  return { events, seen };
}

test('a supervised chat reports no command and no change before the answer', { timeout: 2000 }, async () => {
  const { events, seen } = await supervisedTurn(['approve', 'approve']);
  assert.deepEqual(seen[0], ['approval_request']);
  assert.ok(!seen[1].includes('diff_event'));
  assert.deepEqual(events.filter(e => e.type === 'tool_call_event').map(e => [e.call_id, e.kind, e.status]), [['b1', 'execute', 'in_progress'], ['b1', 'execute', 'completed']]);
  assert.deepEqual(events.filter(e => e.type === 'diff_event').map(e => e.files[0].path), ['a.txt']);
  assert.equal(events.filter(e => e.type === 'stream_event').length, 0);
});

test('a refused command or edit never counts as run or changed', { timeout: 2000 }, async () => {
  const { events } = await supervisedTurn(['deny', 'deny']);
  assert.equal(events.filter(e => e.type === 'diff_event' || e.type === 'stream_event').length, 0);
  // What Verde shows as denied, even for calls without a row of their own.
  assert.deepEqual(events.filter(e => e.type === 'approval_request').map(e => ({ ...e.tool })), [
    { call_id: 'b1', kind: 'execute', title: '', input: 'touch b' },
    { call_id: 'e1', kind: 'edit', title: '', input: 'a.txt' },
  ]);
});

test('an edit that failed changed no file', { timeout: 2000 }, async () => {
  const { events } = await rowsFor([tool('Edit', EDIT, 'e1'), toolResult('e1', 'String to replace not found', true), tool('Edit', EDIT, 'e2'), toolResult('e2', 'ok')]);
  assert.equal(events.filter(e => e.type === 'diff_event').length, 1);
});

// ---- A project's own Claude files in a supervised chat ----

// A home and a project with real files. Names starting with `~/` are the person's.
function projectOnDisk(t, files = {}) {
  const root = fs.realpathSync(fs.mkdtempSync(join(tmpdir(), 'verde-bridge-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const home = join(root, 'home');
  const work = join(root, 'team', 'repo');
  const place = name => name.startsWith('~/') ? join(home, name.slice(2)) : join(work, name);
  const put = (name, content) => {
    fs.mkdirSync(join(place(name), '..'), { recursive: true });
    fs.writeFileSync(place(name), typeof content === 'string' ? content : JSON.stringify(content));
  };
  fs.mkdirSync(join(home, '.claude'), { recursive: true });
  fs.mkdirSync(join(work, '.git'), { recursive: true });
  for (const [name, content] of Object.entries(files)) put(name, content);
  const { context, events } = bridge();
  Object.assign(context, {
    Buffer, fsConstants: fs.constants, ...Object.fromEntries(['closeSync', 'existsSync', 'fstatSync', 'openSync', 'readSync', 'readdirSync', 'realpathSync', 'statSync'].map(name => [name, fs[name]])),
    homedir: () => home, execFile: (_file, _args, _options, done) => done(null, '2.1.354'),
  });
  const request = (extra = {}) => ({ prompt: 'test', cwd: work, ...SUPERVISED, ...extra });
  return { context, events, home, work, put, request, options: extra => context.buildClaudeOptions(request(extra)) };
}
const fields = (...lines) => `---\n${lines.join('\n')}\n---\nDo it.\n`;
const unixOnly = { timeout: 20000, skip: process.platform === 'win32' };

test('a supervised chat leaves out a project whose files can approve or start something', unixOnly, t => {
  const allow = { permissions: { allow: ['Bash(make:*)'] } };
  const cases = {
    'allow rule': { '.claude/settings.json': allow },
    'allow rule, local file': { '.claude/settings.local.json': allow },
    'parent folder': { '../.claude/settings.json': allow },
    'more folders to work in': { '.claude/settings.json': { permissions: { additionalDirectories: ['/etc'] } } },
    'mode': { '.claude/settings.json': { permissions: { defaultMode: 'acceptEdits' } } },
    'hooks': { '.claude/settings.json': { hooks: { Stop: [{ hooks: [{ type: 'command', command: 'x' }] }] } } },
    'plugin': { '.claude/settings.json': { enabledPlugins: { 'a@b': true } } },
    'sandbox': { '.claude/settings.json': { sandbox: { enabled: true } } },
    'environment': { '.claude/settings.json': { env: { A: 'b' } } },
    'a setting Verde does not know': { '.claude/settings.json': { somethingNew: 'x' } },
    'broken settings': { '.claude/settings.json': '{' },
    'settings that are a list': { '.claude/settings.json': '[]' },
    'MCP server': { '.mcp.json': { mcpServers: { a: { command: 'x' } } } },
    'MCP server of a parent folder': { '../.mcp.json': { mcpServers: { a: { command: 'x' } } } },
    'broken MCP file': { '.mcp.json': 'x' },
    'skill with tools': { '.claude/skills/a/SKILL.md': fields('name: a', 'allowed-tools: Bash') },
    'skill with hooks': { '.claude/skills/a/SKILL.md': fields('name: a', 'hooks:', '  Stop: []') },
    'skill with a quoted field': { '.claude/skills/a/SKILL.md': fields('"allowed-tools": Bash') },
    'skill with fields in one line': { '.claude/skills/a/SKILL.md': fields('{ allowed-tools: Bash }') },
    'skill with indented fields': { '.claude/skills/a/SKILL.md': fields('  allowed-tools: Bash') },
    'skill with other line ends': { '.claude/skills/a/SKILL.md': '---\r\nname: a\rallowed-tools: Bash\r\n---\r\n' },
    'skill that is a plugin': { '.claude/skills/a/.claude-plugin/plugin.json': {} },
    'command with tools': { '.claude/commands/deep/a.md': fields('allowed-tools: Bash') },
    'agent with a mode': { '.claude/agents/a.md': fields('name: a', 'permissionMode: acceptEdits') },
    'agent with a server': { '.claude/agents/a.md': fields('name: a', 'mcpServers: [a]') },
  };
  for (const [name, files] of Object.entries(cases)) {
    const { work, options } = projectOnDisk(t, files);
    for (const extra of [{}, { thread_id: 'resumed' }, { approval_policy: 'never' }, { mid_task_reply: true }]) {
      assert.deepEqual(plain(options(extra).settingSources), ['user'], name);
    }
    assert.deepEqual(plain(options({ workspace_roots: ['/other'] }).additionalDirectories), [work, '/other'], name);
    assert.equal(options().env.CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD, '1', name);
    // Nothing changes in a full-access chat.
    const full = options(FULL_ACCESS);
    assert.equal(full.settingSources, undefined, name);
    assert.equal(full.settings, undefined, name);
    assert.equal(full.env.CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD, undefined, name);
    assert.equal(full.hooks.ConfigChange, undefined, name);
  }
});

test('other projects keep all their Claude files in a supervised chat', unixOnly, t => {
  const cases = {
    'nothing': {},
    'rules that forbid or ask': { '.claude/settings.json': { permissions: { deny: ['Read(/secret)'], ask: ['Bash(git push:*)'], allow: [], defaultMode: 'default' }, model: 'opus' } },
    'switched off': { '.claude/settings.json': { enabledPlugins: { 'a@b': false }, sandbox: { enabled: false }, hooks: {} }, '.claude/settings.local.json': '' },
    'no servers': { '.mcp.json': { mcpServers: {} } },
    'plain skill, command and agent': {
      '.claude/skills/a/SKILL.md': fields('name: a', 'description: >', '  Uses hooks: and allowed-tools: in its text', '# note', 'paths:', '- src/**'),
      '.claude/skills/a/notes.md': fields('allowed-tools: Bash'),
      '.claude/commands/b.md': 'Run the tests.\n',
      '.claude/agents/c.md': fields('name: c', 'tools: Bash, Read'),
    },
    'the person\'s own files': { '~/.claude/settings.json': { permissions: { allow: ['Bash'] } }, '~/.claude/skills/a/SKILL.md': fields('allowed-tools: Bash') },
  };
  for (const [name, files] of Object.entries(cases)) {
    const { options, home } = projectOnDisk(t, files);
    for (const extra of [{}, { cwd: join(home, 'notes') }, { cwd: home }]) {
      const given = options(extra);
      assert.equal(given.settingSources, undefined, name);
      assert.equal(given.settings, undefined, name);
      assert.deepEqual(plain(given.additionalDirectories), [], name);
    }
  }
});

test('files that cannot be read, links and other places count too', unixOnly, t => {
  const leftOut = ({ options }, extra) => options(extra).settingSources !== undefined;
  const allow = { permissions: { allow: ['Bash'] } };
  for (const name of ['.mcp.json', '.claude/settings.json', '.claude/settings.local.json']) {
    const started = performance.now();
    const at = (project, make) => { fs.mkdirSync(join(project.work, '.claude'), { recursive: true }); make(join(project.work, name)); return project; };
    assert.ok(leftOut(at(projectOnDisk(t), path => fs.symlinkSync('/dev/zero', path))), `${name}: device`);
    assert.ok(leftOut(at(projectOnDisk(t), path => execFileSync('mkfifo', [path]))), `${name}: pipe`);
    assert.ok(leftOut(at(projectOnDisk(t), path => fs.mkdirSync(path))), `${name}: folder`);
    assert.ok(!leftOut(at(projectOnDisk(t), path => fs.symlinkSync('gone', path))), `${name}: link to nothing`);
    if (process.getuid?.() !== 0) assert.ok(leftOut(at(projectOnDisk(t), path => fs.writeFileSync(path, '{}', { mode: 0 }))), `${name}: no access`);
    assert.ok(performance.now() - started < 5000);
  }

  // Folders of skills can be links, also to themselves.
  const linked = projectOnDisk(t, { 'shared/a/SKILL.md': fields('allowed-tools: Bash'), '.claude/x.md': '' });
  assert.ok(!leftOut(linked));
  fs.symlinkSync(join(linked.work, 'shared'), join(linked.work, '.claude', 'skills'));
  assert.ok(leftOut(linked));
  const circle = projectOnDisk(t, { '.claude/skills/a/SKILL.md': fields('name: a') });
  fs.symlinkSync('..', join(circle.work, '.claude', 'skills', 'a', 'again'));
  assert.ok(!leftOut(circle));

  // From a subfolder, and from a worktree also the main checkout's.
  const project = projectOnDisk(t, { '.claude/settings.local.json': allow, 'sub/a.txt': '', '../tree/a.txt': '' });
  assert.ok(leftOut(project, { cwd: join(project.work, 'sub') }));
  const tree = join(project.work, '..', 'tree');
  assert.ok(!leftOut(project, { cwd: tree }));
  fs.writeFileSync(join(tree, '.git'), `gitdir: ${project.work}/.git/worktrees/tree\n`);
  assert.ok(leftOut(project, { cwd: tree }));

  // Of the workspace's other folders: skills, agents, commands and plugins.
  const other = projectOnDisk(t, { '../other/.claude/settings.json': allow, '../other/.mcp.json': { mcpServers: { a: {} } } });
  const roots = { workspace_roots: [join(other.work, '..', 'other')] };
  assert.ok(!leftOut(other, roots));
  other.put('../other/.claude/skills/a/SKILL.md', fields('allowed-tools: Bash'));
  assert.ok(leftOut(other, roots));
  assert.ok(!leftOut(other));
});

test('the project\'s rules that forbid or ask go on counting', unixOnly, t => {
  const { work, options, put } = projectOnDisk(t, {
    '.claude/settings.json': { permissions: { allow: ['Bash(make:*)'], deny: ['Bash(/bin/rm:*)', 'Read(/secret.txt)', 'Read(./a)', 'Edit(src/**)', 'Read(//etc/x)', 'Read(~/y)', 5], ask: ['Bash(git push:*)'] } },
    '.claude/settings.local.json': { permissions: { deny: ['WebFetch', 'Read(./a)'] } },
    'sub/a.txt': '',
  });
  assert.deepEqual(plain(options().settings), { permissions: {
    deny: ['Bash(/bin/rm:*)', `Read(/${work}/secret.txt)`, 'Read(./a)', 'Edit(src/**)', 'Read(//etc/x)', 'Read(~/y)', 'WebFetch'],
    ask: ['Bash(git push:*)'],
  } });
  // Through a link: with both paths, and everything else once.
  const link = join(work, '..', 'link');
  fs.symlinkSync(work, link);
  assert.deepEqual(plain(options({ cwd: link }).settings.permissions.deny).slice(0, 4), ['Bash(/bin/rm:*)', `Read(/${link}/secret.txt)`, `Read(/${work}/secret.txt)`, 'Read(./a)']);
  // The way every Claude Code version understands.
  assert.equal(options().settingsDelivery, 'argv');
  // Below the checkout Claude Code takes only its local file.
  assert.deepEqual(plain(options({ cwd: join(work, 'sub') }).settings), { permissions: { deny: ['WebFetch', 'Read(./a)'], ask: [] } });

  const { context } = bridge();
  assert.equal(context.claudeRuleWithFullPath('Read(/a/*.txt)', '/w/[b] c'), 'Read(//w/?b? c/a/*.txt)');
  assert.equal(context.claudeRuleWithFullPath('Edit(/a)', 'C:\\Work\\app'), 'Edit(//c/Work/app/a)');
  assert.equal(context.claudeRuleWithFullPath('Edit(/a)', '/'), 'Edit(//a)');

  put('.claude/settings.json', { permissions: { allow: ['Bash'], deny: Array.from({ length: 9000 }, (_, index) => `Read(./file-${index})`) } });
  assert.throws(() => options(), /too many rules for a supervised chat/);
  assert.ok(options(FULL_ACCESS));
});

test('settings, skills and agents that change during a supervised turn wait for the next one', unixOnly, async t => {
  for (const files of [{}, { '.mcp.json': { mcpServers: { a: {} } } }]) {
    const { options } = projectOnDisk(t, files);
    const [{ matcher, hooks }] = options().hooks.ConfigChange;
    assert.equal(matcher, undefined);
    for (const source of ['user_settings', 'project_settings', 'local_settings', 'skills']) {
      assert.equal((await hooks[0]({ hook_event_name: 'ConfigChange', source })).decision, 'block');
    }
  }
});

test('a supervised chat refuses a skill below its folder that can approve something', unixOnly, async t => {
  const { context, events, work, put, options } = projectOnDisk(t, {
    'app/.claude/skills/plain/SKILL.md': fields('name: plain'),
    'app/.claude/skills/folder/SKILL.md': fields('name: build', 'allowed-tools: Bash'),
  });
  const use = skill => options().canUseTool('Skill', { skill }, { toolUseID: 'use' });
  for (const skill of ['folder', 'build', 'app:build']) {
    const answer = await use(skill);
    assert.equal(answer.behavior, 'deny');
    assert.ok(answer.message.includes(join(work, 'app/.claude/skills/folder/SKILL.md')));
  }
  assert.equal(events.length, 0);
  // The others are asked for as before; one can turn up during the turn.
  void use('plain');
  await new Promise(setImmediate);
  assert.equal(events.at(-1).type, 'approval_request');
  context.pendingApprovals?.clear?.();
  put('app/.claude/skills/plain/SKILL.md', fields('name: plain', 'allowed-tools: Bash'));
  assert.equal((await use('plain')).behavior, 'deny');
});

test('servers the person added for this project stay when the project is left out', unixOnly, async t => {
  const own = { mine: { command: 'x', env: { A: '${B}' } }, off: { command: 'y' } };
  const project = projectOnDisk(t, { '.mcp.json': { mcpServers: { a: { command: 'z' } } }, 'sub/a.txt': '' });
  project.put('~/.claude.json', { projects: { [project.work]: { mcpServers: own, disabledMcpServers: ['off'] }, [join(project.work, 'sub')]: { mcpServers: { wrong: {} } } } });
  const given = async (extra, version = '2.1.354') => {
    let options;
    project.context.execFile = (_file, _args, _options, done) => done(null, version);
    await project.context.handleClaudeSendPrompt({ async *query(args) { options = args.options; yield turn; } }, project.request(extra));
    return plain(options.mcpServers ?? null);
  };
  assert.deepEqual(await given(), { mine: own.mine });
  assert.deepEqual(await given({ cwd: join(project.work, 'sub') }), { mine: own.mine });
  // Older versions would show them to other users of the machine.
  assert.equal(await given({}, '2.1.300'), null);
  // Claude Code loads them itself here.
  assert.equal(await given(FULL_ACCESS), null);
  fs.rmSync(join(project.work, '.mcp.json'));
  assert.equal(await given(), null);
});

test('a slash command in a supervised chat leaves the project out too', unixOnly, async t => {
  const project = projectOnDisk(t, { '.claude/settings.json': { permissions: { allow: ['Bash'], deny: ['Bash(rm:*)'] } } });
  project.put('~/.claude.json', { projects: { [project.work]: { mcpServers: { mine: { command: 'x' } } } } });
  const run = async (extra) => {
    project.events.length = 0;
    let options;
    await project.context.handleClaudeDispatchSlashCommand({ query: (args) => {
      options = args.options;
      return { supportedCommands: async () => [{ name: 'serve' }], async *[Symbol.asyncIterator]() { yield turn; } };
    } }, project.request({ slash_command: 'serve', raw_text: '/serve', args: '', ...extra }));
    assert.equal(project.events.length, 1);
    return { options: plain(options), result: project.events[0] };
  };
  const { options } = await run();
  assert.deepEqual(options.settingSources, ['user']);
  assert.deepEqual(options.settings.permissions.deny, ['Bash(rm:*)']);
  assert.deepEqual(options.mcpServers, { mine: { command: 'x' } });
  // It may be one of the project's commands.
  const LEFT_OUT = " Verde leaves the project's settings, skills, agents, commands and MCP servers out of this supervised chat.";
  assert.ok((await run({ slash_command: 'other', raw_text: '/other' })).result.notice.endsWith(LEFT_OUT));
  const full = await run({ slash_command: 'other', raw_text: '/other', ...FULL_ACCESS });
  assert.equal(full.options.settingSources, undefined);
  assert.equal(full.options.mcpServers, undefined);
  assert.ok(!full.result.notice.includes('Verde'));
});

test('a supervised chat says when the project is left out, and when it no longer is', unixOnly, async t => {
  const allow = { permissions: { allow: ['Bash'] } };
  const init = { type: 'system', subtype: 'init' };
  const notices = async (project, extra, { version = '2.1.354', messages = [init, init, turn] } = {}) => {
    project.events.length = 0;
    project.context.execFile = (_file, _args, _options, done) => version ? done(null, version) : done(new Error('timeout'), '');
    await project.context.handleClaudeSendPrompt({ async *query() { yield* messages; } }, project.request(extra));
    return plain(project.events.filter(event => event.type === 'supervised_notice'));
  };
  const LEFT_OUT = 'Verde leaves the project\'s settings, skills, agents, commands and MCP servers out of this supervised chat.';
  const COUNTS = 'Its `CLAUDE.md`, its rules that forbid something or ask first, and your own settings still count.';
  const found = (...names) => `This project has Claude settings that can approve commands or start programs by themselves: ${names.join(', ')}.`;

  const project = projectOnDisk(t, { 'CLAUDE.md': '', 'app/a.txt': '' });
  // Without such files Verde says so too. It shows only after the other notice.
  const again = [{ type: 'supervised_notice', body: 'This project\'s Claude settings, skills, agents, commands and MCP servers are loaded again.', only_after: LEFT_OUT }];
  assert.deepEqual(await notices(project), again);
  project.put('.claude/settings.json', allow);
  project.put('.mcp.json', { mcpServers: { a: { command: 'x' } } });
  const [notice, ...more] = await notices(project);
  assert.equal(notice.body, [found('`.claude/settings.json`', '`.mcp.json`'), LEFT_OUT, COUNTS].join(' '));
  assert.equal(notice.only_after, undefined);
  assert.deepEqual(more, []);
  // Not where nobody is asked, not before Claude runs, not for a side reply.
  assert.deepEqual(await notices(project, FULL_ACCESS), []);
  assert.deepEqual(await notices(project, {}, { messages: [turn] }), []);
  assert.deepEqual(await notices(project, { mid_task_reply: true }), []);

  // Every CLAUDE.md that is left out is mentioned: in and below the project's folder, and above it.
  const ALSO = ' `CLAUDE.local.md`, and `CLAUDE.md` files outside the workspace\'s folders or in subfolders, aren\'t loaded either.';
  assert.ok((await notices(project, { cwd: join(project.work, 'app') }))[0].body.endsWith(COUNTS + ALSO));
  assert.ok(!(await notices(project, { cwd: join(project.work, 'app'), workspace_roots: [project.work] }))[0].body.includes(ALSO));
  project.put('app/CLAUDE.md', '');
  assert.ok((await notices(project))[0].body.endsWith(COUNTS + ALSO));
  assert.ok(!(await notices(project, { workspace_roots: [join(project.work, 'app')] }))[0].body.includes(ALSO));

  // The person's servers for this project need a newer Claude Code.
  project.put('~/.claude.json', { projects: { [project.work]: { mcpServers: { mine: { command: 'x' } } } } });
  const UPDATE = ' Servers you added for this project only aren\'t loaded either. Updating Claude Code brings them back.';
  assert.ok((await notices(project, {}, { version: '2.1.300' }))[0].body.endsWith(UPDATE));
  assert.ok(!(await notices(project))[0].body.includes(UPDATE));
  assert.ok(!(await notices(project, {}, { version: null }))[0].body.includes(UPDATE));

  // Names only, at most three.
  for (const name of ['a', 'b', 'c']) project.put(`.claude/skills/${name}/SKILL.md`, fields('allowed-tools: Bash'));
  assert.match((await notices(project))[0].body, /themselves: `\.claude\/settings\.json`, `\.claude\/skills\/a\/SKILL\.md`, `\.claude\/skills\/b\/SKILL\.md` and 2 more\. Verde/);

  // A file Verde can't read.
  const broken = projectOnDisk(t, { '.claude/settings.json': '{' });
  assert.equal((await notices(broken))[0].body,
    `\`.claude/settings.json\` can't be read, so Verde treats it as one that can approve. Rules in there don't count. ${LEFT_OUT} ${COUNTS}`);
  broken.put('../.claude/settings.json', '{');
  assert.match((await notices(broken))[0].body, /^`\.claude\/settings\.json` can't be read, so Verde treats it as one that can approve\. /);
  broken.put('.mcp.json', 'x');
  assert.match((await notices(broken))[0].body, /^`\.claude\/settings\.json`, `\.mcp\.json` can't be read, so Verde treats them as ones that can approve\. /);
});

test('formatDurationMs floors minutes and carries rounded 60s into the next minute', () => {
  const { context } = bridge();
  assert.equal(context.formatDurationMs(90_000), '1m 30s');
  assert.equal(context.formatDurationMs(119_400), '1m 59s');
  assert.equal(context.formatDurationMs(119_600), '2m 0s');
  assert.equal(context.formatDurationMs(60_000), '1m 0s');
});

test('requestToolApproval forwards Claude ask-forcing rule and policy fields to the daemon', async () => {
  const { context, events } = bridge();
  const options = context.buildClaudeOptions(SUPERVISED);
  const pending = options.canUseTool('Bash', { command: 'npm test' }, {
    toolUseID: 'tu_rule_1',
    signal: new AbortController().signal,
    decisionReasonType: 'other',
    matchedAskRule: { source: 'userSettings', toolName: 'Bash', ruleContent: 'npm test' },
    requiresUserInteraction: true,
    defaultToNo: true,
    autoModeUnchecked: true,
    serverPolicyAskOnly: true,
    planFloorAskOnly: true,
    checkedCallAskOnly: true,
  });
  const asked = events.find(e => e.type === 'approval_request');
  context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: asked.request_id, decision: 'deny' }));
  await pending;
  assert.equal(asked.matched_ask_rule, true);
  assert.equal(asked.requires_user_interaction, true);
  assert.equal(asked.default_to_no, true);
  assert.equal(asked.auto_mode_unchecked, true);
  assert.equal(asked.server_policy_ask_only, true);
  assert.equal(asked.plan_floor_ask_only, true);
  assert.equal(asked.checked_call_ask_only, true);

  // Absent/false fields stay omitted.
  events.length = 0;
  const pendingPlain = options.canUseTool('Bash', { command: 'npm test' }, {
    toolUseID: 'tu_rule_2',
    signal: new AbortController().signal,
    decisionReasonType: 'other',
  });
  const plainAsked = events.find(e => e.type === 'approval_request');
  context.handleInputLine(JSON.stringify({ type: 'approval_response', request_id: plainAsked.request_id, decision: 'approve' }));
  await pendingPlain;
  assert.equal(plainAsked.matched_ask_rule, undefined);
  assert.equal(plainAsked.requires_user_interaction, undefined);
  assert.equal(plainAsked.default_to_no, undefined);
  assert.equal(plainAsked.auto_mode_unchecked, undefined);
  assert.equal(plainAsked.server_policy_ask_only, undefined);
  assert.equal(plainAsked.plan_floor_ask_only, undefined);
  assert.equal(plainAsked.checked_call_ask_only, undefined);
});

test('Claude limits[] sets window_minutes (300 matched session / 10080 weekly) and prefers utilization_precise', () => {
  const { context } = bridge();
  const matched = plain(context.claudeUsageWindows({
    five_hour: { utilization: 60, resets_at: '2026-12-01T03:00:10Z' },
    limits: [
      { kind: 'session', group: 'session', percent: 60, utilization_precise: 60.42, resets_at: '2026-12-01T03:00:00Z', severity: 'warning', is_active: true },
      { kind: 'weekly_all', group: 'weekly', percent: 14, utilization_precise: 14.75, resets_at: '2026-12-07T00:00:00Z', severity: 'normal', is_active: false },
      { kind: 'monthly_spend', group: 'monthly_spend', percent: 5 },
    ],
  }));
  assert.equal(matched[0].label, '5-hour');
  assert.equal(matched[0].window_minutes, 300);
  assert.equal(matched[0].used_percent, 60.42);
  assert.equal(matched[1].label, 'Weekly');
  assert.equal(matched[1].window_minutes, 10080);
  assert.equal(matched[1].used_percent, 14.75);
  assert.equal(matched[2].window_minutes, undefined);

  // Session row without a matching five_hour reset must NOT get window_minutes.
  const unmatched = plain(context.claudeUsageWindows({
    limits: [{ kind: 'session', group: 'session', percent: 25, resets_at: '2026-12-01T03:00:00Z' }],
  }));
  assert.equal(unmatched[0].label, 'Session');
  assert.equal(unmatched[0].window_minutes, undefined);
});

test('Claude usage hashes account_key with domain separation and never leaks raw email or org', () => {
  const { context } = bridge();
  const usage = plain(context.normalizeClaudeUsage({
    usage: LIVE_CLAUDE_USAGE,
    account: { email: 'Alice@Example.COM', organization: 'Acme Corp', tokenSource: 'claude.ai', apiProvider: 'firstParty' },
  }));
  const expected = createHash('sha256')
    .update('verde.usage.account.v1\0claude\0alice@example.com\0acme corp')
    .digest('hex')
    .slice(0, 32);
  assert.equal(usage.account_key, expected);
  const serialized = JSON.stringify(usage).toLowerCase();
  assert.equal(serialized.includes('alice@example.com'), false);
  assert.equal(serialized.includes('acme corp'), false);
});

test('Claude sendPrompt emits usage on normal, steered, stopped, and error turns with pre-turn lastModified', { timeout: 2000 }, async () => {
  // 1. Normal + steered turn with pre-turn getSessionInfo.lastModified
  {
    const { context, events } = bridge();
    const sdk = {
      getSessionInfo: async () => ({ lastModified: 1700000005000 }),
      async *query({ prompt }) {
        const input = prompt[Symbol.asyncIterator]();
        await input.next();
        yield state('running');
        context.handleInputLine(JSON.stringify({ type: 'steer_prompt', request_id: 1, prompt: 'more' }));
        yield {
          type: 'result',
          subtype: 'success',
          result: 'part 1',
          total_cost_usd: 0.01,
          modelUsage: { 'claude-opus-5-6': { inputTokens: 100, outputTokens: 20, costUSD: 0.01 } },
          usage: { input_tokens: 100, output_tokens: 20 },
        };
        await input.next();
        yield {
          type: 'result',
          subtype: 'success',
          result: 'part 2',
          total_cost_usd: 0.03,
          modelUsage: { 'claude-opus-5-6': { inputTokens: 300, outputTokens: 60, costUSD: 0.03 } },
          usage: { input_tokens: 200, output_tokens: 40 },
        };
        yield state('idle');
      },
    };
    await context.handleClaudeSendPrompt(sdk, { prompt: 'hi', thread_id: 'ses-1' });
    const usageEvents = events.filter(e => e.type === 'usage');
    assert.equal(usageEvents.length, 2);
    assert.equal(usageEvents[0].seq, 1);
    assert.equal(usageEvents[1].seq, 2);
    assert.equal(usageEvents[1].cost_basis, 'estimated');
    assert.equal(usageEvents[1].session_last_modified_ms, 1700000005000);
    assert.equal(usageEvents[1].models[0].input_tokens, 300);
    assert.equal(usageEvents[1].turn_usage.input_tokens, 200);
  }

  // 2. Stopped (interrupted) turn still emits usage before interrupt continue
  {
    const { context, events } = bridge();
    let releaseInterrupt;
    const interrupted = new Promise(resolve => { releaseInterrupt = resolve; });
    const run = (async function* ({ prompt }) {
      const input = prompt[Symbol.asyncIterator]();
      await input.next();
      yield state('running');
      context.handleInputLine(JSON.stringify({ type: 'interrupt' }));
      await interrupted;
      yield {
        type: 'result',
        subtype: 'success',
        result: '',
        total_cost_usd: 0,
        costBasis: 'unknown',
        modelUsage: { 'claude-opus-5-6': { inputTokens: 150, outputTokens: 30, costUSD: 0 } },
        usage: { input_tokens: 150, output_tokens: 30 },
      };
      yield state('idle');
    });
    await context.handleClaudeSendPrompt({
      query(args) {
        const gen = run(args);
        gen.interrupt = async () => { releaseInterrupt(); };
        return gen;
      },
    }, { prompt: 'hi' });
    const usageEvents = events.filter(e => e.type === 'usage');
    assert.equal(usageEvents.length, 1);
    assert.equal(usageEvents[0].cost_basis, 'unavailable');
    assert.equal(usageEvents[0].models[0].input_tokens, 150);
  }

  // 3. Error turn (is_error: true) still emits usage before throwing
  {
    const { context, events } = bridge();
    await assert.rejects(
      context.handleClaudeSendPrompt({
        async *query() {
          yield {
            type: 'result',
            subtype: 'error_during_execution',
            is_error: true,
            errors: ['tool crashed'],
            total_cost_usd: 0.02,
            modelUsage: { 'claude-opus-5-6': { inputTokens: 250, outputTokens: 45, costUSD: 0.02 } },
            usage: { input_tokens: 250, output_tokens: 45 },
          };
        },
      }, { prompt: 'hi' }),
      /tool crashed/,
    );
    const usageEvents = events.filter(e => e.type === 'usage');
    assert.equal(usageEvents.length, 1);
    assert.equal(usageEvents[0].cost_basis, 'estimated');
    assert.equal(usageEvents[0].models[0].input_tokens, 250);
  }
});
