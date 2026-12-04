// The browser half of the web end-to-end test. Run web_e2e.sh in this folder,
// not this file: it serves the page and the Edge Function, and passes the
// database and the test user here (CONTRIBUTING). Each check is a row of the
// job summary and of the output: PASS with how long it took, or FAIL.
import { execFileSync } from 'node:child_process';
import { appendFileSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { chromium } from 'playwright';

const { DB_URL, E2E_UID: uid, E2E_PAGE, GITHUB_STEP_SUMMARY: summary } = process.env;
let failed = false;

const sql = (query) =>
  execFileSync('psql', [DB_URL, '-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-c', query], { encoding: 'utf8' }).trim();

function row(check, result, detail) {
  const line = `| ${check} | ${result} | ${detail} |`;
  console.log(line);
  if (summary) appendFileSync(summary, `${line}\n`);
  if (result === 'FAIL') failed = true;
}

// Polls test() each second for up to `seconds`; true once it passed.
async function check(name, seconds, test) {
  const start = Date.now();
  while (!(await test())) {
    if (Date.now() - start >= seconds * 1000) {
      row(name, 'FAIL', `not within ${seconds} s`);
      return false;
    }
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
  row(name, 'PASS', `${Math.round((Date.now() - start) / 1000)} s`);
  return true;
}

// Google Chrome, which has the keys of Google's push service that Chromium
// builds lack, with a profile of its own: Chrome has no push in the incognito
// kind of context that a plain launch makes. Without Playwright's
// --disable-background-networking, which may keep it off that push service.
const context = await chromium.launchPersistentContext(mkdtempSync(join(tmpdir(), 'web-e2e-')), {
  channel: 'chrome',
  headless: false,
  ignoreDefaultArgs: ['--disable-background-networking'],
  // Granted, not prompted: the test cannot click the browser's prompt.
  permissions: ['notifications'],
});
const page = context.pages()[0] ?? (await context.newPage());
page.on('console', (message) => console.log(`page: ${message.text()}`));

// The tags (snapshot ids) of the notifications the browser shows for the page's origin.
const shown = () =>
  page.evaluate(async () => {
    const tags = [];
    for (const registration of await navigator.serviceWorker.getRegistrations()) {
      for (const notification of await registration.getNotifications()) tags.push(notification.tag);
    }
    return tags;
  });

try {
  const start = Date.now();
  const ended = page.waitForEvent('console', { predicate: (m) => m.text().startsWith('e2e: '), timeout: 120_000 });
  await page.goto(E2E_PAGE);
  const result = (await ended.catch(() => null))?.text() ?? 'no answer within 120 s';
  if (result !== 'e2e: started') {
    row('Start: subscribed', 'FAIL', result);
  } else {
    // The push service's host, which says which one the browser subscribed with.
    const host = sql(
      `select split_part(subscription ->> 'endpoint', '/', 3) from public.realtime_push_devices where user_id = '${uid}'`,
    );
    row('Start: subscribed', 'PASS', `${Math.round((Date.now() - start) / 1000)} s, ${host}`);

    sql(`select realtime_push_send('${uid}', 'web-1', 'Hello', 'From SQL')`);
    if (await check('Send: shown', 60, async () => (await shown()).includes('web-1'))) {
      sql(`delete from public.realtime_push_notifications where user_id = '${uid}' and key = 'web-1'`);
      await check('Delete: gone', 60, async () => !(await shown()).includes('web-1'));
    }
  }
} finally {
  await context.close();
}
process.exit(failed ? 1 : 0);
