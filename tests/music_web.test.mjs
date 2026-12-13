import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

const code = readFileSync(new URL('../static/music.js', import.meta.url), 'utf8');

function player() {
  const pending = [], alerts = [], box = {};
  const ctx = {
    state: {songQuery: '晚安', songResults: []},
    document: {addEventListener() {}},
    $: () => box, icon: name => name, esc: text => text,
    toast: text => alerts.push(text), clearTimeout,
    api: () => new Promise((resolve, reject) => pending.push({resolve, reject})),
    Audio: class {
      addEventListener() {}
      pause() {}
      play() { return ctx.api(); }
    },
  };
  runInNewContext(code, ctx);
  return {ctx, box, pending, alerts};
}

for (const kind of ['preview', 'bubble']) {
  test(kind + ': an interrupted play cannot reset the new track', async () => {
    const {ctx, pending, alerts} = player();
    const play = src => {
      const card = {dataset: {src}, querySelector: () => null, classList: {remove() {}}};
      return kind === 'preview' ? ctx.songTry(card) : ctx.songToggle({closest: () => card});
    };
    const old = play('old');
    const current = play('new');
    pending[1].resolve();
    await current;
    pending[0].reject(new Error('interrupted'));
    await old;
    assert.equal(runInNewContext('songCur?.src', ctx), 'new');
    assert.deepEqual(alerts, []);
  });
}

test('cleared query stays empty after a late search response', async () => {
  const {ctx, box, pending} = player();
  const old = ctx.runSongSearch();
  ctx.state.songQuery = '';
  await ctx.runSongSearch();
  const empty = box.innerHTML;
  pending[0].resolve({items: [{title: '旧歌'}]});
  await old;
  assert.equal(ctx.state.songResults.length, 0);
  assert.equal(box.innerHTML, empty);
});
