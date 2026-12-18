// node tool/measure/parse.mjs <run directory>   (or: deno run --allow-read tool/measure/parse.mjs …)
//
// Reads what run.sh saved (commits.txt, offsets.txt, device.log, meta.txt) and prints the report:
// p50, p95 and max of each leg of a delivery and of the total, the bytes of the snapshot reads, the
// size of the `changed` frame and the traffic between reads. README.md says what each number is.
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';

// adb logcat -v epoch: "1734512345.123  1234  1250 D SupabaseRealtimePush: shade: 1 posted, 0 removed"
const LINE = /^\s*(\d+\.\d+)\s+\d+\s+\d+\s+[VDIWEF]\s+SupabaseRealtimePush\s*:\s?(.*)$/;
const SHADE = /^shade: (\d+) posted, (\d+) removed$/;
const TIMING = /^timing signal→response=(\d+)ms response→posted=(\d+)ms$/;
const CHANGED = /^bytes changed=(\d+)$/;
const SNAPSHOT =
  /^bytes snapshot entries=(\S+) connection=(new|reused) request=(\d+)\+(\d+) response=(\d+)\+(\d+) uid rx=\+(-?\d+) tx=\+(-?\d+) total rx=(-?\d+) tx=(-?\d+)$/;

/** A gap between two reads at least this long counts as idle: no send, only heartbeats. */
export const IDLE_GAP_MS = 5 * 60_000;

/** The service's lines: device time in ms and the message. */
export function logLines(text) {
  const lines = [];
  for (const line of text.split('\n')) {
    const m = LINE.exec(line);
    if (m) lines.push({ t: Math.round(Number(m[1]) * 1000), msg: m[2].trim() });
  }
  return lines;
}

/**
 * offsets.txt has one "offset error" line in ns per measure, before and after the run: the device's
 * clock minus the computer's, and half the round trip. In ms: their mean, and an error of the worst
 * round trip plus half the drift between them.
 */
export function clockOffset(text) {
  const rows = text.split('\n').filter((l) => l.trim()).map((l) => l.trim().split(/\s+/).map(Number));
  if (rows.length === 0 || rows.some((r) => r.length !== 2 || r.some(Number.isNaN))) {
    throw new Error('offsets.txt needs one "offset error" line (ns) before the run and one after');
  }
  const offsets = rows.map(([o]) => o / 1e6);
  const offset = offsets.reduce((a, b) => a + b, 0) / offsets.length;
  const error = Math.max(...rows.map(([, e]) => e / 1e6)) + (Math.max(...offsets) - Math.min(...offsets)) / 2;
  return { offset, error };
}

/** commits.txt: "<ms since the epoch, database clock> <key>" per send. */
export function commitTimes(text) {
  return text
    .split('\n')
    .filter((l) => l.trim())
    .map((l) => {
      const [t, key] = l.trim().split(/\s+/);
      return { t: Number(t), key };
    });
}

/** Each snapshot the shade applied, with the `bytes snapshot` line before it and the `timing` line after it. */
export function reads(lines) {
  const out = [];
  let bytes = null;
  for (const { t, msg } of lines) {
    let m;
    if ((m = SNAPSHOT.exec(msg))) {
      bytes = { t };
    } else if ((m = SHADE.exec(msg))) {
      out.push({ t, posted: Number(m[1]), respondedAt: bytes?.t ?? null, timing: null });
      bytes = null;
    } else if ((m = TIMING.exec(msg))) {
      const last = out.at(-1);
      if (last && !last.timing) {
        last.timing = { response: Number(m[1]), posted: Number(m[2]) };
        last.respondedAt ??= t - last.timing.posted;
      }
    }
  }
  for (const read of out) read.respondedAt ??= read.t;
  return out;
}

/**
 * For each send, the first read that posted something and was answered after the commit: the total
 * from the commit to that read's `shade:` line, and with a `timing` line, its three legs.
 */
export function deliveries(commits, reads, offset) {
  return commits.map((commit) => {
    const read = reads.find((r) => r.posted > 0 && r.respondedAt - offset >= commit.t);
    if (!read) return { key: commit.key, total: null };
    const total = read.t - offset - commit.t;
    if (!read.timing) return { key: commit.key, total };
    return {
      key: commit.key,
      total,
      realtime: total - read.timing.response - read.timing.posted,
      response: read.timing.response,
      posted: read.timing.posted,
    };
  });
}

/** Nearest rank, on numbers already sorted. */
export function percentile(sorted, p) {
  return sorted[Math.max(0, Math.ceil((p / 100) * sorted.length) - 1)];
}

function stats(values) {
  const sorted = values.filter((v) => v != null).sort((a, b) => a - b);
  if (sorted.length === 0) return null;
  return { n: sorted.length, p50: percentile(sorted, 50), p95: percentile(sorted, 95), max: sorted.at(-1) };
}

const median = (values) => percentile([...values].sort((a, b) => a - b), 50);

/** The `bytes snapshot` lines of every read, by entries and connection, with the median of each count. */
export function snapshotBytes(lines) {
  const groups = new Map();
  for (const { msg } of lines) {
    const m = SNAPSHOT.exec(msg);
    if (!m || m[1] === '-') continue;
    const k = `${m[1]} ${m[2]}`;
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(m.slice(3, 9).map(Number));
  }
  return [...groups]
    .map(([k, rows]) => {
      const [entries, connection] = k.split(' ');
      const [requestHeaders, requestBody, responseHeaders, responseBody, rx, tx] = rows[0].map((_, i) => median(rows.map((r) => r[i])));
      return { entries: Number(entries), connection, reads: rows.length, requestHeaders, requestBody, responseHeaders, responseBody, rx, tx };
    })
    .sort((a, b) => a.entries - b.entries || a.connection.localeCompare(b.connection));
}

/**
 * The app's traffic between two reads at least [IDLE_GAP_MS] apart, per hour: TrafficStats' totals at
 * the later read, minus its own read and the `changed` frames in between, minus the totals at the
 * earlier one. With the screen on, that is the socket's heartbeats.
 */
export function idle(lines) {
  const snaps = [];
  const frames = [];
  for (const { t, msg } of lines) {
    let m;
    if ((m = SNAPSHOT.exec(msg))) snaps.push({ t, rx: Number(m[7]), tx: Number(m[8]), totalRx: Number(m[9]), totalTx: Number(m[10]) });
    else if ((m = CHANGED.exec(msg))) frames.push({ t, size: Number(m[1]) });
  }
  let ms = 0;
  let rx = 0;
  let tx = 0;
  for (let i = 1; i < snaps.length; i++) {
    const [a, b] = [snaps[i - 1], snaps[i]];
    // -1: TrafficStats does not count this uid on this phone.
    if (b.t - a.t < IDLE_GAP_MS || a.totalRx < 0 || b.totalRx < 0) continue;
    const signals = frames.filter((f) => f.t > a.t && f.t < b.t).reduce((sum, f) => sum + f.size, 0);
    ms += b.t - a.t;
    rx += b.totalRx - b.rx - a.totalRx - signals;
    tx += b.totalTx - b.tx - a.totalTx;
  }
  if (ms === 0) return null;
  const perHour = 3_600_000 / ms;
  return { minutes: Math.round(ms / 60_000), rxPerHour: Math.round(rx * perHour), txPerHour: Math.round(tx * perHour) };
}

export function report({ meta = '', commits, offsets, log }) {
  const { offset, error } = clockOffset(offsets);
  const lines = logLines(log);
  const sent = commitTimes(commits);
  const done = deliveries(sent, reads(lines), offset);
  const out = [];
  if (meta.trim()) out.push(meta.trim(), '');
  out.push(`clock offset ${Math.round(offset)} ms, error ±${Math.ceil(error)} ms`);
  out.push(
    `${done.filter((d) => d.total != null).length} of ${sent.length} sends posted, ` +
      `${done.filter((d) => d.response != null).length} of them by a signal's read (with a timing line)`,
    '',
  );
  out.push('ms                  n    p50    p95    max');
  for (const [name, field] of [
    ['total', 'total'],
    ['commit→signal', 'realtime'],
    ['signal→response', 'response'],
    ['response→posted', 'posted'],
  ]) {
    const s = stats(done.map((d) => d[field]));
    out.push(s ? `${name.padEnd(16)}${[s.n, s.p50, s.p95, s.max].map((v) => String(Math.round(v)).padStart(6)).join(' ')}` : `${name.padEnd(16)} none`);
  }
  const frames = lines.map(({ msg }) => CHANGED.exec(msg)).filter(Boolean).map((m) => Number(m[1]));
  out.push('', frames.length ? `changed frame: ${median(frames)} B (${Math.min(...frames)}–${Math.max(...frames)}, ${frames.length} frames)` : 'changed frame: none logged');
  const bytes = snapshotBytes(lines);
  out.push('');
  if (bytes.length === 0) {
    out.push('snapshot bytes: no "bytes snapshot" line (a debug build of the app logs them)');
  } else {
    out.push('snapshot reads, medians in B:', 'entries connection reads  request(headers+body)  response(headers+body)  uid rx  uid tx');
    for (const b of bytes) {
      out.push(
        `${String(b.entries).padStart(7)} ${b.connection.padEnd(10)} ${String(b.reads).padStart(5)}  ` +
          `${`${b.requestHeaders}+${b.requestBody}`.padStart(21)}  ${`${b.responseHeaders}+${b.responseBody}`.padStart(22)}  ` +
          `${String(b.rx).padStart(6)}  ${String(b.tx).padStart(6)}`,
      );
    }
  }
  const quiet = idle(lines);
  out.push(
    '',
    quiet
      ? `between reads (gaps of 5 min or more, ${quiet.minutes} min): rx ${quiet.rxPerHour} B/h, tx ${quiet.txPerHour} B/h`
      : 'between reads: no gap of 5 min or more with TrafficStats totals',
  );
  return out.join('\n');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const dir = process.argv[2];
  if (!dir) {
    console.error('usage: node tool/measure/parse.mjs <run directory>');
    process.exit(2);
  }
  const read = (name) => (existsSync(join(dir, name)) ? readFileSync(join(dir, name), 'utf8') : '');
  console.log(report({ meta: read('meta.txt'), commits: read('commits.txt'), offsets: read('offsets.txt'), log: read('device.log') }));
}
