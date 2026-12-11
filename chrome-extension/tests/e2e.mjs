import puppeteer from 'puppeteer-core';
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';

// End-to-end test: loads the unpacked extension into Chrome for Testing (branded
// Chrome no longer accepts --load-extension) and drives test.html.
//   cd chrome-extension/tests && npm i puppeteer-core
//   CHROME=/path/to/chrome-for-testing node e2e.mjs one   # the four choices
//   CHROME=/path/to/chrome-for-testing node e2e.mjs two   # after restart
// Chrome for Testing: npx @puppeteer/browsers install chrome@stable
import os from 'node:os';
import { fileURLToPath } from 'node:url';
const EXT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const PROFILE = path.join(os.tmpdir(), 'popup-guard-e2e-profile');
const CHROME = process.env.CHROME;
if (!CHROME) { console.error('Set CHROME to a Chrome for Testing binary'); process.exit(2); }
const phase = process.argv[2] || 'one';
if (phase === 'one') fs.rmSync(PROFILE, { recursive: true, force: true });

// Tiny static server for test.html; other hosts are answered locally too.
const server = http.createServer((req, res) => {
  const host = req.headers.host || '';
  if (host.startsWith('localhost')) {
    const f = path.join(EXT, req.url.split('?')[0]);
    if (fs.existsSync(f) && fs.statSync(f).isFile()) { res.writeHead(200, { 'content-type': 'text/html' }); return res.end(fs.readFileSync(f)); }
  }
  res.writeHead(200, { 'content-type': 'text/html' });
  res.end(`<title>${host}</title><h1>${host}${req.url}</h1>`);
});
await new Promise((r) => server.listen(8765, r));

const browser = await puppeteer.launch({
  executablePath: CHROME,
  headless: false,
  userDataDir: PROFILE,
  enableExtensions: [EXT],
  ignoreDefaultArgs: ['--disable-popup-blocking'],
  // Route every host to the local server so no real network is needed.
  args: ['--host-resolver-rules=MAP * 127.0.0.1, EXCLUDE localhost', '--window-size=1200,900'],
});
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const errors = [];
let ok = true;
const check = (cond, msg) => { console.log((cond ? 'PASS ' : 'FAIL ') + msg); if (!cond) ok = false; };

async function swTarget() {
  const t = await browser.waitForTarget((t) => t.type() === 'service_worker' && t.url().startsWith('chrome-extension://'), { timeout: 10000 });
  return t;
}
const sw = await (await swTarget()).worker();
sw.on('console', (m) => { if (m.type() === 'error') errors.push('sw: ' + m.text()); });
const extId = new URL(sw.url()).host;
const storage = () => sw.evaluate(() => chrome.storage.sync.get(null));
await sleep(800);

async function tabUrls() {
  const pages = await browser.pages();
  return pages.map((p) => p.url());
}
async function promptFrame(page, timeout = 4000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const f = page.frames().find((f) => f.url().startsWith(`chrome-extension://${extId}/prompt.html`));
    if (f) { try { await f.waitForSelector('#url', { timeout: 1000 }); const u = await f.$eval('#url', (e) => e.textContent); if (u) return { f, u }; } catch (_) {} }
    await sleep(150);
  }
  return null;
}
async function choose(page, action) {
  const p = await promptFrame(page);
  if (!p) return null;
  await sleep(650); // prompt ignores clicks in its first 500 ms
  await p.f.click(`button[data-action="${action}"]`);
  await sleep(800);
  return p.u;
}
async function closeExtraTabs(keep) {
  for (const p of await browser.pages()) if (p !== keep) await p.close();
}

if (phase === 'one') {
  const s0 = await storage();
  check(s0['rule:www.tiktok.com'] === 'Block' && s0['rule:sportsupa.org'] === 'Allow', 'default policies seeded (' + Object.keys(s0).filter((k) => k.startsWith('rule:')).length + ' rules)');
  // Off everywhere by default: the test page has to be turned on first.
  await sw.evaluate(() => chrome.storage.sync.set({ 'site:localhost': true }));

  const page = await browser.newPage();
  page.on('pageerror', (e) => errors.push('page: ' + e.message));
  await closeExtraTabs(page);
  await page.goto('http://localhost:8765/test.html');

  // 1. auto pop-up on load -> Deny
  let u = await choose(page, 'deny');
  check(u === 'https://example.net/', 'auto pop-up on load prompts (' + u + ')');
  check((await tabUrls()).length === 1, 'Deny opened nothing');
  await page.reload();
  await sleep(1500);
  check(!(await promptFrame(page, 1500)), 'Deny cooldown: reload within 10 s does not prompt again');
  check(!(await storage())['rule:example.net'], 'Deny is not remembered');

  // 2. window.open from a click -> Allow
  await page.click('#open');
  u = await choose(page, 'allow');
  check(u === 'https://example.com/', 'window.open prompts (' + u + ')');
  await sleep(500);
  check((await tabUrls()).includes('https://example.com/'), 'Allow opened https://example.com/');
  await page.bringToFront();
  await page.click('#open');
  check(!!(await promptFrame(page)), 'Allow is one-time: second window.open prompts again');
  await choose(page, 'deny');
  await closeExtraTabs(page);

  // 3. target=_blank link -> Allow always
  await page.click('#blank');
  u = await choose(page, 'allowAlways');
  check(u === 'https://example.org/', '_blank link prompts (' + u + ')');
  await sleep(500);
  check((await tabUrls()).includes('https://example.org/'), 'Allow always opened https://example.org/');
  check((await storage())['rule:example.org'] === 'Allow', 'Allow always stored rule:example.org = Allow');
  await closeExtraTabs(page);
  await page.bringToFront();
  await page.click('#blank');
  await sleep(1200);
  check(!(await promptFrame(page, 800)) && (await tabUrls()).includes('https://example.org/'), 'remembered Allow opens the link with no prompt');
  await closeExtraTabs(page);

  // 4. detached link click -> Block
  await page.bringToFront();
  await page.click('#detached');
  u = await choose(page, 'block');
  check(u === 'https://www.iana.org/', 'detached link .click() prompts (' + u + ')');
  check((await tabUrls()).length === 1, 'Block opened nothing');
  check((await storage())['rule:www.iana.org'] === 'Block', 'Block stored rule:www.iana.org = Block');
  await page.click('#detached');
  await sleep(1000);
  check(!(await promptFrame(page, 800)) && (await tabUrls()).length === 1, 'remembered Block drops silently');

  // Others
  await page.click('#form button');
  u = await choose(page, 'allow');
  check(u && u.startsWith('https://www.wikipedia.org/'), 'form target=_blank prompts (' + u + ')');
  await sleep(500);
  check((await tabUrls()).some((x) => x.startsWith('https://www.wikipedia.org/')), 'form Allow opened the target');
  await closeExtraTabs(page);
  await page.bringToFront();
  await page.click('#blankpop');
  await page.click('#defaultblock');
  await sleep(1000);
  check(!(await promptFrame(page, 800)) && (await tabUrls()).length === 1, 'about:blank and default-blocked tiktok dropped silently');
  await page.click('#defaultallow');
  await sleep(1000);
  check((await tabUrls()).some((x) => x.startsWith('https://sportsupa.org')), 'default-allowed sportsupa.org opens directly');
  await closeExtraTabs(page);

  // Pause blocking on localhost via the toolbar popup page
  const pop = await browser.newPage();
  await pop.goto(`chrome-extension://${extId}/popup.html`);
  await sleep(500);
  const listed = await pop.$$eval('#rules li .host', (els) => els.map((e) => e.textContent));
  check(listed.includes('example.org') && listed.includes('www.iana.org'), 'toolbar popup lists remembered rules (' + listed.length + ')');
  await pop.screenshot({ path: path.join(os.tmpdir(), 'popup-guard-popup.png') });
  await pop.close();
  await sw.evaluate(() => chrome.storage.sync.remove('site:localhost'));
  await page.bringToFront();
  await page.reload();
  await sleep(1500);
  check(!(await promptFrame(page, 800)), 'prompt off for the site: no prompt for the auto pop-up');
  await page.click('#defaultblock');
  await page.click('#open');
  await sleep(1000);
  const urls = await tabUrls();
  check(!urls.some((x) => x.includes('tiktok')) && urls.includes('https://example.com/'), 'prompt off: Block rule still drops tiktok, unknown host opens');
  await closeExtraTabs(page);
  await sw.evaluate(() => chrome.storage.sync.set({ 'site:localhost': true }));
  await sleep(11000); // let the example.net deny cooldown lapse
  await page.reload();
  const pf = await promptFrame(page);
  if (pf) await page.screenshot({ path: path.join(os.tmpdir(), 'popup-guard-prompt.png') });
  check(!!pf, 'turned back on + cooldown over: prompt shows again');
}

if (phase === 'two') {
  const s = await storage();
  check(s['rule:example.org'] === 'Allow' && s['rule:www.iana.org'] === 'Block', 'rules survived browser restart');
  check(!s['rule:example.com'] && !s['rule:example.net'], 'one-time choices were not remembered');
  const page = (await browser.pages())[0] || await browser.newPage();
  page.on('pageerror', (e) => errors.push('page: ' + e.message));
  await page.goto('http://localhost:8765/test.html');
  await choose(page, 'deny');
  await page.click('#blank');
  await sleep(1200);
  check((await tabUrls()).includes('https://example.org/'), 'after restart remembered Allow still opens example.org without prompt');
  // remove a rule from the toolbar popup
  const pop = await browser.newPage();
  await pop.goto(`chrome-extension://${extId}/popup.html`);
  await sleep(500);
  await pop.$$eval('#rules li', (lis) => { const li = lis.find((l) => l.querySelector('.host')?.textContent === 'www.iana.org'); li.querySelector('button').click(); });
  await sleep(500);
  check(!(await storage())['rule:www.iana.org'], 'remove button in toolbar popup deletes the rule');
}

console.log(errors.length ? 'ERRORS:\n' + errors.join('\n') : 'no console/page errors');
await browser.close();
server.close();
process.exit(ok && !errors.length ? 0 : 1);
