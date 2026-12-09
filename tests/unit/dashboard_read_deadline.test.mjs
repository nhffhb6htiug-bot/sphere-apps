// Background dashboard read deadline tests; no network or real user data.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const html = fs.readFileSync('index.html.html', 'utf8');
const a = html.indexOf('async function sphereReadWithDeadline(');
const b = html.indexOf('\nasync function renderClientDashboard(', a);
assert.ok(a >= 0 && b > a, 'background read deadline helper exists');
const source = html.slice(a,b);

function harness(){
  let timerFn = null, cleared = [];
  const context = {
    Promise,
    setTimeout(fn, ms){ assert.equal(ms,15000); timerFn=fn; return 9; },
    clearTimeout(id){ cleared.push(id); }
  };
  vm.runInNewContext(source+'\nglobalThis.run=sphereReadWithDeadline;',context);
  return {run:context.run, fire(){assert.ok(timerFn);timerFn();}, cleared};
}

test('background dashboard read returns immediately when data is ready',async()=>{
  const h=harness();
  assert.equal(await h.run(Promise.resolve({ok:true}),15000).catch(()=>null), await Promise.resolve({ok:true}).catch(()=>null));
  assert.deepEqual(h.cleared,[9]);
});

test('stalled background dashboard read settles to a retryable null result',async()=>{
  const h=harness();
  const pending=h.run(new Promise(()=>{}),15000);
  h.fire();
  assert.equal(await pending,null);
  assert.deepEqual(h.cleared,[9]);
});
