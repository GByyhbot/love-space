/**
 * 2.8.8 1A 回归（Web 侧）：短周期下 fertile 窗口压过真实经期日的事故。
 *
 * 事故形态（yang 真机截图 2026-08）：8/19–25 整片涂成排卵紫、整月零经期粉，
 * 而日卡明写 8/20 = 经期第 1 天。根因：`mark()` 里 fertile = [ovu-5, ovu+1]，
 * 周期 18 天时 ovu-5 = 段开始前一天，fertile 把真实经期日全覆盖。
 *
 * 本脚本直接求值 `static/period.js`（线上那份代码本身），对同一份共享夹具
 * `app-flutter/test/fixtures/period_cases.json` 的 shortCycleOverlap288 用例
 * 逐日断言 8 月涂色 —— 与 Dart 侧 period_engine_portrait_test 断言同一期望。
 *
 * 运行：node tests/period_overlap_288.mjs
 */
import { readFileSync } from 'node:fs';

const ROOT = new URL('..', import.meta.url);
const SRC = readFileSync(new URL('static/period.js', ROOT), 'utf8');
const CASES = JSON.parse(
  readFileSync(new URL('app-flutter/test/fixtures/period_cases.json', ROOT), 'utf8'),
);

function load(records, todayIso) {
  const stubs = {
    recordsOf: (kind) => (kind === 'period' ? records : []),
    today: () => todayIso,
    state: { me: { user: { name: '测试' } }, periodDay: todayIso },
    post: async () => {}, put: async () => {}, del: async () => {},
    uuid: () => 'cid', toast: () => {}, refresh: async () => {},
    esc: (s) => String(s ?? ''), icon: () => '',
    openModal: () => {}, closeModal: () => {}, field: () => '',
    selectField: () => '', formError: () => '', modalActions: () => {},
    recordLabel: () => '',
  };
  const names = Object.keys(stubs);
  const factory = new Function(
    ...names,
    `${SRC}\n;return {periodData, cyclePhases};`,
  );
  return factory(...names.map((n) => stubs[n]));
}

let failures = 0;
const ok = (cond, name, extra = '') => {
  if (cond) {
    console.log(`  ✅ ${name}`);
  } else {
    failures += 1;
    console.log(`  ❌ ${name}${extra ? ' — ' + extra : ''}`);
  }
};

const c = CASES.cases.shortCycleOverlap288;
const eng = load(c.records, c.today);
const d = eng.periodData();
const ph = eng.cyclePhases(d);

console.log('1A · shortCycleOverlap288（today=' + c.today + '）');
ok(d.cycle === 18, `周期如实算出 18 天（实际 ${d.cycle}）`);
ok(d.predictionSampleCount === 2, `样本数 2（实际 ${d.predictionSampleCount}）`);

// 真实经期日：8/2–8/5、8/20–8/23（length=4）
for (const day of ['02', '03', '04', '05', '20', '21', '22', '23']) {
  const m = ph[`2026-08-${day}`];
  ok(m && m.phase === 'period' && m.predicted === false,
    `8/${day} = 经期（真实）`, `实际 ${m ? m.phase : '无'} predicted=${m ? m.predicted : '-'}`);
}

// 排卵日仍在，但不许与真实经期重叠
ok(ph['2026-08-06']?.phase === 'fertile' && ph['2026-08-06']?.ovu === true,
  '8/6 = 排卵日');
ok(ph['2026-08-24']?.phase === 'fertile' && ph['2026-08-24']?.ovu === true,
  '8/24 = 排卵日');
ok(ph['2026-08-19']?.phase === 'luteal', '8/19 = 黄体期（不再是紫块）');

// 逐日打印 8 月整月期望（回执附此表）
const grid = [];
for (let v = 1; v <= 31; v++) {
  const k = `2026-08-${String(v).padStart(2, '0')}`;
  const m = ph[k];
  grid.push(`${String(v).padStart(2, '0')}:${m ? m.phase : '-'}${m && m.ovu ? '★' : ''}`);
}
console.log('\n8 月逐日期望：');
console.log(grid.join(' '));

console.log(failures === 0 ? '\nALL PASS' : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
