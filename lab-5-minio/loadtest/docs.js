// Нагрузка на СЭД: скачивание (по ссылке или через сервис), поиск, карточки и загрузка файлов.
import http from 'k6/http';
import { check } from 'k6';
import { Trend, Counter } from 'k6/metrics';

const BASE = __ENV.BASE_URL || 'http://app:8000';
const MODE = __ENV.MODE || 'link';            // link — подписанная ссылка, proxy — файл через сервис
const TARGET = Number(__ENV.TARGET_RPS || 300);
const HOLD = __ENV.HOLD || '3m';
const RAMP = __ENV.RAMP || '2m';
const READ_ONLY = __ENV.READ_ONLY === '1';     // без загрузок: предел выдачи файлов, данные не растут

const DEPARTMENTS = ['accounting', 'legal', 'sales', 'procurement', 'hr', 'it'];
const TYPES = ['invoice', 'contract', 'act', 'order', 'memo', 'scan'];
// мелкие файлы читаются в каждом VU; новые версии и крупные сканы генерируются только в VU своих сценариев
const SMALL = [40, 120, 300, 800].map((kb) => ({ kb, data: open(`/scripts/data/small-${kb}k.bin`, 'b') }));
const NAMES = ['link', 's3_get', 'proxy', 'search', 'card', 'upload_small', 'upload_medium', 'upload_large'];

const downloadTotal = new Trend('download_total', true);
const downloads = new Counter('downloads');
const downloadBytes = new Counter('download_bytes');
const uploadBytes = new Counter('upload_bytes');

// общий профиль: разгон до ¼ цели, рост до цели, удержание, спад; share — доля от цели
function stages(share) {
  const r = (x) => Math.max(1, Math.round(x * share * 60));
  return [
    { target: r(TARGET / 4), duration: '30s' },
    { target: r(TARGET), duration: RAMP },
    { target: r(TARGET), duration: HOLD },
    { target: 0, duration: '15s' },
  ];
}

function scenario(exec, share, maxVUs) {
  return {
    executor: 'ramping-arrival-rate', exec, timeUnit: '1m', startRate: 1,
    preAllocatedVUs: Math.min(50, maxVUs), maxVUs, stages: stages(share),
  };
}

export const options = {
  discardResponseBodies: true,
  // без тега url: у каждой подписанной ссылки свой адрес, и каждый запрос порождал бы новый временной ряд
  systemTags: ['status', 'method', 'name', 'scenario', 'check', 'error_code', 'expected_response'],
  scenarios: READ_ONLY ? { docs: scenario('docs', 1, Number(__ENV.MAX_VUS || 400)) } : {
    docs: scenario('docs', 0.978, Number(__ENV.MAX_VUS || 400)),   // скачивание, поиск, карточки, файлы до 1 МиБ
    versions: scenario('versions', 0.02, 40),                        // новая версия, 3 МиБ
    scans: scenario('scans', 0.002, 10),                             // скан 24 МиБ, составная загрузка
  },
  thresholds: {
    ...Object.fromEntries(NAMES.map((n) => [`http_req_duration{name:${n}}`, ['max>=0']])),
    ...Object.fromEntries(NAMES.map((n) => [`http_reqs{name:${n}}`, ['count>=0']])),
    http_req_failed: ['rate<0.001'],
    'http_req_duration{name:link}': ['p(95)<50'],
    'http_req_duration{name:search}': ['p(95)<100'],
    'http_req_duration{name:card}': ['p(95)<100'],
    download_total: ['p(95)<500'],
    'http_req_duration{name:upload_small}': ['p(95)<500'],
    'http_req_duration{name:upload_medium}': ['p(95)<2000'],
  },
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)', 'max'],
};

export function setup() {
  const all = [];
  const drafts = [];
  for (let offset = 0; ; offset += 1000) {
    const page = http.get(`${BASE}/documents?limit=1000&offset=${offset}`, { responseType: 'text' }).json();
    for (const d of page) {
      all.push(d.id);
      if (d.status === 'draft') drafts.push(d.id);
    }
    if (page.length < 1000 || all.length >= 20000) break;
  }
  // популярность не зависит от даты создания: случайная перестановка с фиксированным зерном
  let seed = 42;
  const rnd = () => (seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648;
  const shuffle = (a) => {
    for (let i = a.length - 1; i > 0; i--) {
      const j = Math.floor(rnd() * (i + 1));
      [a[i], a[j]] = [a[j], a[i]];
    }
    return a;
  };
  return { all: shuffle(all), drafts: shuffle(drafts) };
}

// неравномерная популярность: ~45 % обращений приходится на 10 % документов
function pick(ids) {
  return ids[Math.floor(ids.length * Math.pow(Math.random(), 3))];
}

// случайное содержимое (не сжимается, как PDF и сканы), создаётся один раз на VU
const generated = {};
function payload(bytes) {
  if (!generated[bytes]) {
    const words = new Uint32Array(bytes / 4);
    let x = (Date.now() ^ (__VU * 2654435761)) >>> 0 || 1;
    for (let i = 0; i < words.length; i++) {
      x ^= x << 13; x >>>= 0; x ^= x >>> 17; x ^= x << 5; x >>>= 0;
      words[i] = x;
    }
    generated[bytes] = words.buffer;
  }
  return generated[bytes];
}

function download(ids) {
  const id = pick(ids);
  if (MODE === 'proxy') {
    const r = http.get(`${BASE}/documents/${id}/content`, { tags: { name: 'proxy' } });
    check(r, { 'proxy 200': (x) => x.status === 200 });
    downloadTotal.add(r.timings.duration);
    downloads.add(1);
    downloadBytes.add(Number(r.headers['Content-Length'] || 0));
    return;
  }
  const link = http.get(`${BASE}/documents/${id}/download`, { redirects: 0, tags: { name: 'link' } });
  if (!check(link, { 'link 307': (x) => x.status === 307 })) return;
  const r = http.get(link.headers.Location, { tags: { name: 's3_get' } });
  check(r, { 's3 200': (x) => x.status === 200 });
  downloadTotal.add(link.timings.duration + r.timings.duration);
  downloads.add(1);
  downloadBytes.add(Number(r.headers['Content-Length'] || 0));
}

function upload(name, data, fields, url) {
  const body = Object.assign({ file: http.file(data, `${name}.pdf`, 'application/pdf') }, fields);
  const r = http.post(url, body, { tags: { name } });
  check(r, { [`${name} 201`]: (x) => x.status === 201 });
  uploadBytes.add(data.byteLength);
}

const randomOf = (a) => a[Math.floor(Math.random() * a.length)];

export function docs(data) {
  const r = Math.random() * (READ_ONLY ? 0.87 : 1);
  if (r < 0.62) {
    download(data.all);
  } else if (r < 0.77) {
    const res = http.get(`${BASE}/documents?department=${randomOf(DEPARTMENTS)}&doc_type=${randomOf(TYPES)}&limit=20`,
                         { tags: { name: 'search' } });
    check(res, { 'search 200': (x) => x.status === 200 });
  } else if (r < 0.87) {
    const res = http.get(`${BASE}/documents/${pick(data.all)}`, { tags: { name: 'card' } });
    check(res, { 'card 200': (x) => x.status === 200 });
  } else {
    upload('upload_small', randomOf(SMALL).data, {
      title: `Счёт нагрузочного теста ${__VU}-${__ITER}`, doc_type: 'invoice', department: randomOf(DEPARTMENTS), author: 'k6',
    }, `${BASE}/documents`);
  }
}

export function versions(data) {
  upload('upload_medium', payload(3 * 1024 * 1024), { author: 'k6' }, `${BASE}/documents/${pick(data.drafts)}/versions`);
}

export function scans() {
  upload('upload_large', payload(24 * 1024 * 1024), {
    title: `Скан нагрузочного теста ${__VU}-${__ITER}`, doc_type: 'scan', department: 'accounting', author: 'k6',
  }, `${BASE}/documents`);
}

export function handleSummary(data) {
  const out = __ENV.SUMMARY ? { [`/results/${__ENV.SUMMARY}.json`]: JSON.stringify(data, null, 2) } : {};
  return { stdout: textSummary(data), ...out };
}

function textSummary(data) {
  const m = data.metrics;
  const fmt = (v) => (v === undefined ? '-' : v.toFixed(1));
  const row = (name, n, v) => `${name.padEnd(14)} n ${String(n).padStart(7)}  avg ${fmt(v.avg).padStart(7)} ms` +
    `  p50 ${fmt(v['p(50)']).padStart(7)}  p95 ${fmt(v['p(95)']).padStart(7)}  p99 ${fmt(v['p(99)']).padStart(7)}  max ${fmt(v.max).padStart(8)}`;
  const reqs = m.http_reqs.values;
  const lines = [`mode: ${MODE}  target: ${TARGET}/s  iterations: ${m.iterations.values.count} (${fmt(m.iterations.values.rate)}/s)  ` +
    `requests: ${reqs.count} (${fmt(reqs.rate)}/s)  failed: ${(m.http_req_failed.values.rate * 100).toFixed(3)}%`];
  for (const name of NAMES) {
    const n = m[`http_reqs{name:${name}}`].values.count;
    if (n) lines.push(row(name, n, m[`http_req_duration{name:${name}}`].values));
  }
  if (m.downloads) lines.push(row('download_total', m.downloads.values.count, m.download_total.values));
  const mib = (k) => (m[k] ? `${(m[k].values.count / 1048576).toFixed(0)} MiB (${(m[k].values.rate / 1048576).toFixed(1)} MiB/s)` : '0');
  lines.push(`downloaded: ${mib('download_bytes')}  uploaded: ${mib('upload_bytes')}`);
  lines.push(`dropped_iterations: ${m.dropped_iterations ? m.dropped_iterations.values.count : 0}  max VUs: ${m.vus_max.values.max}`);
  for (const [k, t] of Object.entries(m)) {
    if (!t.thresholds || k.startsWith('http_reqs')) continue;
    for (const [expr, res] of Object.entries(t.thresholds)) {
      if (!expr.endsWith('>=0')) lines.push(`threshold ${k} ${expr}: ${res.ok ? 'ok' : 'FAILED'}`);
    }
  }
  return lines.join('\n') + '\n';
}
