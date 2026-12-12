// Run with node --test tests/hpp_android_bridge.test.mjs (no Android SDK or network).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

const host = new URL('../app-flutter/android/app/src/main/assets/hpp_host.html', import.meta.url);
const source = readFileSync(host, 'utf8').split('<script>')[1].split('</script>')[0];

test('Android host leaves plugin identity to the native bridge', { timeout: 2000 }, async () => {
  const calls = [];
  let resolve;
  const result = new Promise(done => { resolve = done; });
  const bridge = {
    onReady() { calls.push('ready'); },
    storageSet(...args) { calls.push(args); },
    storageGet(...args) { calls.push(args); return '42'; },
    storageRemove(...args) { calls.push(args); },
    httpFetch(...args) {
      assert.equal(args.length, 2);
      calls.push(JSON.parse(args[1]).url);
      queueMicrotask(() => context.__hppOnHttpResult(args[0], '{"ok":true,"result":{"status":200}}'));
    },
    onCallResult(id, json) { resolve([id, JSON.parse(json)]); },
  };
  const context = { TextEncoder, TextDecoder, URL, setTimeout, clearTimeout, _hppNative: bridge };
  runInNewContext(source, context);
  const code = `
    export const meta = {id:'sample'};
    export default function(hg) {
      return {home:{async getSections(){
        await hg.storage.set('key',42,{ttlSec:5});
        const x = await hg.storage.get('key');
        await hg.storage.delete('key');
        await hg.http.fetch({url:'https://example.org/'});
        return x;
      }}};
    }`;
  context.__hppRun('token', JSON.stringify({cmd:'invoke', pluginId:'sample', method:'home.getSections', code}));
  assert.deepEqual(await result, ['token', {ok:true, result:42}]);
  assert.deepEqual(calls, ['ready', ['key','42',5], ['key'], ['key'], 'https://example.org/']);
});


test('settings override defaults and use the selected endpoint', async () => {
  let done;
  const result = new Promise(resolve => { done = resolve; });
  const context = { TextEncoder, TextDecoder, URL, setTimeout, clearTimeout,
    _hppNative: { onCallResult: (_, json) => done(JSON.parse(json)) } };
  runInNewContext(source, context);
  const code = `
    export const meta = {id:'demo',settings:[{key:'enabled',default:true},{key:'count',default:4}]};
    export default function(hg) {
      return {home:{getSections(){return [hg.settings.get('enabled'), hg.settings.get('count'), hg.endpoint.get().url];}}};
    }`;
  context.__hppRun('id', JSON.stringify({cmd:'invoke',pluginId:'demo',code,method:'home.getSections',
    settings:{enabled:false},endpoint:{url:'https://two.example'}}));
  assert.deepEqual(await result, {ok:true,result:[false,4,'https://two.example']});
});
