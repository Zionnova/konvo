// The personal build: no paywall, and the account switcher. Same harness
// as test_cage.js (the source file booted in jsdom, a fake bridge standing
// in for KonvoStore.swift), cut down to what these checks need.
//
//   node test/test_accounts.js      (from wrapper/, after npm install)
const fs = require('fs');
const assert = require('assert');
const { JSDOM } = require('jsdom');

const CAGE = fs.readFileSync(__dirname + '/../src-tauri/src/cage.js', 'utf8');
const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Safari/604.1';

const open = [];
function boot(path, html, opts = {}) {
  const dom = new JSDOM(`<body>${html}</body>`, {
    url: 'https://www.instagram.com' + path,
    runScripts: 'outside-only',
    pretendToBeVisual: true,
  });
  Object.defineProperty(dom.window.navigator, 'userAgent', { value: IPHONE, configurable: true });
  if (!opts.loggedOut) dom.window.document.cookie = 'ds_user_id=1234567';
  dom.window.fetch = () => new Promise(() => {});
  dom.window.localStorage.setItem('konvoNotifyAsked', '1');
  dom.sent = [];
  if (opts.bridge !== false) dom.window.webkit = { messageHandlers: { konvoStore: {
    postMessage: m => { dom.sent.push(m); if (opts.bridge) opts.bridge(m, dom); } } } };
  dom.went = [];
  const q = path.indexOf('?');
  dom.window.__loc = {
    hostname: 'www.instagram.com',
    pathname: q < 0 ? path : path.slice(0, q),
    search: q < 0 ? '' : path.slice(q),
    hash: '',
    href: 'https://www.instagram.com' + path,
    replace: t => dom.went.push(t),
    assign: t => dom.went.push(t),
    reload: () => dom.went.push('reload'),
  };
  dom.window.eval(`(function (location) {${CAGE}})(window.__loc)`);
  open.push(dom);
  return dom;
}
const settle = ms => new Promise(r => setTimeout(r, ms || 1000));
process.on('exit', () => open.forEach(d => d.window.close()));
const tap = (dom, el) => el.dispatchEvent(
  new dom.window.MouseEvent('click', { bubbles: true, cancelable: true }));

const SAVED = [
  { id: '1234567', username: 'me.main', pic: '' },
  { id: '999', username: 'alt_acct', pic: 'https://scontent.cdninstagram.com/v/alt.jpg' },
];
// KonvoStore's account replies, from a list the mock keeps.
function accountBridge(list, current) {
  return (m, dom) => {
    const reply = r => dom.window.__konvoStoreReply(m.id, r);
    if (m.cmd === 'cookieSave') reply({ ok: true, n: 3 });
    if (m.cmd === 'accounts') reply({ ok: true, moved: false, current, accounts: list });
    if (m.cmd === 'accountRemove') {
      list = list.filter(a => a.id !== m.productId);
      reply({ ok: true, moved: m.productId === current, current: m.productId === current ? '' : current, accounts: list });
    }
    if (m.cmd === 'accountSwitch' || m.cmd === 'accountAdd') reply({ ok: true, moved: true, current: '', accounts: list });
  };
}

(async () => {
  // 1. No paywall. A fresh install with no paid cache, whether the bridge
  //    is silent or answers, never mounts the wall at the inbox.
  const silent = boot('/direct/inbox/', '');
  const answered = boot('/direct/inbox/', '', { bridge: (m, d) => {
    if (m.cmd === 'entitlements') d.window.__konvoStoreReply(m.id, { entitled: true });
  } });
  await settle(3500);   // past the 2.5s entitlement timeout and several ticks
  assert(!silent.window.document.getElementById('im-pay'), 'a fresh iPhone inbox must never get the wall');
  assert(!answered.window.document.getElementById('im-pay'), 'an answered bridge must never raise the wall either');
  assert(!answered.sent.some(m => m.cmd === 'products' || m.cmd === 'purchase'),
    'nothing is priced or sold');

  // 2. The switcher. A settled inbox files the account with its username;
  //    tapping the title opens the sheet with the live account checked,
  //    the others switchable, and Add account.
  const inbox = boot('/direct/inbox/',
    '<a href="/direct/t/111/">a</a><span id="me">me.main</span><div role="group">a message</div>',
    { bridge: accountBridge(SAVED.slice(), '1234567') });
  const me = inbox.window.document.getElementById('me');
  me.getBoundingClientRect = () => ({ width: 80, top: 40, bottom: 64, left: 16, right: 96 });
  await settle(2600);
  const save = inbox.sent.find(m => m.cmd === 'cookieSave');
  assert(save && JSON.parse(save.productId).username === 'me.main',
    'the settled inbox must file the account under its username');

  tap(inbox, me);
  await settle(50);
  const doc = inbox.window.document;
  const sheet = doc.getElementById('im-acct-sheet');
  assert(sheet, 'tapping the inbox title must open the account sheet');
  assert(/me\.main/.test(sheet.textContent) && /alt_acct/.test(sheet.textContent), 'both accounts are listed');
  assert(sheet.querySelector('.ima-check'), 'the live account carries the check');
  assert(!sheet.querySelector("[data-sw='1234567']"), 'the live account is not a switch target');
  assert(sheet.querySelector('.ima-av img[src*="cdninstagram.com"]'), 'a saved avatar is shown');
  assert(/Add account/.test(sheet.textContent), 'the signed-in sheet offers Add account');

  // A tap near the title (the chevron beside it) also opens it; the
  // backdrop closes it.
  tap(inbox, sheet);
  assert(!doc.getElementById('im-acct-sheet'), 'the backdrop closes the sheet');
  // With the stories page up, the title underneath is not tappable.
  tap(inbox, doc.getElementById('im-stories'));
  await settle(30);
  assert(doc.getElementById('im-stories-page'), 'the stories page is open');
  tap(inbox, me);
  await settle(50);
  assert(!doc.getElementById('im-acct-sheet'), 'a tap on the stories page never opens the switcher');
  tap(inbox, doc.querySelector("#im-stories-page [data-act='close']"));
  assert(!doc.getElementById('im-stories-page'), 'closed again');
  const nearby = new inbox.window.MouseEvent('click', { bubbles: true, cancelable: true, clientX: 120, clientY: 50 });
  doc.body.dispatchEvent(nearby);
  await settle(50);
  assert(doc.getElementById('im-acct-sheet'), 'the chevron beside the name opens the sheet too');
  assert(nearby.defaultPrevented, "Instagram's own handler never sees the tap");
  const far = new inbox.window.MouseEvent('click', { bubbles: true, cancelable: true, clientX: 300, clientY: 500 });
  tap(inbox, doc.getElementById('im-acct-sheet'));
  doc.body.dispatchEvent(far);
  await settle(50);
  assert(!doc.getElementById('im-acct-sheet') && !far.defaultPrevented, 'a tap elsewhere in the inbox is left alone');

  // On a phone the tap arrives as touch and pointer events first, and
  // Instagram acts on those (its own switcher opened in the simulator,
  // Sep 29). None of them may reach Instagram; the lift opens the sheet.
  const igSaw = [];
  const root = doc.createElement('div');
  doc.body.appendChild(root);
  root.appendChild(me);
  ['touchstart', 'pointerdown', 'pointerup', 'touchend', 'click'].forEach(t =>
    root.addEventListener(t, () => igSaw.push(t)));
  const fire = (type, Ctor) => {
    const ev = new (Ctor || inbox.window.Event)(type, { bubbles: true, cancelable: true });
    if (type.startsWith('touch')) Object.defineProperty(ev, 'changedTouches', { value: [{ clientX: 40, clientY: 50 }] });
    me.dispatchEvent(ev);
    return ev;
  };
  fire('touchstart'); fire('pointerdown', inbox.window.MouseEvent); fire('pointerup', inbox.window.MouseEvent);
  const lift = fire('touchend');
  await settle(50);
  assert.deepStrictEqual(igSaw, [], "Instagram's handlers never see the press on the title");
  assert(lift.defaultPrevented, 'the lift is consumed, so no click follows');
  assert(doc.getElementById('im-acct-sheet'), 'the lift opens the account sheet');
  tap(inbox, doc.getElementById('im-acct-sheet'));

  // Holding the round profile button opens the switcher too; a tap on it
  // still goes to the profile.
  const meBtn = doc.getElementById('im-me');
  meBtn.dispatchEvent(new inbox.window.Event('touchstart', { bubbles: true }));
  await settle(550);
  assert(doc.getElementById('im-acct-sheet'), 'holding the profile button opens the switcher');
  meBtn.dispatchEvent(new inbox.window.Event('touchend', { bubbles: true }));
  const afterHold = new inbox.window.MouseEvent('click', { bubbles: true, cancelable: true });
  meBtn.dispatchEvent(afterHold);
  assert(afterHold.defaultPrevented, 'the click after a hold does not open the profile');
  tap(inbox, doc.getElementById('im-acct-sheet'));

  // The header can paint after the inbox settles (the real page did, Sep
  // 29): the scan finds nothing then, and the first tap on the name must
  // still open the switcher rather than fall through to Instagram.
  const late = boot('/direct/inbox/', '<div id="root"><span id="late">me.main</span></div>',
    { bridge: accountBridge(SAVED.slice(), '1234567') });
  await settle(2600);
  const lateEl = late.window.document.getElementById('late');
  lateEl.getBoundingClientRect = () => ({ width: 80, top: 40, bottom: 64, left: 16, right: 96 });
  const lateSaw = [];
  late.window.document.getElementById('root').addEventListener('pointerdown', () => lateSaw.push('pointerdown'));
  const lateEv = (type, Ctor) => {
    const ev = new (Ctor || late.window.Event)(type, { bubbles: true, cancelable: true });
    Object.defineProperty(ev, type.startsWith('touch') ? 'changedTouches' : 'clientY', { value: type.startsWith('touch') ? [{ clientX: 40, clientY: 50 }] : 50 });
    if (type === 'touchstart') Object.defineProperty(ev, 'touches', { value: [{ clientX: 40, clientY: 50 }] });
    lateEl.dispatchEvent(ev);
  };
  lateEv('touchstart'); lateEv('pointerdown', late.window.MouseEvent); lateEv('touchend');
  await settle(50);
  assert(late.window.document.getElementById('im-acct-sheet'), 'a header painted late is still found on the first tap');
  assert.deepStrictEqual(lateSaw, [], 'and Instagram still never sees the press');

  // The account's photo comes off the page (Instagram's avatar alt text):
  // its own avatar only, never someone else's, never off Instagram's CDN.
  const pics = boot('/direct/inbox/',
    '<span id="me">me.main</span>' +
    '<img alt="someone.else\'s profile picture" src="https://scontent.cdninstagram.com/other.jpg">' +
    '<img alt="me.main\'s profile picture" src="https://evil.example.com/me.jpg">' +
    '<img alt="me.main\'s profile picture" src="https://scontent.cdninstagram.com/me.jpg">',
    { bridge: accountBridge(SAVED.slice(), '1234567') });
  pics.window.document.getElementById('me').getBoundingClientRect =
    () => ({ width: 80, top: 40, bottom: 64, left: 16, right: 96 });
  await settle(2600);
  const picSave = pics.sent.find(m => m.cmd === 'cookieSave' && JSON.parse(m.productId || '{}').pic);
  assert(picSave && JSON.parse(picSave.productId).pic === 'https://scontent.cdninstagram.com/me.jpg',
    "the switcher gets the account's own avatar from the page, from Instagram's CDN only");

  // Remove takes two taps and redraws in place.
  tap(inbox, me);
  await settle(50);
  let rm = doc.querySelector("#im-acct-sheet [data-rm='999']");
  tap(inbox, rm);
  assert(!inbox.sent.some(m => m.cmd === 'accountRemove'), 'the first tap only arms Remove');
  assert(/Remove\?/.test(rm.textContent), 'the armed button says so');
  tap(inbox, rm);
  await settle(50);
  const removed = inbox.sent.find(m => m.cmd === 'accountRemove');
  assert(removed && removed.productId === '999', 'the second tap removes that account');
  assert(!/alt_acct/.test(doc.getElementById('im-acct-sheet').textContent), 'the list redraws without it');

  // Switch and Add hand off to native.
  const switcher = boot('/direct/inbox/', '<span id="me">me.main</span>',
    { bridge: accountBridge(SAVED.slice(), '1234567') });
  const me2 = switcher.window.document.getElementById('me');
  me2.getBoundingClientRect = () => ({ width: 80, top: 40, bottom: 64, left: 16, right: 96 });
  await settle(2600);
  tap(switcher, me2);
  await settle(50);
  tap(switcher, switcher.window.document.querySelector("#im-acct-sheet [data-sw='999'] .ima-name"));
  const sw = switcher.sent.find(m => m.cmd === 'accountSwitch');
  assert(sw && sw.productId === '999', 'tapping an account switches to it');
  assert(switcher.window.document.getElementById('im-acct-card').classList.contains('ima-busy'),
    'the sheet holds still while native swaps the session');
  const adder = boot('/direct/inbox/', '<span id="me">me.main</span>',
    { bridge: accountBridge(SAVED.slice(), '1234567') });
  const me3 = adder.window.document.getElementById('me');
  me3.getBoundingClientRect = () => ({ width: 80, top: 40, bottom: 64, left: 16, right: 96 });
  await settle(2600);
  tap(adder, me3);
  await settle(50);
  tap(adder, adder.window.document.querySelector("#im-acct-sheet [data-act='add']"));
  assert(adder.sent.some(m => m.cmd === 'accountAdd'), 'Add account hands off to native');

  // 3. The login page with accounts saved: the sign-in sheet's left slot
  //    is Cancel, which opens the list without Add account (the page
  //    behind it is already that). With nothing saved there is no Cancel.
  const login = boot('/accounts/login/', '<input type="password">',
    { loggedOut: true, bridge: accountBridge(SAVED.slice(), '') });
  const lonely = boot('/accounts/login/', '<input type="password">',
    { loggedOut: true, bridge: accountBridge([], '') });
  await settle(1800);
  const cancel = login.window.document.querySelector("#im-sheet [data-act='accounts']");
  assert(cancel && /Cancel/.test(cancel.textContent), 'saved accounts put Cancel on the sign-in sheet');
  assert(!lonely.window.document.querySelector("#im-sheet [data-act='accounts']"), 'no saved accounts, no Cancel');
  tap(login, cancel);
  await settle(50);
  const lsheet = login.window.document.getElementById('im-acct-sheet');
  assert(lsheet && lsheet.querySelectorAll('[data-sw]').length === 2, 'every saved account is a way back');
  assert(!/Add account/.test(lsheet.textContent), 'no Add account on the login page');
  assert(!login.sent.some(m => m.cmd === 'cookieSave' && m.productId), 'signed out, nothing is filed');

  // Removing the last one from the login page leaves no sheet and no Cancel.
  for (const id of ['1234567', '999']) {
    const b = login.window.document.querySelector(`#im-acct-sheet [data-rm='${id}']`);
    tap(login, b); tap(login, b);
    await settle(50);
  }
  assert(!login.window.document.getElementById('im-acct-sheet'), 'nothing left, the sheet goes');
  assert(!login.window.document.querySelector("#im-sheet [data-act='accounts']"), 'and Cancel with it');

  console.log('ALL ACCOUNT TESTS PASS');
  process.exit(0);
})().catch(e => { console.error(e); process.exit(1); });
