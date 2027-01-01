// DOM integration check: npm install --prefix /tmp/oura-dom-check jsdom@26
// NODE_PATH=/tmp/oura-dom-check/node_modules node tools/test_day_view.cjs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { JSDOM } = require('jsdom');
const dom = new JSDOM(fs.readFileSync('dashboard/web/index.html', 'utf8'), {
  url: 'http://localhost:8090', runScripts: 'outside-only',
});
const w = dom.window;
w.HTMLElement.prototype.scrollIntoView = function () {};
w.TextDecoder = TextDecoder;
const requests = [];
w.fetch = async url => {
  requests.push(url);
  return { ok: true, json: async () => ({ minutes: 15, bins: [], latest: null }) };
};
w.eval(fs.readFileSync('dashboard/web/app.js', 'utf8').replace(/load\(\);\s*$/, '') + '\nwindow.openDayPage = openDayPage; window.dayCard = dayCard; window.toggleLive = toggleLive; window.dayNowFraction = dayNowFraction; window.ridgeSvg = ridgeSvg; window.dayAxis = dayAxis; window.movementSvg = movementSvg; window.renderReadiness = renderReadiness; window.renderResilience = renderResilience;');
const start = Date.UTC(2026, 8, 25, 22) / 1000;
const night = { ymd: '2026-09-25', wake_ymd: '2026-09-26', start_unix: start,
  end_unix: start + 8 * 3600, start: '22:00', end: '06:00', in_bed_h: 8,
  stages_full: [2, 0, 4], staging_complete: false, metrics: {},
  series_t: { motion: [[start + 60, 2]], hr: [[start, 60], [start + 300, 62]] }, series: {} };
const data = { tz: 5.75, nights: [night], activity_daily: {}, activity_profile: {}, activity: [] };
// Verify clipping at "now" with no vertical indicator line on ridge and movement lane.
const noonMs = Date.UTC(2026, 8, 26, 12, 0) - 5.75 * 3600 * 1000;
assert(Math.abs(w.dayNowFraction(data, '2026-09-26', noonMs) - 0.5) < 1e-9);
assert.equal(w.dayNowFraction(data, '2026-09-25', noonMs), null);
assert.equal(w.dayNowFraction(data, '2026-09-27', noonMs), null);
const halfRidge = w.ridgeSvg([0, 1, 2], 0.5);
assert(halfRidge.includes('<clipPath') && halfRidge.includes('width="52.00"'));
assert(!halfRidge.includes('now-line'));
const zeroRidge = w.ridgeSvg([0, 1, 2], 0);
assert(!zeroRidge.includes('<path') && !zeroRidge.includes('now-line'));
const unclippedRidge = w.ridgeSvg([0, 1, 2], null);
assert(unclippedRidge.includes('<path') && !unclippedRidge.includes('clipPath') && !unclippedRidge.includes('now-line'));
const axis = w.dayAxis(data, '2026-09-26');
const expectedClipW = (axis.frac(noonMs / 1000) * 1000 + 2).toFixed(1);
const midMovement = w.movementSvg([0, 1, 2], axis, 1000, 90, noonMs / 1000);
assert(midMovement.includes('<clipPath') && midMovement.includes(`width="${expectedClipW}"`));
assert(!midMovement.includes('now-line'));
const startMovement = w.movementSvg([0, 1, 2], axis, 1000, 90, axis.dayStart);
assert(!startMovement.includes('<path') && !startMovement.includes('now-line'));
const preMovement = w.movementSvg([0, 1, 2], axis, 1000, 90, axis.dayStart - 60);
assert(preMovement.includes('<path') && !preMovement.includes('clipPath') && !preMovement.includes('now-line'));
const pastMovement = w.movementSvg([0, 1, 2], axis, 1000, 90, axis.t1 + 60);
assert(pastMovement.includes('<path') && !pastMovement.includes('clipPath') && !pastMovement.includes('now-line'));
w.openDayPage(data, '2026-09-26');
assert(w.document.querySelector('#sec-sleep'));
assert(w.document.querySelector('#sec-activity'));
assert(w.document.querySelector('#sec-stress'));
assert(w.document.querySelector('#sec-heart'));
assert(w.document.querySelector('#sec-stress').textContent.includes('No sedentary awake HRV'));
assert(w.document.querySelector('#sec-sleep').textContent.includes('Incomplete sleep analysis'));
assert(!w.document.querySelector('#sec-sleep').textContent.includes('Efficiency of'));
const motion = [...w.document.querySelectorAll('.tl-row')].find(row => row.textContent.includes('Motion'));
// A sparse motion measurement must remain visible and must not become a smooth curve.
assert(motion, 'motion lane missing');
assert(!motion.querySelector('path'));
// A staged night draws one stage chart, in 5-minute blocks laid from its first epoch.
const nssa = { ...data, nights: [{ ...night, stages_full: new Array(40).fill(2), staging_complete: true,
  staging_source: 'open_sleep', stages_5min: [4, 2, 1, 3], stages_t0_unix: start - 20, staging_confidence_pct: 71,
  sleep_score: { score: 82, grade: 'B', basis: 'published norms', components: [{ key: 'duration', score: 90, grade: 'A', weight: 0.3, detail: { source: 'Hirshkowitz 2015' } }] } }] };
w.openDayPage(nssa, '2026-09-26');
const lanes = [...w.document.querySelectorAll('.tl-row')].map(row => row.textContent);
assert.equal(lanes.filter(t => t.includes('Sleep stages')).length, 1, 'one stage lane expected');
const sleepHtml = w.document.querySelector('#sec-sleep').innerHTML;
assert(sleepHtml.includes('71% average confidence for this night'), 'confidence missing from the interpretation');
assert(!sleepHtml.includes('published norms') && !sleepHtml.includes('Hirshkowitz'), 'score sources should not show');
assert(!sleepHtml.includes('own model'));
assert(sleepHtml.includes('g-B') && sleepHtml.includes('g-A'), 'sleep score letters missing');
// Daytime Stress renders timeline, zone totals, and baseline details when populated.
const stressDay = {
  date: '2026-09-26', stressed_min: 35, engaged_min: 75, relaxed_min: 90, restored_min: 60,
  valid_samples: 52, rejected_active_samples: 6, mean_hrv_ms: 49, baseline_hrv_ms: 47,
  baseline_source: 'daytime_median', source: 'hrv_event', status: 'balanced',
  samples: [[axis.dayStart + 9 * 3600, 81, 3], [axis.dayStart + 9.25 * 3600, 58, 2], [axis.dayStart + 14 * 3600, 18, 0]],
};
w.openDayPage({ ...data, stress: { has_daytime_data: true, daily: { '2026-09-26': stressDay } } }, '2026-09-26');
const stressSec = w.document.querySelector('#sec-stress');
assert(stressSec.textContent.includes('35m') && stressSec.textContent.includes('1h'), 'stress durations missing');
assert(stressSec.querySelector('.stress-bar'), 'stress zone bar missing');
assert(stressSec.querySelectorAll('circle').length === 3, 'stress timeline dots missing');
assert(stressSec.textContent.includes('47 ms daytime baseline') && stressSec.textContent.includes('6 active excluded'));
// Resilience renders full, provisional, and building-baseline states cleanly.
w.renderResilience({
  ...data,
  resilience: {
    available: true, provisional: false, status: 'ready', date: '2026-09-26',
    score: 86, grade: 'A', level: 'Strong', window_days: 14, min_days: 5, days_with_data: 12,
    daytime: { score: 82, grade: 'B', valid_days: 8, note: 'Avg 35 min stressed and 60 min restored over 8 days' },
    nighttime: { score: 89, grade: 'A', valid_nights: 12, note: 'HRV 58 ms over 12 nights' },
    explanation: 'Strong capacity to absorb daily strain.',
    trend: [{ date: '2026-09-25', score: 83 }, { date: '2026-09-26', score: 86 }],
  },
});
const resPanel = w.document.querySelector('#resilience-panel');
assert(!resPanel.hidden && resPanel.textContent.includes('Strong') && resPanel.textContent.includes('86 / 100'));
assert(resPanel.querySelector('.res-trend svg'), 'resilience 14-day trend sparkline missing');
w.renderResilience({
  ...data,
  resilience: { available: false, status: 'building', days_with_data: 2, min_days: 5, window_days: 14,
    explanation: 'Building your baseline (2 of 5 nights recorded in the past 14 days).' },
});
assert(!resPanel.hidden && resPanel.textContent.includes('2 of 5 nights'));
// Readiness shows the newest morning, and an earlier one when picked; unknown stats say what they need.
const stat = (key, score, grade) => ({ key, score, grade, note: score == null ? null : `${key} note` });
const readiness = [
  { date: '2026-09-25', score: 78, grade: 'B', stats: [stat('sleep', 78, 'B'), stat('fitness', null, null)] },
  { date: '2026-09-26', score: 96, grade: 'S', stats: [stat('sleep', 96, 'S'), stat('fitness', 88, 'A')] },
];
w.renderReadiness({ ...data, readiness });
const panel = w.document.querySelector('#readiness-panel');
assert(!panel.hidden && panel.querySelector('.rd-hero').textContent.includes('S96'));
panel.querySelector('.rd-day').click();
assert(panel.querySelector('.rd-hero').textContent.includes('B78'));
assert(panel.textContent.includes('Needs a week of nights and days'));
w.renderReadiness(data);
assert(panel.hidden, 'no grades yet: no panel');
const absent = { ...data, nights: [{ ...night, start_ds: 10000, end_ds: 298000, stages_full: [] }] };
w.openDayPage(absent, '2026-09-26');
assert(w.document.querySelector('#sec-sleep').textContent.includes('stages are unavailable'));
assert(!w.document.querySelector('#sec-sleep').textContent.includes('Incomplete sleep analysis'));
const editBtn = w.document.querySelector('.bedtime-edit-btn');
const editorForm = w.document.querySelector('.bedtime-editor');
assert(editBtn && editorForm && editorForm.hidden);
editBtn.click();
assert(!editorForm.hidden);
// Daytime naps: pending prompt appears on dayCard and Sleep report; confirmed nap annotates Sleep Score.
const pendingNap = {
  id: 'auto:2026-09-26:1790431200', wake_ymd: '2026-09-26', start_unix: start + 16 * 3600,
  end_unix: start + 16.75 * 3600, start: '14:00', end: '14:45', duration_min: 45, asleep_min: 42,
  source: 'daytime_auto', status: 'pending', confidence_pct: 84, confidence_tier: 'high',
  signals: ['Still for 45 min', 'HR dropped 12 bpm below daytime baseline'],
  estimated_sleep_score_delta: 6,
};
const withPendingNap = { ...nssa, naps: [pendingNap] };
const pendingCard = w.dayCard(withPendingNap, '2026-09-26');
assert(pendingCard.querySelector('.nap-prompt'), 'pending nap prompt missing from dayCard');
assert(pendingCard.textContent.includes('+6 pts to Sleep Score'));
w.openDayPage(withPendingNap, '2026-09-26');
assert(w.document.querySelector('#sec-sleep .nap-prompt'), 'pending nap prompt missing from sleepSection');

const confirmedNap = { ...pendingNap, status: 'confirmed', hr_min: 51, hrv_ms: 60 };
const withConfirmedNap = {
  ...nssa,
  nights: [{
    ...nssa.nights[0],
    sleep_score: {
      ...nssa.nights[0].sleep_score,
      score: 88, nap_min: 42, nap_bonus_pts: 6,
      components: [{ key: 'duration', score: 96, grade: 'S', weight: 0.3, detail: { nap_min: 42, source: 'Hirshkowitz 2015' } }],
    },
  }],
  naps: [confirmedNap],
};
const confirmedCard = w.dayCard(withConfirmedNap, '2026-09-26');
assert(confirmedCard.textContent.includes('+42m nap'), 'confirmed nap pill missing from dayCard');
w.openDayPage(withConfirmedNap, '2026-09-26');
const confirmedSleepText = w.document.querySelector('#sec-sleep').textContent;
assert(confirmedSleepText.includes('Duration (+42m nap)'), 'duration nap tag missing in sleepScoreCard');
assert(confirmedSleepText.includes('Includes 42m confirmed nap (+6 pts)'), 'nap bonus note missing in sleepScoreCard');
assert(w.document.querySelector('#sec-sleep .nap-card'), 'confirmed nap card missing in sleepSection');
setImmediate(async () => {
  assert(w.document.querySelector('#sec-heart').textContent.includes('No heart-rate readings'));
  assert(requests.some(url => url.includes('/api/hourly-hr')));
  w.fetch = async () => ({ ok: true, body: new ReadableStream({start(controller) {
    controller.enqueue(new TextEncoder().encode('{"error":"Ring is busy; wait for the current operation to finish."}\n'));
    controller.close();
  }}) });
  await w.toggleLive();
  assert(w.document.getElementById('live-status').textContent.includes('Ring is busy'));
  assert.equal(w.document.getElementById('live-label').textContent, 'Start');
  console.log('Day view DOM integration checks passed');
  dom.window.close();
});
