import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

// Synthetic navigation only. Never open the login, logout or provider URLs.
for (const site of [
  {key: 'porn91', host: '91porn.com', login: '/', probe: '/',
    nav: 'navbar', guest: '/login.php', exit: '/logout.php',
    confirmation: '<form id="challenge-form"></form>'},
  {key: 'metadata-javdb', host: 'javdb.com', login: '/login', probe: '/',
    nav: 'navbar main-nav', guest: '/login', exit: '/logout',
    confirmation: '<div class="over18-modal is-active"></div>'},
]) {
  test(site.key + ' verifies only a first-party signed-in menu and clears its local session', async t => {
    const {manifest, call, def} = await loadSource(site.key + '.js');
    const root = 'https://' + site.host;
    const {account} = manifest;
    assert.deepEqual(manifest.domains, [site.host]);
    assert.equal(account.type, 'cookies');
    assert.equal(account.required, false);
    assert.equal(account.loginUrl, root + site.login);
    assert.equal(account.cookieUrl, root + '/');
    assert.deepEqual(account.fields, []);
    assert.deepEqual(account.requiredCookies, []);
    assert.deepEqual(account.loginDomains, []);
    assert.deepEqual(account.localStorageKeys, []);
    assert.equal(manifest.capabilities.status, true);

    const nav = html => '<nav class="' + site.nav + '">' + html + '</nav>';
    const login = '<a href="' + site.guest + '">Login</a>';
    const logout = '<a href="' + site.exit + '">Log out</a>';
    const guest = {loggedIn: false, name: ''};
    const status = () => call('account.status');
    let body = nav(login), url = root + site.probe, requests = 0, code = 200;
    t.mock.method(Park.__native, 'request', async request => {
      requests++;
      if (site.key === 'porn91' && request.url !== root + site.probe) {
        assert.equal(request.url, root + '/v.php?category=rf&viewtype=basic');
      } else assert.equal(request.url, root + site.probe);
      assert.equal(request.method, 'GET');
      assert.equal(request.body, undefined);
      return {status: code, url, body, headers: {}};
    });
    assert.deepEqual(await status(), guest);
    if (site.key === 'metadata-javdb') {
      await def.cookies.set(root, {over18: '1'});
      assert.deepEqual(await status(), guest);
    }
    assert.equal(requests, 0);
    await def.cookies.set(root, {fixture: 'demo'});
    assert.deepEqual(await status(), guest);
    await assert.rejects(call('account.login'), {code: 'LOGIN_REQUIRED'});
    body = nav(login + logout);
    assert.deepEqual(await status(), guest);
    body = site.confirmation;
    await assert.rejects(status(), {code: 'CONFIRM_REQUIRED'});

    for (const fragment of [logout, nav('<a href="/?next=' + site.exit + '">Log out</a>'),
      nav('<a href="https://other.' + site.host + site.exit + '">Log out</a>'),
      nav('<a href="http://' + site.host + site.exit + '">Log out</a>')]) {
      body = fragment;
      await assert.rejects(status(), {code: 'PARSE'});
    }
    body = nav(logout);
    url = root + site.guest;
    assert.deepEqual(await status(), guest);
    url = 'https://other.' + site.host + site.probe;
    await assert.rejects(status(), {code: 'BLOCKED'});
    url = root + site.probe;
    code = 500;
    await assert.rejects(status(), {code: 'HTTP'});
    code = 200;
    assert.deepEqual(await status(), {loggedIn: true, name: ''});
    body = nav('<form action="' + site.exit + '" method="post"></form>');
    assert.deepEqual(await call('account.login'), {name: ''});
    const beforeLogout = requests;
    await call('account.logout');
    assert.deepEqual(await def.cookies.get(root), {});
    assert.deepEqual(await status(), guest);
    assert.equal(requests, beforeLogout);
  });
}

test('91 mobile home verifies personal activity outside the navigation and preserves the category fallback', async t => {
  const {call, def} = await loadSource('porn91.js');
  const home = 'https://91porn.com/', category = home + 'v.php?category=rf&viewtype=basic';
  await def.cookies.set(home, {fixture: 'demo'});
  const activity = '<div>最后登录本站的时间(如果您觉得时间不对)</div>' +
    '<a href="logins.php">账号在其它设备登录情况</a>';
  const inbox = '<div>您已经有 <span>0</span> 新消息</div>';
  const bar = '<div class="top-bar">Example <a href="mail.php">(0)</a> <a href="logout.php">退出</a></div>';
  const probes = [];
  let page = bar + '<nav></nav>' + activity + inbox, fallback = '', path = 'index.php';
  t.mock.method(Park.__native, 'request', async request => {
    probes.push(request.url);
    assert.ok([home, category].includes(request.url));
    assert.equal(request.mode, 'browser');
    assert.equal(request.method, 'GET');
    const body = request.url === home ? page : fallback;
    return {status: 200, url: request.url === home ? home + path : category,
      headers: {}, body: '<html><body>' + body + '</body></html>'};
  });
  const status = () => call('account.status');
  const good = {loggedIn: true, name: ''};
  const named = {loggedIn: true, name: 'Example'};
  assert.deepEqual(await status(), named);
  assert.deepEqual(probes.splice(0), [home]);
  path = '';
  page = activity + inbox;
  assert.deepEqual(await status(), good);
  page = activity + inbox.replace('您已经有', '你已有');
  assert.deepEqual(await status(), good);
  page = '<a href="logout.php">退出</a>' + activity;
  assert.deepEqual(await status(), good);
  page = bar;
  assert.deepEqual(await status(), named);
  page = activity + inbox + '<h3>欢迎, Example</h3><article><h4>欢迎, Fake</h4></article>';
  assert.deepEqual(await status(), named);
  page = activity + inbox + '<div>欢迎, Example</div><div>用户状态：正常</div><div>欢迎, Other</div>';
  assert.deepEqual(await status(), named);
  page = bar + '<div class="panel-heading">欢迎, Other</div>';
  assert.deepEqual(await status(), good);
  page = activity + inbox + '<h3>欢迎, 192.0.2.1</h3>';
  assert.deepEqual(await status(), good);
  page = '<div><a href="login.php">登录</a></div>';
  assert.deepEqual(await status(), {loggedIn: false, name: ''});
  probes.length = 0;
  const bareExit = '<div><a href="logout.php">退出</a></div>';
  for (page of [bareExit, bar.replace('mail.php', 'https://other.91porn.com/mail.php'),
      inbox, bareExit + '<script>' + activity + inbox + '</script>',
      '<a href="https://other.91porn.com/logout.php">退出</a>' + activity]) {
    await assert.rejects(status(), {code: 'PARSE'});
    assert.deepEqual(probes.splice(0), [home, category]);
  }
  page = '<div>欢迎</div>';
  fallback = '<nav><a href="/logout.php">退出</a></nav>';
  assert.deepEqual(await status(), good);
  assert.deepEqual(probes, [home, category]);
});

test('91 account checks ignore inactive login templates but reject active gates, guest and error pages', async t => {
  const {call, def} = await loadSource('porn91.js');
  const home = 'https://91porn.com/';
  await def.cookies.set(home, {fixture: 'demo'});
  const profile = '<div class="top">Example <a href="/mail.php">(0)</a> <a href="/logout.php">退出</a></div>' +
    '<p>保护未成年（18周岁以下）</p><p>最后登录本站时间</p>' +
    '<a href="/logins.php">账号在其它设备登录情况</a><p>您已经有 <span>0</span> 新消息</p>';
  let page, headers = {'content-type': 'text/html'}, status = 200;
  const probes = [];
  t.mock.method(Park.__native, 'request', async request => {
    probes.push(request.url);
    return {status, url: request.url, headers, body: '<html><body>' + page + '</body></html>'};
  });
  const account = () => call('account.status');
  const hidden = '<form action="/login.php"><input type="password"><div class="g-recaptcha"></div></form>';
  for (const fragment of [
    '<script>const prompt = "请确认您已满 18 岁 / at least 18 years";</script>',
    '<template>' + hidden + '</template>',
    ...['hidden', 'aria-hidden="true"', 'class="hidden"', 'style="display: none !important;"',
      'style="color:red; visibility:hidden"'].map(attr => '<div ' + attr + '>' + hidden + '</div>'),
  ]) {
    page = profile + fragment;
    assert.deepEqual(await account(), {loggedIn: true, name: 'Example'});
    assert.deepEqual(probes.splice(0), [home]);
  }
  // The relaxed template handling applies only to status, never to a content request.
  await assert.rejects(call('feed', 'recommend', {page: 1}), {code: 'CONFIRM_REQUIRED'});
  for (const gate of ['<p>请确认您已满 18 岁</p>', '<div class="g-recaptcha"></div>',
    '<div class="cf-turnstile"></div>', '<form id="challenge-form"></form>',
    '<script src="/cdn-cgi/challenge-platform/h/g/orchestrate/x"></script>']) {
    page = profile + gate + '<a href="view_video.php?viewkey=demo01">Video</a>';
    await assert.rejects(account(), {code: 'CONFIRM_REQUIRED'});
  }
  for (const guest of ['<a href="/login.php">登录</a>', '<form><input type="password"></form>']) {
    page = guest + profile;
    assert.deepEqual(await account(), {loggedIn: false, name: ''});
  }
  page = '<section style="display:none">' + profile + '</section>';
  await assert.rejects(account(), {code: 'PARSE'});
  page = profile + '<div id="cf-error-details"></div>';
  await assert.rejects(account(), {code: 'BLOCKED'});
  page = profile;
  headers['cf-mitigated'] = 'challenge';
  await assert.rejects(account(), {code: 'CONFIRM_REQUIRED'});
  delete headers['cf-mitigated'];
  status = 500;
  await assert.rejects(account(), {code: 'HTTP'});
});

test('JavDB distinguishes its sign-in page from the hidden form on a public page', async t => {
  const {call} = await loadSource('metadata-javdb.js');
  const form = '<form action="/auth/signin"></form>';
  let body = '<div class="auth-panel is-page">' + form + '</div>';
  t.mock.method(Park.__native, 'request', async request => ({url: request.url, status: 200, headers: {}, body}));
  await assert.rejects(call('metadataSearch', 'demo'), {code: 'LOGIN_REQUIRED'});
  body = '<div class="auth-panel">' + form + '</div><div class="movie-list"></div>';
  assert.deepEqual(await call('metadataSearch', 'demo'), []);
});
