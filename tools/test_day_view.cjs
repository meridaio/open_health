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
w.eval(fs.readFileSync('dashboard/web/app.js', 'utf8').replace(/load\(\);\s*$/, '') + '\nwindow.openDayPage = openDayPage; window.toggleLive = toggleLive; window.dayNowFraction = dayNowFraction; window.ridgeSvg = ridgeSvg; window.dayAxis = dayAxis; window.movementSvg = movementSvg; window.renderReadiness = renderReadiness; window.renderResilience = renderResilience; window.renderRestMode = renderRestMode; window.renderIllness = renderIllness; window.renderCircadian = renderCircadian; window.openCircadianDialog = openCircadianDialog;');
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
// Rest Mode banner, paused Readiness stats, Symptom Radar suggestion, and Circadian panel.
w.renderRestMode({
  rest_mode: {
    active: true,
    current: { id: 'rm-1', start_day: '2026-09-25', end_day: null, reason: 'sick', note: 'Cold' },
    history: [{ id: 'rm-1', start_day: '2026-09-25', end_day: null, reason: 'sick', note: 'Cold' }],
    suggest_rest_mode: false,
  },
});
const restBanner = w.document.querySelector('#rest-banner');
assert(!restBanner.hidden && restBanner.textContent.includes('Rest Mode active') && restBanner.textContent.includes('Cold'));
assert(w.document.querySelector('#rest-btn').classList.contains('rest-active'));
w.renderReadiness({
  ...data,
  readiness: [{
    date: '2026-09-26', score: 80, grade: 'B', rest_mode: true, rest_reason: 'sick',
    stats: [
      { key: 'sleep', score: 82, grade: 'B', note: "Last night's sleep score", paused: false },
      { key: 'activity', score: null, grade: null, note: 'Paused during Rest Mode (Sick)', paused: true },
    ],
  }],
});
assert(panel.textContent.includes('Paused') && panel.textContent.includes('Rest Mode active'));
w.renderRestMode({ rest_mode: { active: false, current: null, history: [], suggest_rest_mode: true, suggestion_reason: 'Major signs detected.' } });
assert(restBanner.hidden && !w.document.querySelector('#rest-btn').classList.contains('rest-active'));
w.renderIllness({
  symptoms: { available: true, status: 'MAJOR_SIGNS', trafficLight: 'MAJOR_SIGNS', date: '2026-09-26', daysWithData: 14, biomarkers: [] },
  rest_mode: { active: false, suggest_rest_mode: true, suggestion_reason: 'Major signs on Symptom Radar (2026-09-26).' },
});
assert(w.document.querySelector('#illness').textContent.includes('Enable Rest Mode'));
w.renderCircadian({
  circadian: {
    available: true, window_days: 14, nights_count: 8,
    sri: { available: true, score: 88, grade: 'A', pairs: 7, min_pairs: 5, resolution_min: 5, history: [{ date: '2026-09-25', score: 86 }, { date: '2026-09-26', score: 88 }] },
    consistency: { available: true, midpoint_hm: '03:15', midpoint_min: 195, bedtime_sd_min: 20, wake_sd_min: 18, weekday_midpoint_hm: '03:00', weekend_midpoint_hm: '03:45', social_jetlag_min: 45, social_jetlag_abs_min: 45 },
    temp_nadir: { available: true, median_hm: '04:20', median_min: 260, drift_min: -10, valid_nights: 6, min_nights: 3, note: 'Circadian phase proxy', history: [{ date: '2026-09-25', minute_of_day: 265 }, { date: '2026-09-26', minute_of_day: 255 }] },
    bedtime_window: { available: true, start_hm: '22:40', end_hm: '23:25', center_hm: '23:00', target_wake_hm: '07:00', sleep_need_h: 8, debt_shift_min: 15, reason: 'Anchored to 03:15 midpoint.' },
    schedule: [
      { date: '2026-09-25', start_hm: '23:00', end_hm: '07:00', start_hour: 23, end_hour: 31, duration_h: 8, is_weekend: false, is_rest_day: false },
      { date: '2026-09-26', start_hm: '00:00', end_hm: '08:00', start_hour: 24, end_hour: 32, duration_h: 8, is_weekend: true, is_rest_day: false },
    ],
  },
});
const circPanel = w.document.querySelector('#circadian-panel');
assert(!circPanel.hidden && circPanel.textContent.includes('88 / 100') && circPanel.textContent.includes('22:40–23:25') && circPanel.textContent.includes('+45m') && circPanel.textContent.includes('04:20'));
assert(circPanel.querySelector('.circ-bars-svg rect'), 'circadian sleep bars missing');
const absent = { ...data, nights: [{ ...night, start_ds: 10000, end_ds: 298000, stages_full: [] }] };
w.openDayPage(absent, '2026-09-26');
assert(w.document.querySelector('#sec-sleep').textContent.includes('stages are unavailable'));
assert(!w.document.querySelector('#sec-sleep').textContent.includes('Incomplete sleep analysis'));
const editBtn = w.document.querySelector('.bedtime-edit-btn');
const editorForm = w.document.querySelector('.bedtime-editor');
assert(editBtn && editorForm && editorForm.hidden);
editBtn.click();
assert(!editorForm.hidden);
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
