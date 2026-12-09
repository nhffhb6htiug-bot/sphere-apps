// Navigation resilience tests: no network or real user data.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const html = fs.readFileSync('index.html.html', 'utf8');
const start = html.indexOf('async function sphereRenderScreen(');
const end = html.indexOf('\nasync function navInner(', start);
assert.ok(start >= 0 && end > start, 'screen deadline helper must exist');
const source = html.slice(start, end);

function harness(expectedMs=15000, gate=async()=>({ok:true})){
  let timerFn = null, cleared = [];
  const context = {
    Promise, String, routeGate: gate,
    setTimeout(fn, ms){ assert.equal(ms, expectedMs); timerFn = fn; return 7; },
    clearTimeout(id){ cleared.push(id); }
  };
  vm.runInNewContext(source + '\nglobalThis.run = sphereRenderScreen; globalThis.runGate = sphereRouteGate;', context);
  return { run: context.run, runGate: context.runGate, fire(){ assert.ok(timerFn); timerFn(); }, cleared };
}

test('fast screen renders normally and clears its deadline timer', async()=>{
  const h = harness();
  const result = await h.run(Promise.resolve('<main>ready</main>'), 'home');
  assert.equal(result, '<main>ready</main>');
  assert.deepEqual(h.cleared, [7]);
});

test('rejected screen renderer shows a retry instead of leaving a spinner', async()=>{
  const h = harness();
  const result = await h.run(Promise.reject(new Error('network')), 'chatList');
  assert.match(result, /data-sphere-retry="1"/);
  assert.match(result, /Try again/);
  assert.match(result, /nav\('chatList'\)/);
  assert.deepEqual(h.cleared, [7]);
});

test('stalled screen renderer reaches a finite retry state', async()=>{
  const h = harness();
  const pending = h.run(new Promise(()=>{}), 'jobs');
  h.fire();
  const result = await pending;
  assert.match(result, /data-sphere-retry="1"/);
  assert.match(result, /nav\('jobs'\)/);
  assert.deepEqual(h.cleared, [7]);
});

test('client dashboard dependent reads are launched together after the jobs list',()=>{
  const a = html.indexOf('async function loadClientProjects(user){');
  const b = html.indexOf('\nfunction clientStats(', a);
  const body = html.slice(a,b);
  assert.ok(body.indexOf('Promise.all([') > body.indexOf('const edIds ='));
  assert.match(body, /sb\.from\('sp_applications'\)/);
  assert.match(body, /getProfilesByIds\(edIds\)/);
  assert.match(body, /loadWorkFor\(workIds\)/);
});


test('route access timeout fails closed instead of opening a protected route', async()=>{
  const h = harness(12000, () => new Promise(()=>{}));
  const pending = h.runGate('profile');
  h.fire();
  const result = await pending;
  assert.deepEqual(JSON.parse(JSON.stringify(result)), {ok:false, timedOut:true});
  assert.deepEqual(h.cleared, [7]);
});

test('fast route access result is preserved', async()=>{
  const h = harness(12000, async()=>({ok:true, role:'client'}));
  const result = await h.runGate('home');
  assert.equal(result.ok, true);
  assert.equal(result.role, 'client');
  assert.deepEqual(h.cleared, [7]);
});
