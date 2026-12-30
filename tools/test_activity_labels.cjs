// DOM check of the activity dialog: npm install --prefix /tmp/oura-dom-check jsdom@26
// NODE_PATH=/tmp/oura-dom-check/node_modules node tools/test_activity_labels.cjs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { JSDOM } = require('jsdom');
const dom = new JSDOM(fs.readFileSync('dashboard/web/index.html', 'utf8'), { url: 'http://localhost:8090', runScripts: 'outside-only' });
const w = dom.window;
w.HTMLElement.prototype.scrollIntoView = function () {};
w.requestAnimationFrame = () => {}; // the error toast animates in
w.HTMLDialogElement.prototype.showModal = function () { this.open = true; };
w.HTMLDialogElement.prototype.close = function () { this.open = false; };
const posted = [];
w.fetch = async (url, opts) => {
  if (url === '/api/activity-label') posted.push(JSON.parse(opts.body));
  return { ok: true, json: async () => (url === '/api/activity-label' ? { ok: false, error: 'stop here' } : { minutes: 15, bins: [], latest: null }) };
};
w.eval(fs.readFileSync('dashboard/web/app.js', 'utf8').replace(/load\(\);\s*$/, '') + '\nwindow.openDayPage = openDayPage;');

// 23:40 to 00:20 on a clock at UTC+2
const day = '2026-09-26', start = Date.UTC(2026, 8, 26, 21, 40) / 1000 + 20;
const run = { start_unix: start, end_unix: start + 2400, start: `${day} 23:40`, end: '00:20', duration_min: 40, label: 'running',
  status: 'detected', label_confidence: 0.8, top3: [['running', 0.8], ['<b>sport</b>', 0.1]], avg_hr: 151, avg_met: 9.1, is_workout: 1 };
const data = { tz: 2, nights: [], activity_daily: {}, activity_profile: {}, activity: [run], activity_names: ['padel', 'walking'],
  activity_dismissed: [{ start_unix: 5, end_unix: 905, start: `${day} 12:00`, end: '12:15', label: 'none' }] };
const page = (d) => { w.openDayPage(d, day); return w.document.querySelector('#sec-activity'); };
const dialog = () => w.document.getElementById('act-dialog');
const field = (n) => dialog().querySelector('form').elements.namedItem(n);
const submit = () => dialog().querySelector('form').dispatchEvent(new w.Event('submit', { cancelable: true }));

page(data).querySelector('.dd-session').click();
assert(!dialog().querySelector('b'), 'names are text, not markup');
assert.equal(dialog().querySelector('.btn-primary').textContent, 'Confirm');
submit(); // an untouched edge keeps its seconds
assert.deepEqual(posted.pop(), { start_unix: start, end_unix: start + 2400, label: 'running', replaces: [start, start + 2400] });

page(data).querySelector('.dd-session').click();
[...dialog().querySelectorAll('.ad-pick')].find((b) => b.dataset.name === 'padel').click();
field('start').value = '23:30';
assert.equal(dialog().querySelector('.btn-primary').textContent, 'Save');
submit();
assert.deepEqual(posted.pop(), { start_unix: start - 20 - 600, end_unix: start + 2400, label: 'padel', replaces: [start, start + 2400] });

page(data).querySelector('.dd-session').click();
dialog().querySelector('[data-act="none"]').click();
assert.deepEqual(posted.pop(), { start_unix: start, end_unix: start + 2400, label: 'none' });

page(data).querySelector('.dd-dismissed button').click();
assert.deepEqual(posted.pop(), { start_unix: 5, end_unix: 905, reset: true });

page({ ...data, activity: [{ ...run, status: 'confirmed' }] }).querySelector('.dd-session').click();
dialog().querySelector('[data-act="reset"]').click();
assert.deepEqual(posted.pop(), { start_unix: start, end_unix: start + 2400, reset: true });

[...page(data).querySelectorAll('button')].find((b) => b.textContent === 'Add activity').click();
field('label').value = 'Yoga'; field('start').value = '23:50'; field('end').value = '00:30'; // past midnight
submit();
const midnight = Date.UTC(2026, 8, 25, 22) / 1000;
assert.deepEqual(posted.pop(), { start_unix: midnight + 1430 * 60, end_unix: midnight + 1470 * 60, label: 'Yoga' });
setImmediate(() => { console.log('Activity dialog checks passed'); dom.window.close(); });
