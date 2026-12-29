// deno test tool/measure/
import { batteryUse, netstatsBytes, ownBatterystats, ownNetstats, report } from './battery.mjs';

function check(condition, message) {
  if (!condition) throw new Error(message);
}

const same = (actual, expected, what) =>
  check(JSON.stringify(actual) === JSON.stringify(expected), `${what}: ${JSON.stringify(actual)}, not ${JSON.stringify(expected)}`);

// Made-up numbers, in the format of AOSP's BatteryStats.dumpCheckinLocked. The app is uid 10123.
const batterystats = `9,0,i,vers,36,214,AP1A,AP1A
9,0,i,uid,10123,com.example.app
9,0,i,uid,10200,com.other.bank
9,0,l,bt,1,86400000,9000000,86460000,9060000,1700000000000,84600000,7200000,4500,4400,4500,0
9,0,l,pwi,scrn,120,1,0,0
9,10200,l,pwi,uid,99.9,0,0,0
9,10200,l,nt,900,900,900,900,9,9,9,9,0,0,0,0,9,9,0,0,0,0,0,0,0,0
9,10123,l,pwi,uid,12.3,0,0,0.5
9,10123,l,nt,1000,200,30000,4000,10,2,300,40,0,0,0,0,7,55,0,0,0,0,0,0,0,0
9,10123,l,awl,65500,65000
9,10123,l,wl,supabase_realtime_push:fetch,0,f,0,0,0,0,65500,p,290,0,900,65500,65000,bp,290,0,900,65000,0,w,0,0,0,0
9,10123,l,sy,contacts/com.google/someone@example.com,100,1,0,0
9,10123,l,wua,*walarm*:dev.devfrs.supabase_realtime_push.WATCH,280
9,10123,l,wua,*walarm*:other,8
`;

const netstats = (last) => `Active interfaces:
  iface=wlan0 ident=[{type=1, wifiNetworkKey="Home"wpa2-psk}]
Xt stats:
  Complete history:
  ident=[{type=1, wifiNetworkKey="Home"wpa2-psk}] uid=-1 set=ALL tag=0x0
    NetworkStatsHistory: bucketDuration=7200
      st=1699999200 rb=777 rp=7 tb=777 tp=7 op=0
UID stats:
  Pending bytes: 0
  Complete history:
  ident=[{type=1, wifiNetworkKey="Home uid=10123 set=X"wpa2-psk}] uid=10200 set=DEFAULT tag=0x0
    NetworkStatsHistory: bucketDuration=7200
      st=1699999200 rb=888 rp=8 tb=888 tp=8 op=0
  ident=[{type=1, wifiNetworkKey="Home"wpa2-psk}] uid=10123 set=DEFAULT tag=0x0
    NetworkStatsHistory: bucketDuration=7200
      st=1690000000 rb=5000 rp=5 tb=5000 tp=5 op=0
      st=1699999200 rb=100 rp=1 tb=10 tp=1 op=0
${last}  ident=[{type=0}] uid=101230 set=DEFAULT tag=0x0
    NetworkStatsHistory: bucketDuration=7200
      st=1699999200 rb=999 rp=9 tb=999 tp=9 op=0
`;
const before = ownNetstats(netstats(''), 10123);
const after = ownNetstats(
  netstats(`      st=1700006400 rb=2000 rp=1 tb=300 tp=1 op=0
  ident=[{type=0}] uid=10123 set=FOREGROUND tag=0x0
    NetworkStatsHistory: bucketDuration=7200
      st=1700006400 rb=30 rp=1 tb=4 tp=1 op=0
`),
  10123,
);

Deno.test("only the app's lines are kept, and none that name an account, another app or the Wi-Fi network", () => {
  const own = ownBatterystats(batterystats, 10123);
  same(own.trim().split('\n').map((l) => l.split(',')[3]), ['bt', 'pwi', 'nt', 'awl', 'wl', 'wua', 'wua'], 'batterystats');
  check(!/10200|bank|someone/.test(own), own);
  same(before, 'uid=10123 set=DEFAULT tag=0x0\n  st=1690000000 rb=5000 rp=5 tb=5000 tp=5 op=0\n  st=1699999200 rb=100 rp=1 tb=10 tp=1 op=0\n', 'netstats');
});

Deno.test('battery use reads each value from its place in the line', () => {
  same(
    batteryUse(ownBatterystats(batterystats, 10123)),
    {
      onBattery: 86400000,
      screenOn: 1800000,
      mAh: 12.3,
      alarms: 288,
      mobileWakeups: 7,
      wifiWakeups: 55,
      wakelock: 65500,
      mobile: { rx: 1000, tx: 200 },
      wifi: { rx: 30000, tx: 4000 },
    },
    'use',
  );
});

Deno.test('an app that did nothing has 0, and a dump without the bt line fails', () => {
  const use = batteryUse('9,0,l,bt,1,1000,1,1,1,1,1000,1\n');
  same([use.mAh, use.alarms, use.wakelock, use.wifi.rx], [null, 0, 0, 0], 'use');
  let threw = false;
  try {
    batteryUse('');
  } catch {
    threw = true;
  }
  check(threw, 'an empty dump must fail, not give 0');
});

Deno.test('netstats bytes are the difference between the dumps, whatever Android dropped for its age', () => {
  same(netstatsBytes(before, after, 1700000000), { rx: 2030, tx: 304 }, 'bytes');
  same(netstatsBytes(before, after.replace(/.*st=1690000000.*\n/, ''), 1700000000), { rx: 2030, tx: 304 }, 'dropped');
});

Deno.test('a netstats dump without lines of the app fails', () => {
  for (const [dump, uid] of [['', 10123], ["Can't find service: netstats\n", 10123], [netstats(''), 10999]]) {
    let message = '';
    try {
      ownNetstats(dump, uid);
    } catch (e) {
      message = e.message;
    }
    check(message.includes(`no netstats lines for uid ${uid}`), `${JSON.stringify(dump)} must fail, not give 0`);
  }
});

Deno.test('the report gives the real duration, and says when the phone was not on battery', () => {
  const run = (ended) =>
    report({ meta: `label test\nlevel 100\nstarted 1700000000\nlevel_end 70\nended ${ended}\n`, before, after, batterystats: ownBatterystats(batterystats, 10123) });
  const text = run(1700087000);
  check(text.includes('24.17 h, 24.00 h of it on battery, screen on 0.50 h'), text);
  check(text.includes('100% to 70%') && text.includes('12.3 mAh') && text.includes('rx 2030, tx 304'), text);
  check(!text.includes('Run it again'), text);
  check(run(1700200000).includes('Run it again'), 'a phone charged for half the run');
});
