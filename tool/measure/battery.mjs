// node tool/measure/battery.mjs report <run directory>
// … | node tool/measure/battery.mjs own-batterystats|own-netstats <uid>
//
// Keeps only the app's own lines of the dumps battery.sh takes, and reports what the run cost: estimated
// mAh, wakeups, wakelock time and bytes. README.md, "Battery and data", says what each number is.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';

// `dumpsys batterystats -c`: "9,<uid>,l,<type>,<values>", l for since the last charge or reset. Only the
// types below are kept: others name accounts (sy) and other packages (uid), even on the app's own lines.
const APP_TYPES = ['pwi', 'nt', 'awl', 'wl', 'wua'];

export function ownBatterystats(text, uid) {
  return text
    .split('\n')
    .filter((line) => {
      const [, who, category, type] = line.split(',');
      return category === 'l' && ((who === '0' && type === 'bt') || (who === String(uid) && APP_TYPES.includes(type)));
    })
    .map((line) => `${line.trim()}\n`)
    .join('');
}

/** The app's buckets of `dumpsys netstats --full --uid`, without `ident`, which has the Wi-Fi network's name. */
export function ownNetstats(text, uid) {
  let own = false;
  let out = '';
  for (const line of text.split('\n')) {
    const header = /^\s*ident=.* (uid=(-?\d+) set=\S+ tag=(\S+))\s*$/.exec(line);
    if (header) {
      own = header[2] === String(uid) && header[3] === '0x0';
      if (own) out += `${header[1]}\n`;
    } else if (own && /^\s*st=\d+ rb=/.test(line)) {
      out += `  ${line.trim()}\n`;
    }
  }
  // Counted as 0, a dump that failed or has another format would give wrong bytes a day later.
  if (!out.includes(' st=')) throw new Error(`no netstats lines for uid ${uid}: the dump failed, or the app has not used the network yet`);
  return out;
}

/**
 * Bytes between two dumps, `started` in s since the epoch. Only buckets from 2 h before it, the
 * length of one, so that one Android drops for its age in between does not count against the run.
 */
export function netstatsBytes(before, after, started) {
  const total = (text) => {
    const sum = { rx: 0, tx: 0 };
    for (const [, st, rb, tb] of text.matchAll(/st=(\d+) rb=(\d+).*? tb=(\d+)/g)) {
      if (Number(st) <= started - 7200) continue;
      sum.rx += Number(rb);
      sum.tx += Number(tb);
    }
    return sum;
  };
  const [a, b] = [total(before), total(after)];
  return { rx: b.rx - a.rx, tx: b.tx - a.tx };
}

/** batterystats.txt in numbers. Times in ms. */
export function batteryUse(text) {
  const rows = text.split('\n').filter(Boolean).map((line) => line.trim().split(',').slice(3));
  const of = (type) => rows.filter(([t]) => t === type).map(([, ...values]) => values);
  const [bt] = of('bt');
  if (!bt) throw new Error('batterystats.txt has no bt line: not a dump of "dumpsys batterystats -c"');
  // Android leaves out a line whose values are all 0.
  const nt = (of('nt')[0] ?? []).map(Number);
  const at = (i) => nt[i] ?? 0;
  const power = of('pwi').find(([label]) => label === 'uid');
  return {
    onBattery: Number(bt[1]),
    screenOn: Number(bt[1]) - Number(bt[6]),
    mAh: power ? Number(power[1]) : null,
    alarms: of('wua').reduce((sum, [, count]) => sum + Number(count), 0),
    mobileWakeups: at(12),
    wifiWakeups: at(13),
    wakelock: Number(of('awl')[0]?.[0] ?? 0),
    mobile: { rx: at(0), tx: at(1) },
    wifi: { rx: at(2), tx: at(3) },
  };
}

export function report({ meta, before, after, batterystats }) {
  const value = (key) => Number(new RegExp(`^${key} (\\d+)$`, 'm').exec(meta)?.[1] ?? NaN);
  const run = (value('ended') - value('started')) * 1000;
  if (Number.isNaN(run)) throw new Error('meta.txt needs started and ended: has battery.sh end run?');
  const use = batteryUse(batterystats);
  const data = netstatsBytes(before, after, value('started'));
  const hours = (ms) => `${(ms / 3_600_000).toFixed(2)} h`;
  const out = [
    meta.trim(),
    '',
    `run            ${hours(run)}, ${hours(use.onBattery)} of it on battery, screen on ${hours(use.screenOn)}`,
    `battery level  ${value('level')}% to ${value('level_end')}% (the whole phone)`,
    `estimated use  ${use.mAh == null ? 'none recorded' : `${use.mAh} mAh`}`,
    `wakeups        ${use.alarms} by alarms, ${use.wifiWakeups} by Wi-Fi, ${use.mobileWakeups} by mobile data`,
    `wakelocks      ${(use.wakelock / 1000).toFixed(1)} s`,
    `bytes          rx ${data.rx}, tx ${data.tx} (netstats, the whole run)`,
    `  on battery   rx ${use.wifi.rx + use.mobile.rx}, tx ${use.wifi.tx + use.mobile.tx} (batterystats; mobile data: rx ${use.mobile.rx}, tx ${use.mobile.tx})`,
  ];
  if (use.onBattery < run * 0.9) {
    out.push('', 'On battery for under 90% of the run: the phone was charged, or its stats were reset. Run it again.');
  }
  return out.join('\n');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [command, arg] = process.argv.slice(2);
  const own = { 'own-batterystats': ownBatterystats, 'own-netstats': ownNetstats }[command];
  if (!arg || (!own && command !== 'report')) {
    console.error('usage: node tool/measure/battery.mjs report <run directory>');
    process.exit(2);
  }
  if (own) {
    process.stdout.write(own(readFileSync(0, 'utf8'), arg));
  } else {
    const read = (name) => readFileSync(join(arg, name), 'utf8');
    console.log(report({ meta: read('meta.txt'), before: read('netstats-start.txt'), after: read('netstats-end.txt'), batterystats: read('batterystats.txt') }));
  }
}
