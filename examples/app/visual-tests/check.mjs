import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
assert.ok(args.length === 0 || (args.length === 1 && args[0] === '--update'), 'Usage: node check.mjs [--update]');
const update = args.includes('--update');
const app = fileURLToPath(new URL('../', import.meta.url));
const baselines = fileURLToPath(new URL('./baselines/', import.meta.url));
const results = join(app, 'zig-out', 'visual-tests');
const firefox = process.env.PHANTOM_FIREFOX || 'firefox';
const browserVersion = spawnSync(firefox, ['--version'], { encoding: 'utf8' });
if (browserVersion.error) throw browserVersion.error;
assert.equal(browserVersion.status, 0, browserVersion.stderr);

const build = spawnSync('zig', ['build', '-Dtarget=wasm32-freestanding'], { cwd: app, stdio: 'inherit' });
if (build.error) throw build.error;
assert.equal(build.status, 0, 'Gallery build failed');

const profile = await mkdtemp(join(tmpdir(), 'phantom-visual-'));
const processes = [];
let socket;

function launch(command, args, options, message) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { ...options, stdio: ['ignore', 'pipe', 'pipe'] });
    processes.push(child);
    let output = '';
    const timeout = setTimeout(() => reject(Error(`${command} did not start:\n${output}`)), 15000);
    function onData(chunk) {
      output += chunk;
      const match = output.match(message);
      if (match) {
        clearTimeout(timeout);
        resolve(match[1]);
      }
    }
    child.stdout.on('data', onData);
    child.stderr.on('data', onData);
    child.once('error', error => {
      clearTimeout(timeout);
      reject(error);
    });
    child.once('exit', code => {
      clearTimeout(timeout);
      reject(Error(`${command} exited (${code}):\n${output}`));
    });
  });
}

function connection(url) {
  socket = new WebSocket(url);
  return new Promise((resolve, reject) => {
    let id = 0;
    const requests = new Map();
    socket.addEventListener('open', () => resolve(async (method, params = {}) => {
      const token = ++id;
      const reply = await new Promise((resolve, reject) => {
        const timeout = setTimeout(() => {
          requests.delete(token);
          reject(Error(`Firefox did not respond to ${method}`));
        }, 15000);
        requests.set(token, response => {
          clearTimeout(timeout);
          resolve(response);
        });
        socket.send(JSON.stringify({ id: token, method, params }));
      });
      if (reply.type === 'error') throw Error(`${method}: ${reply.message}`);
      return reply.result;
    }), { once: true });
    socket.addEventListener('error', () => reject(Error(`Couldn't connect to Firefox at ${url}`)), { once: true });
    socket.addEventListener('message', ({ data }) => {
      const reply = JSON.parse(data);
      if (reply.method === 'log.entryAdded' && reply.params.level === 'error') {
        console.error(reply.params.text, reply.params.stackTrace?.callFrames);
      }
      requests.get(reply.id)?.(reply);
      requests.delete(reply.id);
    });
  });
}

try {
  const port = await launch(process.execPath, [join(app, '../../build/serve/node.js')], {
    env: {
      ...process.env,
      PHANTOM_SERVE_DIR: join(app, 'zig-out/dist/org.example.phantom.demo'),
      PHANTOM_SERVE_HOST: '127.0.0.1',
      PHANTOM_SERVE_PORT: '0',
    },
  }, /phantom serve: http:\/\/localhost:(\d+) serving/);
  const endpoint = await launch(firefox, [
    '--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', '0', 'about:blank',
  ], {}, /WebDriver BiDi listening on (ws:\/\/127\.0\.0\.1:\d+)/);

  const prerenderedInput = await fetch(`http://127.0.0.1:${port}/input`);
  assert.ok(prerenderedInput.ok);
  const html = await prerenderedInput.text();
  assert.match(html, /<input\b[^>]*aria-label="Your name"[^>]*aria-describedby="/);
  assert.match(html, /<button\b[^>]*aria-label="Enable name field"[^>]*role="switch"[^>]*aria-checked="true"/);

  const run = await connection(`${endpoint}/session`);
  await run('session.new', { capabilities: {} });
  await run('session.subscribe', { events: ['log.entryAdded'] });
  const { context } = await run('browsingContext.create', { type: 'tab' });

  async function evaluate(fn) {
    const response = await run('script.callFunction', {
      target: { context }, functionDeclaration: fn.toString(), awaitPromise: true,
    });
    assert.equal(response.type, 'success', JSON.stringify(response.exceptionDetails));
    return response.result.value;
  }

  async function waitFor(fn, description) {
    for (let attempt = 0; attempt < 60; attempt++) {
      if (await evaluate(fn)) return;
      await delay(100);
    }
    const state = await evaluate(() => JSON.stringify({
      width: innerWidth,
      first: document.body.firstElementChild?.outerHTML.slice(0, 170),
      scroll: document.querySelector('[data-phantom-scroll]')?.outerHTML.slice(0, 170),
    }));
    throw Error(`Timed out waiting for ${description}: ${state}`);
  }

  async function open(route, width, height) {
    await run('browsingContext.setViewport', { context, viewport: { width, height }, devicePixelRatio: 1 });
    await run('browsingContext.navigate', { context, url: `http://127.0.0.1:${port}${route}`, wait: 'complete' });
    await waitFor(() => document.body.firstElementChild?.getBoundingClientRect().width === innerWidth
      && [...document.querySelectorAll('[data-phantom-scroll]')].some(node => node.style.position === 'absolute'),
    'the live gallery at the requested viewport');
    await evaluate(async () => {
      await document.fonts.ready;
      await Promise.all([...document.images].map(image => image.decode()));
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    });
  }

  async function key(value) {
    await run('input.performActions', {
      context,
      actions: [{ type: 'key', id: 'keys', actions: [{ type: 'keyDown', value }, { type: 'keyUp', value }] }],
    });
  }

  async function accessible(role, name) {
    const { nodes: roots } = await run('browsingContext.locateNodes', {
      context,
      locator: { type: 'css', value: '[data-phantom-accessibility]' },
      maxNodeCount: 1,
    });
    assert.equal(roots.length, 1);
    for (let attempt = 0; attempt < 10; attempt++) {
      const { nodes } = await run('browsingContext.locateNodes', {
        context,
        locator: { type: 'accessibility', value: { role, name } },
        startNodes: [{ sharedId: roots[0].sharedId }],
        maxNodeCount: 2,
      });
      assert.ok(nodes.length < 2, 'Expected a unique accessible ' + role + ' named ' + name);
      if (nodes.length === 1) return nodes[0].sharedId;
      await delay(50);
    }
    assert.fail('Expected an accessible ' + role + ' named ' + name);
  }

  const captures = new Map();
  async function capture(name) {
    const { data } = await run('browsingContext.captureScreenshot', { context });
    captures.set(name, Buffer.from(data, 'base64'));
  }

  await open('/themes', 1240, 760);
  await accessible('radiogroup', 'Gallery theme');
  for (const label of ['Dark', 'Light', 'High contrast']) await accessible('radio', label);
  assert.equal(await evaluate(() => {
    const colors = new Set([...document.querySelectorAll('div')].map(node => getComputedStyle(node).backgroundColor));
    return ['rgb(241, 244, 250)', 'rgb(255, 255, 255)', 'rgb(255, 238, 96)'].every(color => colors.has(color));
  }), true);
  await capture('desktop-themes');
  await evaluate(() => document.querySelector('[role="radio"][aria-label="Dark"]').focus({ preventScroll: true }));
  await focused('Dark');
  await key('\uE014');
  await focused('Light');
  await waitFor(() => {
    const checked = [...document.querySelectorAll('[role="radio"][aria-checked="true"]')];
    return checked.length === 1 && checked[0].getAttribute('aria-label') === 'Light'
      && [...document.querySelectorAll('div')].some(node => getComputedStyle(node).backgroundColor === 'rgb(229, 234, 243)');
  }, 'the Light radio to select and recolor the gallery');
  await key('\uE015');
  await focused('High contrast');
  await waitFor(() => document.querySelector('[role="radio"][aria-label="High contrast"]').getAttribute('aria-checked') === 'true',
    'High contrast to be checked');
  await key('\uE004');
  await focused('Display name');
  await run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE008' },
      { type: 'keyDown', value: '\uE004' }, { type: 'keyUp', value: '\uE004' },
      { type: 'keyUp', value: '\uE008' },
    ] }],
  });
  await focused('High contrast');
  await key('\uE014');
  await focused('Dark');
  await waitFor(() => document.querySelector('[role="radio"][aria-label="Dark"]').getAttribute('aria-checked') === 'true',
    'Right to wrap back to Dark');
  await key('\uE014');
  await focused('Light');
  await evaluate(() => document.querySelector('[role="navigation"] [role="link"][aria-label="Actions"]').focus({ preventScroll: true }));
  await focused('Actions');
  await key('\uE007');
  await waitFor(() => location.pathname === '/actions' && [...document.querySelectorAll('div')]
    .some(node => getComputedStyle(node).backgroundColor === 'rgb(229, 234, 243)'), 'the selected theme to persist on Actions');
  await evaluate(() => document.querySelector('[role="navigation"] [role="link"][aria-label="Themes"]').focus({ preventScroll: true }));
  await focused('Themes');
  await key('\uE007');
  await waitFor(() => location.pathname === '/themes' && document.querySelector('[role="radio"][aria-checked="true"]')
    ?.getAttribute('aria-label') === 'Light', 'the theme picker to retain Light after navigating back');
  await open('/themes', 1240, 760);
  await waitFor(() => document.querySelector('[role="radio"][aria-checked="true"]')
    ?.getAttribute('aria-label') === 'Light', 'Light to survive a fresh page load');
  await evaluate(() => document.querySelector('[role="radio"][aria-label="Dark"]').click());
  await waitFor(() => document.querySelector('[role="radio"][aria-label="Dark"]').getAttribute('aria-checked') === 'true',
    'Dark to be restored for the remaining gallery checks');

  await open('/media', 390, 780);
  assert.equal(await evaluate(() => {
    const positions = ['torii', 'check', 'cross'].map(label =>
      [...document.querySelectorAll('div')].find(node => node.childElementCount === 0 && node.textContent === label)?.getBoundingClientRect().top);
    return positions[0] === positions[1] && positions[2] > positions[1];
  }), true);
  await capture('phone-media');
  await accessible('group', 'torii');
  await evaluate(() => document.querySelector('[role="group"][aria-label="torii"]').focus({ preventScroll: true }));
  await focused('torii');
  await key('\uE015');
  await focused('cross');

  await run('browsingContext.setViewport', { context, viewport: { width: 540, height: 780 }, devicePixelRatio: 1 });
  await waitFor(() => {
    const first = document.querySelector('[role="group"][aria-label="torii"]').getBoundingClientRect();
    const third = document.querySelector('[role="group"][aria-label="cross"]').getBoundingClientRect();
    const fourth = document.querySelector('[role="group"][aria-label="chevron_left"]').getBoundingClientRect();
    return third.top === first.top && fourth.top > first.top;
  }, 'the icon grid to reflow from two to three columns');
  await focused('cross');
  await key('\uE015');
  await focused('chevron_up');

  await run('browsingContext.setViewport', { context, viewport: { width: 1240, height: 760 }, devicePixelRatio: 1 });
  await waitFor(() => location.pathname === '/media' &&
    !!document.querySelector('[role="navigation"][aria-label="Primary navigation"]'),
  'the Media gallery to switch to wide navigation');
  await focused('chevron_up');
  await waitFor(() => {
    const first = document.querySelector('[role="group"][aria-label="torii"]').getBoundingClientRect();
    const sixth = document.querySelector('[role="group"][aria-label="chevron_up"]').getBoundingClientRect();
    const seventh = document.querySelector('[role="group"][aria-label="chevron_down"]').getBoundingClientRect();
    return sixth.top === first.top && seventh.top > first.top;
  }, 'the icon grid to fit six columns on desktop');
  await key('\uE015');
  await focused('rule_horizontal');

  await run('browsingContext.setViewport', { context, viewport: { width: 390, height: 440 }, devicePixelRatio: 1 });
  await waitFor(() => !!document.querySelector('button[aria-label="Open navigation"]'), 'the Media gallery to return to compact navigation');
  await focused('rule_horizontal');
  await waitFor(() => {
    const tile = document.activeElement.getBoundingClientRect();
    return tile.top >= 55 && tile.bottom <= innerHeight + 1;
  }, 'the same icon to stay visible after resizing down');
  await key('\uE013');
  await focused('minus');


  await accessible('button', 'Wallpaper');
  await accessible('button', 'Pixel logo');
  assert.equal(await evaluate(() => [...document.images].some(img => img.src.length > 500_000)), false);
  const viewportSurfaces = () => evaluate(() => [...document.body.firstElementChild.children].filter(node => {
    const rect = node.getBoundingClientRect();
    return node.style.backgroundColor && Math.abs(rect.x) < 1 && Math.abs(rect.y) < 1
      && Math.abs(rect.width - innerWidth) < 1 && Math.abs(rect.height - innerHeight) < 1;
  }).length);
  const closedSurfaces = await viewportSurfaces();
  await evaluate(() => document.querySelector('button[aria-label="Wallpaper"]').focus({ preventScroll: true }));
  await focused('Wallpaper');
  await key('\uE007');
  await accessible('dialog', 'Image viewer');
  await focused('Close viewer');
  await waitFor(() => [...document.images].some(img => img.src.length > 500_000 && img.naturalWidth === 814),
    'the full wallpaper to load on demand');
  assert.equal(await viewportSurfaces(), closedSurfaces + 1, 'the viewer should cover the entire compact viewport');
  const previewStage = () => evaluate(() => {
    const rect = [...document.images].at(-1)?.parentElement?.getBoundingClientRect();
    return rect ? JSON.stringify([rect.x, rect.y, rect.width, rect.height]) : null;
  });
  const wallpaperStage = await previewStage();
  assert.ok(await evaluate(() => {
    const img = [...document.images].find(node => node.naturalWidth === 814);
    const rect = img.getBoundingClientRect();
    return Math.abs(rect.width / rect.height - 814 / 542) < 0.02;
  }), 'the preview should preserve the wallpaper aspect ratio');

  await key('\uE014');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Pixel logo. A four-by-four palette sample.'
    && ![...document.images].some(img => img.src.length > 500_000), 'Right to show the logo and announce its caption');
  await focused('Close viewer');
  assert.ok(wallpaperStage);
  assert.equal(await previewStage(), wallpaperStage, 'the preview stage should keep its dimensions when the image changes');
  await key('\uE012');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'City streets and high-rises at night.',
    'Left to return to the wallpaper');
  const previewGeometry = async () => JSON.parse(await evaluate(() => {
    const image = [...document.images].find(node => node.naturalWidth === 814);
    return JSON.stringify({ image: image.getBoundingClientRect().toJSON(), stage: image.parentElement.getBoundingClientRect().toJSON() });
  }));
  const viewerAction = async (name) => {
    const result = await run('script.callFunction', {
      target: { context },
      functionDeclaration: '(name) => document.querySelector(`button[aria-label="${name}"]`).focus({ preventScroll: true })',
      arguments: [{ type: 'string', value: name }],
      awaitPromise: true,
    });
    assert.equal(result.type, 'success');
    await focused(name);
    await key('\uE007');
  };
  await viewerAction('Actual size');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Zoom 100 percent',
    'Actual size to set the viewer to 100 percent');
  assert.ok(Math.abs((await previewGeometry()).image.width - 814) < 1);
  await viewerAction('Zoom in');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Zoom 125 percent'
    && [...document.querySelectorAll('div')].some(node => node.childElementCount === 0 && node.textContent === '125%'),
  'Zoom in to increase and display the scale');
  await viewerAction('Zoom in');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Zoom 156 percent',
    'a second zoom step to settle before panning');
  const { image: beforeDrag, stage: dragStage } = await previewGeometry();
  const dragX = Math.round(dragStage.left + dragStage.width / 2);
  const dragY = Math.round(dragStage.top + dragStage.height / 2);
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', x: dragX, y: dragY },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerMove', x: dragX - 46, y: dragY - 24, duration: 250 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await focused('Image preview');
  const { image: dragged } = await previewGeometry();
  assert.ok(dragged.left < beforeDrag.left - 35 && dragged.top < beforeDrag.top - 15, 'dragging should pan both axes');
  await key('\uE014');
  const { image: panned, stage: originalStage } = await previewGeometry();
  assert.ok(panned.left < dragged.left - 15, 'Right should pan the focused preview');
  const centerX = (originalStage.left + originalStage.width / 2 - panned.left) / panned.width;
  await run('browsingContext.setViewport', { context, viewport: { width: 860, height: 600 }, devicePixelRatio: 1 });
  await waitFor(() => innerWidth === 860 && !!document.querySelector('[role="navigation"][aria-label="Primary navigation"]'),
    'the open viewer to cross the compact navigation breakpoint');
  await focused('Image preview');
  const { image: resized, stage: resizedStage } = await previewGeometry();
  assert.ok(Math.abs(resized.width - panned.width) < 1, 'resizing should keep the zoom scale');
  assert.ok(Math.abs((resizedStage.left + resizedStage.width / 2 - resized.left) / resized.width - centerX) < 0.005,
    'resizing should keep the source point centered');
  await viewerAction('Zoom out');
  assert.ok((await previewGeometry()).image.width < resized.width);
  await viewerAction('Fit');
  const { image: fitted, stage: fitStage } = await previewGeometry();
  assert.ok(fitted.width <= fitStage.width + 1 && fitted.height <= fitStage.height + 1);
  assert.ok(Math.abs(fitted.left - fitStage.left - (fitStage.width - fitted.width) / 2) < 1);
  await key('\uE014');
  await key('\uE00C');
  await focused('Wallpaper');
  await waitFor(() => !document.querySelector('[role="dialog"][aria-label="Image viewer"]'),
    'Escape to close the viewer and restore its opening thumbnail');

  await open('/actions', 1240, 760);
  for (let i = 0; i < 3; i++) await key('\uE004');
  await waitFor(() => [...document.querySelectorAll('div')].some(node => {
    const style = getComputedStyle(node);
    return style.borderTopWidth === '2px' && style.borderTopColor === 'rgb(125, 207, 255)';
  }), 'the keyboard focus ring');
  await capture('desktop-keyboard-focus');

  const nameFieldWidth = () => evaluate(() => [...document.querySelectorAll('div')].find(node => {
    const style = getComputedStyle(node);
    return style.borderTopColor === 'rgb(106, 114, 150)' && style.borderTopWidth === '1px'
      && Math.round(node.getBoundingClientRect().height) === 45;
  })?.getBoundingClientRect().width);
  await open('/input', 390, 780);
  const compactField = await nameFieldWidth();
  assert.ok(compactField > 320 && compactField < 390, 'Unexpected phone field width: ' + compactField);

  await open('/input', 1240, 760);
  assert.equal(await nameFieldWidth(), 420);
  const nameField = await accessible('textbox', 'Your name');
  await accessible('switch', 'Enable name field');
  for (let i = 0; i < 4; i++) await key('\uE004');
  await key('a');
  await waitFor(() => {
    const input = document.querySelector('input[aria-label="Your name"]');
    const description = document.getElementById(input.getAttribute('aria-describedby'));
    return input.value === 'a' && input.getAttribute('aria-invalid') === 'true'
      && description?.textContent === 'Name must contain at least two characters.';
  }, 'the accessible name validation error');
  assert.equal(await accessible('textbox', 'Your name'), nameField);
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-label')), 'Your name');
  await key('b');
  await waitFor(() => {
    const input = document.querySelector('input[aria-label="Your name"]');
    const description = document.getElementById(input.getAttribute('aria-describedby'));
    return input.value === 'ab' && !input.hasAttribute('aria-invalid')
      && description?.textContent === 'Enter at least two characters.';
  }, 'the valid name and accessible helper text');
  assert.equal(await evaluate(() => {
    const control = document.querySelector('button[role="switch"][aria-label="Enable name field"]');
    const checked = control.getAttribute('aria-checked');
    control.click();
    return checked;
  }), 'true');
  await waitFor(() => document.querySelector('button[role="switch"]').getAttribute('aria-checked') === 'false'
    && document.querySelector('input[aria-label="Your name"]').disabled, 'accessible switch activation and dependent disabled state');
  await evaluate(() => document.querySelector('button[role="switch"]').click());
  await waitFor(() => !document.querySelector('input[aria-label="Your name"]').disabled, 'the name field to be available again');
  await evaluate(() => {
    const input = document.querySelector('input[aria-label="Your name"]');
    input.focus({ preventScroll: true });
    input.value = 'Ada Lovelace';
    input.dispatchEvent(new InputEvent('input', { bubbles: true }));
  });
  await waitFor(() => document.body.innerText.includes('You typed: Ada Lovelace'), 'a browser accessibility edit to reach the widget');
  await evaluate(() => {
    const visual = [...document.querySelectorAll('div[aria-hidden="true"]')].find(node => node.textContent === 'Ada Lovelace');
    visual.scrollIntoView({ block: 'center' });
  });
  const points = JSON.parse(await evaluate(() => {
    const visual = [...document.querySelectorAll('div[aria-hidden="true"]')].find(node => node.textContent === 'Ada Lovelace');
    const at = (index) => {
      const range = document.createRange();
      range.setStart(visual.firstChild, index);
      range.collapse(true);
      const rect = range.getBoundingClientRect();
      return { x: Math.round(rect.left), y: Math.round(rect.top + rect.height / 2) };
    };
    return JSON.stringify({ start: at(0), end: at(3) });
  }));
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', ...points.start },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerMove', ...points.end, duration: 160 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await key('G');
  await waitFor(() => document.body.innerText.includes('You typed: G Lovelace'), 'typing to replace the dragged selection');
  await run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE009' },
      { type: 'keyDown', value: 'z' }, { type: 'keyUp', value: 'z' },
      { type: 'keyUp', value: '\uE009' },
    ] }],
  });
  await waitFor(() => document.body.innerText.includes('You typed: Ada Lovelace'), 'undo to restore the dragged text');

  await run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE008' },
      { type: 'keyDown', value: '\uE03A' }, { type: 'keyUp', value: '\uE03A' },
      { type: 'keyUp', value: '\uE008' },
    ] }],
  });
  await accessible('menu', 'Text editing');
  await accessible('menuitem', 'Copy');
  await key('\uE00C');
  await waitFor(() => document.activeElement.getAttribute('aria-label') === 'Your name'
    && !document.querySelector('[role="menu"][aria-label="Text editing"]'), 'Escape to restore text field focus');
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', ...points.end },
      { type: 'pointerDown', button: 2 },
      { type: 'pointerUp', button: 2 },
    ] }],
  });
  await accessible('menu', 'Text editing');
  await key('\uE00C');

  await accessible('button', 'Text editing options');
  await evaluate(() => document.querySelector('button[aria-label="Text editing options"]').focus({ preventScroll: true }));
  await focused('Text editing options');
  await waitFor(() => [...document.querySelectorAll('div[aria-hidden="true"]')]
    .some(node => node.textContent === 'Text editing options'), 'the editing button tooltip to follow keyboard focus');
  await key('\uE00C');
  await focused('Text editing options');
  await waitFor(() => ![...document.querySelectorAll('div[aria-hidden="true"]')]
    .some(node => node.textContent === 'Text editing options'), 'Escape to dismiss the editing tooltip');
  await key('\uE007');
  await accessible('menu', 'Text editing');
  await key('\uE00C');
  await focused('Editing practice');

  await accessible('form', 'Feedback form');
  await accessible('textbox', 'Contact name');
  await accessible('textbox', 'Feedback');
  assert.equal(await evaluate(() => {
    const fields = [...document.querySelector('[role="form"]').querySelectorAll('input, textarea')];
    return fields.length === 2 && fields.every(field => field.getAttribute('aria-required') === 'true'
      && !field.hasAttribute('aria-invalid'));
  }), true);
  await evaluate(() => document.querySelector('button[aria-label="Submit feedback"]').focus({ preventScroll: true }));
  await focused('Submit feedback');
  await key('\uE007');
  await focused('Contact name');
  await waitFor(() => {
    const name = document.activeElement;
    const message = document.querySelector('textarea[aria-label="Feedback"]');
    const error = field => document.getElementById(field.getAttribute('aria-describedby'))?.textContent;
    return name.getAttribute('aria-invalid') === 'true' && message.getAttribute('aria-invalid') === 'true'
      && error(name) === 'Enter a name with at least two characters.'
      && error(message) === 'Enter feedback before submitting.';
  }, 'both invalid fields to expose their own errors');
  await waitFor(() => {
    const visibleError = [...document.querySelectorAll('div[aria-hidden="true"]')]
      .find(node => node.textContent === 'Enter a name with at least two characters.');
    const rect = visibleError?.getBoundingClientRect();
    return rect?.height > 0 && rect.top >= 0 && rect.bottom <= innerHeight;
  }, 'the first invalid field to scroll its inline error into view');


  for (const letter of 'Ada') await key(letter);
  await waitFor(() => !document.activeElement.hasAttribute('aria-invalid'), 'fixing the name to clear its error');
  await key('\uE007');
  await focused('Feedback');
  await key(' ');
  await key('\uE007');
  await waitFor(() => document.activeElement.value === ' \n', 'Enter to add a line within the feedback field');
  await key('\uE004');
  await focused('Submit feedback');
  await key('\uE007');
  await focused('Feedback');
  assert.equal(await evaluate(() => document.querySelector('input[aria-label="Contact name"]').value), 'Ada');
  assert.equal(await evaluate(() => document.activeElement.value), ' \n');
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-invalid')), 'true');

  for (const letter of 'Useful') await key(letter);
  await key('\uE004');
  await focused('Submit feedback');
  await key('\uE007');
  await focused('Submit feedback');
  await waitFor(() => document.querySelector('[role="status"]').textContent === 'Feedback accepted.',
    'successful submission to reach the live region');
  assert.equal(await evaluate(() => {
    const form = document.querySelector('[role="form"]');
    return !form.querySelector('[aria-invalid]') && form.querySelector('input').value === 'Ada'
      && form.querySelector('textarea').value === ' \nUseful';
  }), true);

  await open('/settings', 1240, 760);
  async function focused(label) {
    const activeName = () => evaluate(() => {
      const control = document.activeElement;
      return control.getAttribute('data-phantom-focused') === 'true' ? control.getAttribute('aria-label') : null;
    });
    for (let attempt = 0; attempt < 30; attempt++) {
      if (await activeName() === label) return;
      await delay(50);
    }
    assert.equal(await activeName(), label);
  }
  await evaluate(() => document.querySelector('button[aria-label="Notification frequency"]').focus());
  await focused('Notification frequency');
  await key('\uE007');
  await focused('Daily');
  await accessible('listbox', 'Notification frequency');
  await accessible('option', 'Daily');
  const frequencyValue = () => {
    const trigger = document.querySelector('button[aria-label="Notification frequency"]');
    return document.getElementById(trigger.getAttribute('aria-describedby'))?.textContent;
  };
  assert.equal(await evaluate(frequencyValue), 'Daily');
  assert.ok(await evaluate(() => {
    const trigger = document.querySelector('button[aria-label="Notification frequency"]');
    return trigger.getAttribute('aria-haspopup') === 'listbox' && trigger.getAttribute('aria-expanded') === 'true'
      && document.querySelector('[role="option"][aria-label="Daily"]').getAttribute('aria-selected') === 'true'
      && document.querySelector('[role="option"][aria-label="Hourly"]').disabled;
  }));
  await waitFor(() => {
    const trigger = document.querySelector('button[aria-label="Notification frequency"]').getBoundingClientRect();
    const menu = [...document.querySelectorAll('[data-phantom-scroll]')].find(node =>
      node.textContent.includes('Immediately') && node.textContent.includes('Weekly'))?.getBoundingClientRect();
    return menu && menu.top > trigger.bottom && menu.top - trigger.bottom <= 25
      && menu.left >= trigger.left && menu.left - trigger.left <= 17;
  }, 'the desktop menu to open just below Notification frequency');
  await key('\uE011');
  await focused('Immediately');
  await key('\uE015');
  await focused('Daily');
  await key('\uE010');
  await focused('Weekly');
  await key('\uE015');
  await focused('Immediately');
  await key('\uE013');
  await focused('Weekly');
  await key('d');
  await focused('Daily');
  await key('\uE00C');
  await focused('Notification frequency');
  assert.equal(await evaluate(frequencyValue), 'Daily');
  await key('\uE015');
  await focused('Daily');
  await key('w');
  await focused('Weekly');
  await key('\uE007');
  await focused('Notification frequency');
  assert.equal(await evaluate(frequencyValue), 'Weekly');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Weekly',
    'the committed frequency to reach the live region');

  await evaluate(() => document.querySelector('button[aria-label="Reset preferences"]').focus());
  await focused('Reset preferences');
  await key('\uE007');
  await focused('Cancel');
  await accessible('dialog', 'Reset preferences?');
  const fullDialogBackdrop = () => [...document.querySelectorAll('div')].some(node =>
    node.style.backgroundColor === 'rgba(0, 0, 0, 0.56)');
  await waitFor(fullDialogBackdrop, 'the dialog backdrop to finish fading in');
  await capture('desktop-dialog-focus');
  await run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE008' },
      { type: 'keyDown', value: '\uE004' }, { type: 'keyUp', value: '\uE004' },
      { type: 'keyUp', value: '\uE008' },
    ] }],
  });
  await focused('Reset');
  await key('\uE004');
  await focused('Cancel');
  await key('\uE00C');
  await focused('Reset preferences');

  await accessible('slider', 'Text size');
  await key('\uE004');
  await focused('Reset appearance');
  await key('\uE004');
  await focused('Text size');
  const sliderValue = () => evaluate(() => document.querySelector('input[type="range"][aria-label="Text size"]').valueAsNumber);
  assert.deepEqual(await evaluate(() => {
    const slider = document.querySelector('input[type="range"]');
    return [slider.min, slider.max, slider.step, slider.getAttribute('aria-valuetext')].join(',');
  }), '75,150,5,100 percent');
  const previewHeight = () => evaluate(() => [...document.querySelectorAll('div')]
    .find(node => node.childElementCount === 0 && node.textContent === 'The quick brown fox jumps over the lazy dog.')
    ?.getBoundingClientRect().height);
  const originalPreviewHeight = await previewHeight();
  await key('\uE014');
  assert.equal(await sliderValue(), 105);
  await key('\uE011');
  assert.equal(await sliderValue(), 75);
  await key('\uE010');
  assert.equal(await sliderValue(), 150);
  assert.ok(await previewHeight() > originalPreviewHeight);
  await evaluate(() => {
    const slider = document.activeElement;
    slider.valueAsNumber = 120;
    slider.dispatchEvent(new Event('input', { bubbles: true }));
  });
  await waitFor(() => document.activeElement.getAttribute('aria-valuetext') === '120 percent',
    'the native range input to update the Phantom slider');
  const sliderPoints = (await evaluate(() => {
    const rect = document.activeElement.getBoundingClientRect();
    return [rect.left + rect.width / 2, rect.right + 12, rect.top + rect.height / 2].map(Math.round).join(',');
  })).split(',').map(Number);
  const [from, to, y] = sliderPoints;
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', x: from, y },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerMove', x: to, y, duration: 80 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await waitFor(() => document.activeElement.getAttribute('aria-valuetext') === '150 percent',
    'dragging beyond the slider track to stop at its maximum');

  await key('\uE004');
  await evaluate(() => document.querySelector('button[aria-label="Reset preferences"]').focus());
  await focused('Reset preferences');
  await key('\uE007');
  await focused('Cancel');
  await key('\uE004');
  await focused('Reset');
  await key('\uE007');
  await focused('Reset preferences');
  assert.equal(await sliderValue(), 100);

  await accessible('button', 'Notification defaults');
  const disclosureState = () => evaluate(() => document.querySelector('button[aria-label="Notification defaults"]').getAttribute('aria-expanded'));
  assert.equal(await disclosureState(), 'false');
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="Reset frequency to Daily"]') !== null), false);
  await key('\uE004');
  await focused('Reset appearance');
  await key('\uE004');
  await focused('Text size');
  await key('\uE004');
  await focused('Reduce motion');
  await key('\uE004');
  await focused('Notification defaults');
  await key(' ');
  await waitFor(() => {
    const toggle = document.activeElement;
    const controls = document.getElementById(toggle.getAttribute('aria-controls'));
    return toggle.getAttribute('aria-expanded') === 'true' && !!controls?.querySelector('button[aria-label="Reset frequency to Daily"]');
  }, 'Space to expand the controlled Settings content');
  await key('\uE004');
  await focused('Reset frequency to Daily');
  await accessible('button', 'Reset frequency to Daily');
  await key('\uE007');
  await focused('Notification defaults');
  assert.equal(await disclosureState(), 'false');
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="Reset frequency to Daily"]') !== null), false);
  await key('\uE007');
  assert.equal(await disclosureState(), 'true');
  await key('\uE007');
  assert.equal(await disclosureState(), 'false');
  await focused('Notification defaults');


  const disclosureTravel = () => evaluate(async () => {
    const toggle = document.querySelector('button[aria-label="Notification defaults"]');
    toggle.click();
    const positions = [];
    const until = performance.now() + 350;
    do {
      await new Promise(resolve => requestAnimationFrame(resolve));
      const action = document.querySelector('button[aria-label="Reset frequency to Daily"]');
      if (action) positions.push(action.getBoundingClientRect().top - toggle.getBoundingClientRect().bottom);
    } while (performance.now() < until);
    toggle.click();
    return positions.length > 1 ? Math.max(...positions) - Math.min(...positions) : -1;
  });
  assert.ok(await disclosureTravel() > 3, 'The disclosure should slide into view by default');
  await waitFor(() => document.querySelector('button[aria-label="Notification defaults"]').getAttribute('aria-expanded') === 'false',
    'the animated disclosure to close before changing the motion preference');
  await evaluate(() => document.querySelector('button[aria-label="Reduce motion"]').focus({ preventScroll: true }));
  await focused('Reduce motion');
  await key(' ');
  await waitFor(() => document.activeElement.getAttribute('aria-checked') === 'true', 'Reduce motion to remain focused and checked');
  const reducedTravel = await disclosureTravel();
  assert.ok(reducedTravel >= 0 && reducedTravel < 0.5, 'The disclosure should appear at its final position with reduced motion');
  await waitFor(() => document.querySelector('button[aria-label="Notification defaults"]').getAttribute('aria-expanded') === 'false',
    'the disclosure to close with reduced motion');
  await evaluate(() => document.querySelector('button[aria-label="Reset preferences"]').focus());
  await focused('Reset preferences');
  await key('\uE007');
  await focused('Cancel');
  assert.ok(await evaluate(fullDialogBackdrop), 'The reduced-motion dialog should open with a fully visible backdrop');
  await key('\uE00C');
  await focused('Reset preferences');
  assert.ok(await evaluate(() => !document.body.innerText.includes('Reset preferences?')),
    'The reduced-motion dialog should disappear when focus returns');
  await evaluate(() => document.querySelector('[role="navigation"] [role="link"][aria-label="Actions"]').focus({ preventScroll: true }));
  await focused('Actions');
  await key('\uE007');
  await waitFor(() => location.pathname === '/actions', 'navigating away while reduced motion is enabled');
  await evaluate(() => document.querySelector('[role="navigation"] [role="link"][aria-label="Settings"]').focus({ preventScroll: true }));
  await focused('Settings');
  await key('\uE007');
  await waitFor(() => location.pathname === '/settings' &&
    document.querySelector('button[aria-label="Reduce motion"]')?.getAttribute('aria-checked') === 'true',
  'the motion preference to survive gallery navigation');

  await open('/settings', 1240, 760);
  await waitFor(() => document.querySelector('button[aria-label="Reduce motion"]').getAttribute('aria-checked') === 'true',
    'Reduce Motion to survive a fresh page load');
  await evaluate(() => document.querySelector('button[aria-label="Reduce motion"]').click());
  await waitFor(() => document.querySelector('button[aria-label="Reduce motion"]').getAttribute('aria-checked') === 'false',
    'motion to be restored for the remaining gallery checks');

  await open('/scrolling', 390, 780);
  await accessible('heading', 'Batch 1');
  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const first = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Batch 1');
    document.documentElement.dataset.headerInset = first.getBoundingClientRect().top - list.getBoundingClientRect().top;
    list.scrollTop = 100;
  });
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const first = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Batch 1');
    return list.scrollTop >= 99 && Math.abs(first?.getBoundingClientRect().top - list.getBoundingClientRect().top
      - Number(document.documentElement.dataset.headerInset)) < 1;
  }, 'Batch 1 to stay pinned as its rows scroll');
  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    list.scrollTop = 260;
  });
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    return list.scrollTop >= 259 && list.textContent.includes('Batch 2');
  }, 'the next batch heading to mount in the overscan region');

  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const next = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Batch 2');
    const top = next.getBoundingClientRect().top - list.getBoundingClientRect().top;
    list.scrollTop += top - Number(document.documentElement.dataset.headerInset) - 12;
  });
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const [first, next] = ['Batch 1', 'Batch 2'].map(label =>
      [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === label)?.getBoundingClientRect().top);
    const top = list.getBoundingClientRect().top + Number(document.documentElement.dataset.headerInset);
    return Math.abs(next - top - 12) < 1 && Math.abs(next - first - 32) < 1;
  }, 'Batch 2 to push Batch 1 out of the pinned position');
  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    list.scrollTop += 24;
  });
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const next = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Batch 2');
    return Math.abs(next?.getBoundingClientRect().top - list.getBoundingClientRect().top
      - Number(document.documentElement.dataset.headerInset)) < 1;
  }, 'Batch 2 to become the pinned header');
  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    list.scrollTop = 0;
  });
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    return list.scrollTop === 0 && list.textContent.includes('Row 4');
  }, 'the grouped list to return to the beginning');

  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const row = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Row 4');
    const relativeY = row.getBoundingClientRect().top - list.getBoundingClientRect().top;
    list.scrollTop = relativeY + 7;
    document.documentElement.dataset.listStart = list.scrollTop;
  });
  await evaluate(() => document.querySelector('button[aria-label="Expand row 1"]').click());
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const row = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Row 4');
    const y = row?.getBoundingClientRect().top - list.getBoundingClientRect().top;
    return document.querySelector('button[aria-label="Expand row 1"]').getAttribute('aria-checked') === 'true'
      && list.scrollTop > Number(document.documentElement.dataset.listStart) + 40 && Math.abs(y + 7) < 1;
  }, 'a row above the viewport to grow without moving the first visible row');
  await evaluate(() => document.querySelector('button[aria-label="Expand row 1"]').click());
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const row = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Row 4');
    const y = row?.getBoundingClientRect().top - list.getBoundingClientRect().top;
    return document.querySelector('button[aria-label="Expand row 1"]').getAttribute('aria-checked') === 'false'
      && Math.abs(list.scrollTop - Number(document.documentElement.dataset.listStart)) < 1 && Math.abs(y + 7) < 1;
  }, 'the same row to stay in place after the earlier row collapses');


  await evaluate(() => document.querySelector('button[aria-label="Jump to end"]').click());
  await waitFor(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    const row = [...list.querySelectorAll('div')].find(node => node.style.whiteSpace === 'pre' && node.textContent === 'Row 10000');
    return row && row.getBoundingClientRect().bottom <= list.getBoundingClientRect().bottom + 1
      && list.scrollHeight - list.clientHeight - list.scrollTop < 2
      && document.querySelectorAll('[role="group"][aria-label^="Row "]').length < 100;
  }, 'the variable-height list to reach its last row while mounting only nearby rows');
  await evaluate(() => {
    const list = [...document.querySelectorAll('[data-phantom-scroll]')].find(node => node.scrollHeight > 10000);
    list.scrollTop = 0;
  });
  await waitFor(() => !!document.querySelector('[role="group"][aria-label="Row 1"]'), 'Row 1 to mount again after scrolling back');
  await evaluate(() => document.querySelector('[role="group"][aria-label="Row 1"]').focus({ preventScroll: true }));
  await focused('Row 1');
  for (let row = 2; row <= 12; row++) {
    await key('\uE015');
    await focused('Row ' + row);
  }
  await key('\uE013');
  await focused('Row 11');
  await waitFor(() => {
    return [...document.querySelectorAll('[data-phantom-scroll] div')].some(row => {
      if (row.textContent !== 'Row 11') return false;
      const inner = row.closest('[data-phantom-scroll]');
      const outer = inner?.parentElement.closest('[data-phantom-scroll]');
      if (!inner?.scrollTop || !outer) return false;
      const target = row.getBoundingClientRect();
      const innerBounds = inner.getBoundingClientRect();
      const outerBounds = outer.getBoundingClientRect();
      return target.height > 0 && target.top >= Math.max(innerBounds.top + 32, outerBounds.top) - 1
        && target.bottom <= Math.min(innerBounds.bottom, outerBounds.bottom) + 1;
    });
  }, 'arrow focus to stay visible after the ListView recycles rows');
  await evaluate(() => document.querySelector('button[aria-label="Focus target 11"]').focus({ preventScroll: true }));
  await focused('Focus target 11');
  await key('\uE004');
  await focused('Focus target 12');
  await waitFor(() => {
    const row = [...document.querySelectorAll('div[aria-hidden="true"]')].find(node => node.textContent === 'Focus target 12');
    const inner = row?.closest('[data-phantom-scroll]');
    const outer = inner?.parentElement.closest('[data-phantom-scroll]');
    if (!inner?.scrollTop || !outer?.scrollTop) return false;
    const target = row.getBoundingClientRect();
    const innerBounds = inner.getBoundingClientRect();
    const outerBounds = outer.getBoundingClientRect();
    return target.top >= Math.max(innerBounds.top, outerBounds.top) - 1
      && target.bottom <= Math.min(innerBounds.bottom, outerBounds.bottom) + 1;
  }, 'Tab to reveal the last control inside both scroll views');

  await evaluate(() => document.querySelector('[aria-label="Tile 1"]').focus({ preventScroll: true }));
  await focused('Tile 1');
  await key('\uE014');
  await focused('Tile 2');
  for (let tile = 8; tile <= 44; tile += 6) {
    await key('\uE015');
    await focused('Tile ' + tile);
  }
  await waitFor(() => {
    const cell = [...document.querySelectorAll('[data-phantom-scroll] div')]
      .find(node => node.childElementCount === 0 && node.textContent === '44');
    const grid = cell?.closest('[data-phantom-scroll]');
    const page = grid?.parentElement.closest('[data-phantom-scroll]');
    if (!grid?.scrollTop || !page?.scrollTop) return false;
    const tile = cell.getBoundingClientRect();
    const inner = grid.getBoundingClientRect();
    const outer = page.getBoundingClientRect();
    return tile.top >= Math.max(inner.top, outer.top) - 1 && tile.bottom <= Math.min(inner.bottom, outer.bottom) + 1;
  }, 'arrow focus to reveal a tile in both the grid and page');

  await open('/input', 390, 330);
  await accessible('heading', 'Input');
  assert.equal(await evaluate(() => document.querySelector('[role="heading"][aria-label="Input"]').getAttribute('aria-level')), '1');
  assert.equal(await evaluate(() => document.querySelectorAll('[role="navigation"]').length), 0);
  const navigationTooltipPoint = () => {
    const text = [...document.querySelectorAll('div[aria-hidden="true"]')]
      .find(node => node.textContent === 'Open navigation');
    if (!text) return '';
    const bounds = text.getBoundingClientRect();
    if (bounds.left < 0 || bounds.right > innerWidth || bounds.top < 0 || bounds.bottom > innerHeight) return '';
    return JSON.stringify({ x: Math.round(bounds.x + bounds.width / 2), y: Math.round(bounds.y + bounds.height / 2) });
  };
  const hoverAt = async (point) => run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', ...point },
    ] }],
  });
  await hoverAt({ x: 30, y: 24 });
  await waitFor(navigationTooltipPoint, 'the navigation tooltip to appear on hover inside the viewport');
  await hoverAt(JSON.parse(await evaluate(navigationTooltipPoint)));
  await delay(250);
  assert.ok(await evaluate(navigationTooltipPoint), 'The tooltip should stay visible when hovered');
  await hoverAt({ x: 380, y: 290 });
  await waitFor(() => ![...document.querySelectorAll('div[aria-hidden="true"]')]
    .some(node => node.textContent === 'Open navigation'), 'the navigation tooltip to fade away after the pointer leaves');
  await key('\uE004');
  await focused('Open navigation');
  await waitFor(navigationTooltipPoint, 'the navigation tooltip to appear on keyboard focus');
  await key('\uE007');
  await focused('Input');
  await accessible('dialog', 'Navigation');
  assert.equal(await evaluate(() => document.querySelectorAll('[role="dialog"] [role="navigation"]').length), 1);
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-current')), 'page');
  await key('\uE011');
  await focused('Text');
  await key('\uE013');
  await focused('Settings');
  await waitFor(() => {
    const row = [...document.querySelectorAll('div[aria-hidden="true"]')].find(node => node.textContent === 'Settings');
    const viewport = row?.closest('[data-phantom-scroll]');
    return viewport?.scrollTop > 0 && row.getBoundingClientRect().bottom <= viewport.getBoundingClientRect().bottom;
  }, 'the drawer to scroll to the focused destination');
  await key('\uE004');
  await focused('Text');
  await key('\uE00C');
  await focused('Open navigation');
  assert.equal(await evaluate(() => !!document.querySelector('[aria-label="Navigation"][role="dialog"]')), false);
  await key('\uE007');
  await focused('Input');
  await key('\uE015');
  await focused('Actions');
  await key('\uE007');
  await waitFor(() => location.pathname === '/actions', 'Enter to navigate to Actions');
  await focused('Open navigation');

  await open('/layout', 1240, 760);
  await accessible('heading', 'Layout');
  await accessible('main', 'Main content');
  await accessible('navigation', 'Primary navigation');
  await accessible('heading', 'Sortable table of 3,000 records');
  assert.equal(await evaluate(() => document.querySelectorAll('[role="navigation"] a, [role="navigation"] [role="link"]').length), 9);
  assert.equal(await evaluate(() => {
    const main = document.querySelector('[role="main"]');
    return main.querySelector('[role="heading"][aria-level="1"]').getAttribute('aria-label') === 'Layout'
      && main.querySelector('[role="heading"][aria-label="Sortable table of 3,000 records"]').getAttribute('aria-level') === '2';
  }), true);
  await accessible('separator', 'Resize records and details');
  await evaluate(() => document.querySelector('[role="separator"]').focus({ preventScroll: true }));
  await focused('Resize records and details');
  const splitValue = () => evaluate(() => Number(document.activeElement.getAttribute('aria-valuenow')));
  const splitStart = await splitValue();
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-orientation')), 'vertical');
  await key('\uE014');
  assert.ok(await splitValue() > splitStart, 'Right Arrow should expand the records pane');
  await key('\uE011');
  await waitFor(() => document.activeElement.getAttribute('aria-valuenow') === document.activeElement.getAttribute('aria-valuemin'),
    'Home to clamp the split at the minimum records width');
  const splitMinimum = await splitValue();
  await key('\uE010');
  await waitFor(() => document.activeElement.getAttribute('aria-valuenow') === document.activeElement.getAttribute('aria-valuemax'),
    'End to clamp the split at the minimum details width');
  const splitMaximum = await splitValue();
  const handle = JSON.parse(await evaluate(() => {
    const rect = document.activeElement.getBoundingClientRect();
    return JSON.stringify({ x: Math.round(rect.left + rect.width / 2), y: Math.round(Math.min(rect.bottom, innerHeight) - 25) });
  }));
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', ...handle },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerMove', x: handle.x - 100, y: handle.y, duration: 100 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  const draggedSplit = await splitValue();
  assert.ok(draggedSplit > splitMinimum && draggedSplit < splitMaximum, 'Dragging should resize between the bounds');
  await evaluate(() => document.querySelector('button[aria-label="Batch"]').focus({ preventScroll: true }));
  await focused('Batch');
  await key('\uE004');
  await focused('Units');
  await key('\uE004');
  await focused('Batch 1');
  assert.equal(await evaluate(() => document.activeElement.getAttribute('role')), 'gridcell');
  await key('\uE014');
  await focused('North');
  await key('\uE015');
  await focused('South');
  await key('\uE013');
  await focused('North');
  await key('\uE012');
  await focused('Batch 1');
  await key(' ');
  await waitFor(() => document.body.innerText.includes('1 selected'), 'Space to select the focused record');
  await waitFor(() => document.body.innerText.includes('Region: North') && document.body.innerText.includes('Units: 0'),
    'the details pane to show the selected record');

  await run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE008' },
      { type: 'keyDown', value: '\uE015' }, { type: 'keyUp', value: '\uE015' },
      { type: 'keyDown', value: '\uE015' }, { type: 'keyUp', value: '\uE015' },
      { type: 'keyDown', value: '\uE013' }, { type: 'keyUp', value: '\uE013' },
      { type: 'keyUp', value: '\uE008' },
    ] }],
  });
  await focused('Batch 2');
  await waitFor(() => document.body.innerText.includes('2 selected'), 'Shift+Arrow to shrink the selection range');
  await evaluate(() => document.querySelector('button[aria-label="Batch"]').focus({ preventScroll: true }));
  await focused('Batch');
  await key('\uE007');
  await focused('Batch ↑');
  await key('\uE007');
  await focused('Batch ↓');
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-sort')), 'descending');
  await key('\uE004');
  await focused('Units');
  await key('\uE004');
  await focused('Batch 2');
  assert.equal(await evaluate(() => document.activeElement.closest('[role="row"]').getAttribute('aria-selected')), 'true');
  await waitFor(() => document.body.innerText.includes('2 selected'), 'sorting to preserve the selected records');
  await key('\uE013');
  await focused('Batch 3');
  const mountedRecords = await evaluate(() => document.querySelectorAll('[role="row"][aria-label^="Batch "]').length);
  assert.ok(mountedRecords > 0 && mountedRecords < 100, 'Only rows near the viewport should be mounted');
  const cellPoint = JSON.parse(await evaluate(() => {
    const rect = document.activeElement.getBoundingClientRect();
    return JSON.stringify({ x: Math.round(rect.left + rect.width / 2), y: Math.round(rect.top + rect.height / 2) });
  }));
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', ...cellPoint },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await accessible('heading', 'Batch 3');
  await waitFor(() => document.body.innerText.includes('Units: 74'), 'clicking a record to update the details pane');


  await evaluate(() => document.querySelector('input[aria-label="Filter records"]').focus({ preventScroll: true }));
  await focused('Filter records');
  for (const letter of 'north') await key(letter);
  await waitFor(() => {
    const rows = [...document.querySelectorAll('[role="row"][aria-label^="Batch "]')];
    return rows.length > 0 && rows.every(row => row.getAttribute('aria-label').includes(', North,'))
      && Number(document.querySelector('[role="grid"]').getAttribute('aria-rowcount')) === 751
      && document.body.innerText.includes('2 selected, 1 hidden')
      && !!document.querySelector('button[aria-label="Batch ↓"]');
  }, 'the filter to keep the sort and report hidden selection');
  await focused('Filter records');
  await key('\uE004');
  await focused('Batch ↓');
  await key('\uE004');
  await focused('Units');
  await key('\uE004');
  await focused('Batch 1');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === '750 matching records. 2 selected, 1 hidden', 'filtered results and hidden selection to reach the live region');

  await evaluate(() => document.querySelector('input[aria-label="Filter records"]').focus({ preventScroll: true }));
  for (const letter of 'zzz') await key(letter);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'No matching records. 2 selected, 2 hidden', 'the live region to report an empty filter result');
  await focused('Filter records');
  await accessible('button', 'Clear filter');
  await evaluate(() => document.querySelector('button[aria-label="Clear filter"]').focus({ preventScroll: true }));
  await focused('Clear filter');
  await key('\uE007');
  await focused('Filter records');
  await waitFor(() => document.querySelector('input[aria-label="Filter records"]')?.value === ''
    && Number(document.querySelector('[role="grid"]').getAttribute('aria-rowcount')) === 3001,
  'clearing the filter to restore all records and return focus');
  for (const letter of 'north') await key(letter);
  await key('\uE004');
  await focused('Batch ↓');
  await key('\uE004');
  await focused('Units');
  await key('\uE004');
  await focused('Batch 1');
  await key('\uE013');
  await focused('Batch 5');

  await evaluate(() => document.querySelector('button[aria-label="Simulate failed reload"]').click());
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Loading records'
    && !document.querySelector('[role="gridcell"]'), 'loading to announce and hide the previous rows');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Could not load records',
    'the failed reload to reach the live region');
  await focused('Retry');
  await key('\uE007');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Loading records',
    'retry to announce loading');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Records loaded',
    'the successful retry to reach the live region');
  await focused('Batch 5');
  assert.equal(await evaluate(() => document.querySelector('input[aria-label="Filter records"]').value), 'north');
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="Batch ↓"]').getAttribute('aria-sort')), 'descending');
  assert.equal(await evaluate(() => Number(document.querySelector('[role="grid"]').getAttribute('aria-rowcount'))), 751);

  await open('/layout', 390, 540);
  assert.equal(await evaluate(() => document.querySelector('[role="separator"]') !== null), false);
  await evaluate(() => document.querySelector('input[aria-label="Filter records"]').focus({ preventScroll: true }));
  await focused('Filter records');
  for (const letter of 'north') await key(letter);
  await key('\uE004');
  await focused('Batch');
  await key('\uE004');
  await focused('Units');
  await key('\uE004');
  await focused('Batch 1');
  for (let i = 0; i < 11; i++) await key('\uE015');
  await focused('Batch 45');
  const recordScroll = () => {
    const text = [...document.querySelectorAll('[data-phantom-scroll] div')]
      .find(node => node.childElementCount === 0 && node.textContent === 'Batch 45');
    const table = text?.closest('[data-phantom-scroll]');
    const page = table?.parentElement.closest('[data-phantom-scroll]');
    return table?.scrollTop > 0 && page?.scrollTop > 0 ? JSON.stringify([table.scrollTop, page.scrollTop]) : '';
  };
  await waitFor(recordScroll, 'the compact table and page to scroll to Batch 45');
  const scrollBeforeDetails = await evaluate(recordScroll);
  await key('\uE007');
  await focused('Back to records');
  await accessible('dialog', 'Record details');
  await accessible('heading', 'Batch 45');
  await waitFor(() => document.body.innerText.includes('Units: 631'), 'the compact details to show Batch 45');
  await evaluate(() => document.querySelector('button[aria-label="Back to records"]').click());
  await focused('Batch 45');
  await waitFor(() => !document.querySelector('[role="dialog"][aria-label="Record details"]'),
    'Back to close the details view');
  assert.equal(await evaluate(recordScroll), scrollBeforeDetails, 'Back should preserve both scroll positions');
  assert.equal(await evaluate(() => document.querySelector('input[aria-label="Filter records"]').value), 'north');

  await accessible('tree', 'Project files');
  await evaluate(() => document.querySelector('[role="treeitem"][aria-label="Project"]').focus({ preventScroll: true }));
  await focused('Project');
  await key('\uE014');
  await focused('Source');
  await key('\uE014');
  await waitFor(() => document.activeElement.getAttribute('aria-expanded') === 'true', 'Right to expand Source');
  await key('\uE014');
  await focused('main.zig');
  await accessible('treeitem', 'main.zig');
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-level')), '3');
  await key('\uE007');
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-selected')), 'true');
  await key('\uE015');
  await focused('Documentation');
  await key('\uE013');
  await focused('main.zig');
  await key('\uE012');
  await focused('Source');
  await key('\uE012');
  await waitFor(() => document.activeElement.getAttribute('aria-expanded') === 'false'
    && !document.querySelector('[role="treeitem"][aria-label="main.zig"]'), 'Left to collapse Source and keep focus there');
  await key('\uE014');
  await key('\uE014');
  await focused('main.zig');
  await evaluate(() => document.querySelector('[role="treeitem"][aria-label="Project"]').click());
  await focused('Project');
  await waitFor(() => !document.querySelector('[role="treeitem"][aria-label="Source"]'),
    'closing Project to hide its descendants and put focus on the parent');

  await open('/layout', 1240, 760);
  await evaluate(() => document.querySelector('button[aria-label="Select README"]').focus({ preventScroll: true }));
  await focused('Select README');
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="More actions"]') !== null), false);

  await run('browsingContext.setViewport', { context, viewport: { width: 390, height: 540 }, devicePixelRatio: 1 });
  await waitFor(() => document.activeElement.getAttribute('role') === 'menuitem'
    && document.activeElement.getAttribute('aria-label') === 'Select README',
  'the focused toolbar action to move into the overflow menu');
  await accessible('menu', 'More actions');
  await accessible('button', 'Expand all');

  await run('browsingContext.setViewport', { context, viewport: { width: 1240, height: 760 }, devicePixelRatio: 1 });
  await waitFor(() => document.activeElement.getAttribute('aria-label') === 'Select README'
    && document.activeElement.getAttribute('role') !== 'menuitem'
    && !document.querySelector('[role="menu"][aria-label="More actions"]'),
  'the focused action to return to the toolbar as space becomes available');

  await run('browsingContext.setViewport', { context, viewport: { width: 390, height: 540 }, devicePixelRatio: 1 });
  await focused('Select README');
  await key('\uE00C');
  await focused('More actions');
  await evaluate(() => {
    document.documentElement.style.fontSize = '24px';
    window.dispatchEvent(new Event('resize'));
  });
  await focused('More actions');
  await key('\uE015');
  await waitFor(() => {
    const menu = document.querySelector('[role="menu"][aria-label="More actions"]');
    const bounds = menu?.querySelector('[role="menuitem"][aria-label="Select README"]')?.getBoundingClientRect();
    return bounds && bounds.left >= 0 && bounds.right <= innerWidth && bounds.bottom <= innerHeight
      && document.querySelector('button[aria-label="Expand all"]');
  }, 'overflow actions to fit in the compact viewport with larger text');
  await evaluate(() => document.querySelector('[role="menuitem"][aria-label="Select README"]').focus({ preventScroll: true }));
  await focused('Select README');
  await key('\uE007');
  await focused('More actions');
  await waitFor(() => document.querySelector('[role="treeitem"][aria-label="README.md"]')?.getAttribute('aria-selected') === 'true',
    'the overflow command to select README and return focus to More actions');

  await open('/actions', 1240, 760);
  await accessible('tablist', 'Action views');
  await accessible('tab', 'Overview');
  await accessible('tabpanel', 'Overview');
  await evaluate(() => document.querySelector('[role="tab"][aria-label="Overview"]').focus({ preventScroll: true }));
  await focused('Overview');
  await key('\uE014');
  await focused('Options');
  await waitFor(() => {
    const selected = document.querySelector('[role="tab"][aria-selected="true"]');
    const panel = document.getElementById(selected?.getAttribute('aria-controls'));
    return selected?.getAttribute('aria-label') === 'Options' && panel?.getAttribute('aria-labelledby') === selected.id
      && document.querySelectorAll('[role="tabpanel"]').length === 1;
  }, 'Options to become the selected tab and label its panel');
  await accessible('tabpanel', 'Options');
  await key('\uE004');
  await waitFor(() => document.activeElement.getAttribute('role') === 'tabpanel', 'Tab to reach the active panel');
  await key('\uE004');
  await focused('Show keyboard tip');
  await key(' ');
  await waitFor(() => document.activeElement.getAttribute('aria-checked') === 'true', 'the panel control to respond');
  await evaluate(() => document.querySelector('[role="tab"][aria-label="Options"]').focus({ preventScroll: true }));
  await focused('Options');
  await key('\uE010');
  await focused('Activity');
  await key('\uE014');
  await focused('Overview');
  await key('\uE010');
  await focused('Activity');
  await key('\uE011');
  await focused('Overview');

  await evaluate(() => document.querySelector('button[aria-label="Remove Draft"]').focus({ preventScroll: true }));
  await focused('Remove Draft');
  await key('\uE007');
  await focused('Remove Notes');
  await accessible('button', 'Undo');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Draft removed'
    && !document.querySelector('button[aria-label="Remove Draft"]'), 'the removed record and the toast announcement');
  await key('\uE004');
  await focused('Remove Outline');
  await key('\uE004');
  await focused('Undo');
  await key('\uE007');
  await focused('Remove Draft');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Draft restored'
    && !document.querySelector('button[aria-label="Undo"]'), 'Undo to restore the record and dismiss the toast');

  const recordOrder = async () => JSON.parse(await evaluate(() => JSON.stringify(
    [...document.querySelectorAll('button[aria-label^="Move "][aria-label$=" down"]')]
      .map(button => button.getAttribute('aria-label').slice(5, -5)),
  )));
  const originalOrder = ['Inbox', 'Today', 'Later', 'Archive'];
  assert.deepEqual(await recordOrder(), originalOrder);
  await evaluate(() => document.querySelector('button[aria-label="Move Inbox down"]').focus({ preventScroll: true }));
  await focused('Move Inbox down');
  await key('\uE007');
  await focused('Inbox');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Inbox moved to position 2 of 4',
    'the keyboard reorder to announce the new position');
  assert.deepEqual(await recordOrder(), ['Today', 'Inbox', 'Later', 'Archive']);

  await evaluate(() => document.querySelector('button[aria-label="Undo"]').focus({ preventScroll: true }));
  await focused('Undo');
  await key('\uE007');
  await focused('Inbox');
  assert.deepEqual(await recordOrder(), originalOrder);

  await evaluate(() => document.querySelector('[role="group"][aria-label="Archive"]').focus({ preventScroll: true }));
  await focused('Archive');
  const [dragStart, dragEnd] = JSON.parse(await evaluate(() => JSON.stringify(['Archive', 'Inbox'].map(label => {
    const rect = document.querySelector(`[role="group"][aria-label="${label}"]`).getBoundingClientRect();
    return { x: Math.round(rect.left + rect.width / 2), y: Math.round(rect.top + rect.height / 2) };
  }))));
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', ...dragStart },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerMove', ...dragEnd, duration: 250 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Archive moved to position 1 of 4',
    'dragging a handle to move the record and announce its new position');
  await focused('Archive');
  assert.deepEqual(await recordOrder(), ['Archive', 'Inbox', 'Today', 'Later']);

  await open('/actions', 390, 540);
  await evaluate(() => document.querySelector('button[aria-label="Move Today up"]').focus({ preventScroll: true }));
  await focused('Move Today up');
  const reorderTargets = async () => JSON.parse(await evaluate(() => JSON.stringify([
    '[role="group"][aria-label="Today"]',
    'button[aria-label="Move Today up"]',
    'button[aria-label="Move Today down"]',
  ].map(selector => document.querySelector(selector).getBoundingClientRect().toJSON()))));
  const [handleBounds, upBounds, downBounds] = await reorderTargets();
  for (const rect of [handleBounds, upBounds, downBounds]) {
    assert.ok(rect.width >= 47.99 && rect.height >= 47.99, 'Each reorder control should have a 48px target');
    assert.ok(rect.left >= 0 && rect.right <= 390, 'Targets should fit the compact viewport');
  }
  assert.ok(handleBounds.right < upBounds.left && upBounds.right < downBounds.left,
    'Adjacent reorder targets should have a gap');
  const tapReorder = (x, y) => run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'reorder-touch', parameters: { pointerType: 'touch' }, actions: [
      { type: 'pointerMove', x: Math.round(x), y: Math.round(y) },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await tapReorder((upBounds.right + downBounds.left) / 2, upBounds.bottom - 3);
  await evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  assert.deepEqual(await recordOrder(), originalOrder, 'A tap between the buttons should leave the order alone');

  await tapReorder(upBounds.right - 3, upBounds.bottom - 3);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Today moved to position 1 of 4',
    'a touch near the lower inside edge of Move Today up');
  assert.deepEqual(await recordOrder(), ['Today', 'Inbox', 'Later', 'Archive']);

  const [, , movedDownBounds] = await reorderTargets();
  await tapReorder(movedDownBounds.left + 3, movedDownBounds.bottom - 3);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Today moved to position 2 of 4',
    'a touch near the lower inside edge of Move Today down');
  assert.deepEqual(await recordOrder(), originalOrder);

  await open('/settings', 390, 540);
  await evaluate(() => document.querySelector('button[aria-label="Notification frequency"]').focus());
  await focused('Notification frequency');
  await key('\uE007');
  await focused('Daily');
  await accessible('listbox', 'Notification frequency');
  await waitFor(() => {
    const trigger = document.querySelector('button[aria-label="Notification frequency"]').getBoundingClientRect();
    const menu = [...document.querySelectorAll('[data-phantom-scroll]')].find(node =>
      node.textContent.includes('Immediately') && node.textContent.includes('Weekly'))?.getBoundingClientRect();
    return menu && menu.top > trigger.bottom && menu.top - trigger.bottom <= 25
      && menu.left >= 8 && menu.right <= innerWidth - 8 && menu.bottom <= innerHeight - 8;
  }, 'the compact menu to anchor below its trigger within the viewport');
  await evaluate(() => {
    const trigger = document.querySelector('button[aria-label="Notification frequency"]');
    const page = [...document.querySelectorAll('[data-phantom-scroll]')].find(node =>
      node.textContent.includes('Notification frequency'));
    document.documentElement.dataset.popoverTriggerTop = trigger.getBoundingClientRect().top;
    page.scrollTop += 20;
  });
  await waitFor(() => {
    const trigger = document.querySelector('button[aria-label="Notification frequency"]').getBoundingClientRect();
    const menu = [...document.querySelectorAll('[data-phantom-scroll]')].find(node =>
      node.textContent.includes('Immediately') && node.textContent.includes('Weekly'))?.getBoundingClientRect();
    return menu && trigger.top < Number(document.documentElement.dataset.popoverTriggerTop)
      && menu.top - trigger.bottom >= 23 && menu.top - trigger.bottom <= 25;
  }, 'the compact popover to stay aligned after scrolling');
  await run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'menu-dismiss', parameters: { pointerType: 'mouse' }, actions: [
      { type: 'pointerMove', x: 380, y: 525 },
      { type: 'pointerDown', button: 0 },
      { type: 'pointerUp', button: 0 },
    ] }],
  });
  await focused('Notification frequency');

  await open('/settings', 390, 200);
  await evaluate(() => document.querySelector('button[aria-label="Notification frequency"]').focus());
  await focused('Notification frequency');
  await key('\uE007');
  await focused('Daily');
  await key('\uE010');
  await focused('Weekly');
  await waitFor(() => {
    const menu = [...document.querySelectorAll('[data-phantom-scroll]')].find(node =>
      node.textContent.includes('Immediately') && node.textContent.includes('Weekly'));
    const bounds = menu?.getBoundingClientRect();
    const last = menu && [...menu.querySelectorAll('div')].find(node => node.textContent === 'Weekly' && node.style.whiteSpace === 'pre');
    return bounds && bounds.top >= 8 && bounds.bottom <= innerHeight - 8 && menu.scrollTop > 0
      && last?.getBoundingClientRect().bottom <= bounds.bottom;
  }, 'the last menu item to scroll into view in the short viewport');
  await key('\uE00C');
  await focused('Notification frequency');

  await open('/input', 390, 540);
  await accessible('textbox', 'Appointment date');
  await evaluate(() => document.querySelector('button[aria-label="Open calendar"]').focus({ preventScroll: true }));
  await focused('Open calendar');
  await key('\uE007');
  await accessible('dialog', 'Choose date');
  await waitFor(() => {
    const today = new Intl.DateTimeFormat('en-US', { year: 'numeric', month: 'long', day: 'numeric', timeZone: 'UTC' }).format(new Date());
    return document.activeElement.getAttribute('aria-current') === 'date'
      && document.activeElement.getAttribute('aria-label') === today;
  }, 'an empty calendar to open on today');
  await key('\uE00C');
  await focused('Open calendar');

  await evaluate(() => document.querySelector('input[aria-label="Appointment date"]').focus({ preventScroll: true }));
  await focused('Appointment date');
  for (const char of '2024-02-30') await key(char);
  await key('\uE007');
  await waitFor(() => document.activeElement.getAttribute('aria-invalid') === 'true', 'an impossible typed date to be rejected');
  await run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE009' },
      { type: 'keyDown', value: 'a' }, { type: 'keyUp', value: 'a' },
      { type: 'keyUp', value: '\uE009' },
    ] }],
  });
  for (const char of '2024-02-29') await key(char);
  await key('\uE007');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Selected February 29, 2024'
    && !document.activeElement.hasAttribute('aria-invalid'), 'a valid typed leap date to be committed');

  await key('\uE004');
  await focused('Open calendar');
  await key('\uE007');
  await focused('February 29, 2024');
  assert.equal(await evaluate(() => document.activeElement.getAttribute('aria-selected')), 'true');
  await key('\uE014');
  await focused('March 1, 2024');
  await evaluate(() => {
    document.documentElement.style.fontSize = '24px';
    window.dispatchEvent(new Event('resize'));
  });
  await focused('March 1, 2024');
  await waitFor(() => {
    const active = document.activeElement.getBoundingClientRect();
    const nextDay = document.querySelector('[role="gridcell"][aria-label="March 2, 2024"]')?.getBoundingClientRect();
    return nextDay && active.left >= 0 && active.top >= 0 && active.right <= nextDay.left
      && nextDay.right <= innerWidth && active.bottom <= innerHeight;
  }, 'calendar dates to fit side-by-side in the compact viewport with larger text');
  await key('\uE007');
  await focused('Open calendar');
  await waitFor(() => document.querySelector('input[aria-label="Appointment date"]')?.value === '2024-03-01'
    && document.querySelector('[role="status"]')?.textContent === 'Selected March 1, 2024',
  'calendar selection to update the field and announce the date');

  await open('/input', 390, 540);
  await accessible('textbox', 'Filter tags');
  await accessible('listbox', 'Available tags');
  assert.equal(await evaluate(() => document.querySelector('[role="listbox"][aria-label="Available tags"]')
    .getAttribute('aria-multiselectable')), 'true');
  await evaluate(() => document.querySelector('input[aria-label="Filter tags"]').focus({ preventScroll: true }));
  await focused('Filter tags');
  for (const char of 'design') await key(char);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === '2 matching tags'
    && document.querySelectorAll('[role="listbox"][aria-label="Available tags"] [role="option"]').length === 2,
  'the filter to show and announce two matching tags');
  await key('\uE015');
  await focused('Design');
  await key('\uE015');
  await focused('Design review');
  await key('\uE007');
  await focused('Design review');
  await waitFor(() => document.activeElement.getAttribute('aria-selected') === 'true'
    && document.querySelector('[role="status"]')?.textContent === 'Added Design review. 1 selected.',
  'Enter to select a result without moving focus');
  await key('\uE013');
  await focused('Design');
  await key('\uE007');
  await accessible('button', 'Remove Design');
  await accessible('button', 'Remove Design review');
  await key('\uE00C');
  await focused('Filter tags');
  const selectTagQuery = () => run('input.performActions', {
    context,
    actions: [{ type: 'key', id: 'keys', actions: [
      { type: 'keyDown', value: '\uE009' },
      { type: 'keyDown', value: 'a' }, { type: 'keyUp', value: 'a' },
      { type: 'keyUp', value: '\uE009' },
    ] }],
  });
  await selectTagQuery();
  for (const char of 'zzz') await key(char);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'No matching tags'
    && !document.querySelector('[role="listbox"][aria-label="Available tags"] [role="option"]'),
  'an empty filter result to leave selected tags in place');
  assert.equal(await evaluate(() => document.querySelectorAll('button[aria-label^="Remove "]').length), 2);

  await selectTagQuery();
  for (const char of 'documentation') await key(char);
  await key('\uE007');
  await focused('Filter tags');
  await accessible('button', 'Remove Documentation');
  const tagRows = await evaluate(() => new Set([...document.querySelectorAll('button[aria-label^="Remove "]')]
    .map(button => Math.round(button.getBoundingClientRect().top))).size);
  assert.ok(tagRows > 1, 'Selected tags should wrap at compact widths');

  await run('browsingContext.setViewport', { context, viewport: { width: 1240, height: 760 }, devicePixelRatio: 1 });
  await focused('Filter tags');
  await accessible('button', 'Remove Documentation');
  await evaluate(() => document.querySelector('button[aria-label="Remove Design"]').focus({ preventScroll: true }));
  await focused('Remove Design');
  await key('\uE007');
  await focused('Remove Design review');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Removed Design. 2 selected.',
    'removing a tag to announce the updated selection');
  await key('\uE007');
  await focused('Remove Documentation');
  await key('\uE007');
  await focused('Filter tags');
  assert.equal(await evaluate(() => document.querySelectorAll('button[aria-label^="Remove "]').length), 0);

  await open('/input', 390, 330);
  await evaluate(() => document.querySelector('input[aria-label="Your name"]').focus({ preventScroll: true }));
  await focused('Your name');
  async function commandPalette() {
    await run('input.performActions', {
      context,
      actions: [{ type: 'key', id: 'keys', actions: [
        { type: 'keyDown', value: '\uE009' },
        { type: 'keyDown', value: 'k' }, { type: 'keyUp', value: 'k' },
        { type: 'keyUp', value: '\uE009' },
      ] }],
    });
    await focused('Search commands');
    await accessible('dialog', 'Command palette');
  }

  await commandPalette();
  await key('\uE015');
  await focused('Search commands');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Go to Input',
    'the highlighted command to be announced');
  await key('\uE00C');
  await focused('Your name');
  await waitFor(() => !document.querySelector('[role="dialog"][aria-label="Command palette"]'),
    'Escape to dismiss the command palette');

  await commandPalette();
  for (const letter of 'zzz') await key(letter);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'No matching commands.',
    'the empty command search to be announced');
  await key('\uE007');
  await focused('Search commands');
  await key('\uE00C');
  await focused('Your name');

  await commandPalette();
  // Arrow Up wraps to the last result, initially outside the list viewport.
  await key('\uE013');
  await waitFor(() => {
    const row = [...document.querySelectorAll('[data-phantom-scroll] div')]
      .find(node => node.childElementCount === 0 && node.textContent === 'Toggle Reduce Motion');
    const viewport = row?.closest('[data-phantom-scroll]');
    return viewport?.scrollTop > 0 && row.getBoundingClientRect().bottom <= viewport.getBoundingClientRect().bottom;
  }, 'the command list to scroll the highlighted result into view');
  await key('\uE007');
  await focused('Your name');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Reduce motion on.',
    'the Reduce Motion action to announce the changed setting');

  await commandPalette();
  for (const letter of 'SiZe font') await key(letter);
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === '1 matching command.',
    'the palette to match terms across a command title and its keywords');
  await key('\uE007');
  await waitFor(() => location.pathname === '/settings', 'the command to navigate to Settings');
  await focused('Text size');
  await waitFor(() => {
    const control = document.activeElement;
    const slider = control.getBoundingClientRect();
    const top = slider.top - parseFloat(getComputedStyle(control).marginTop);
    return top >= 55 && top + slider.height <= innerHeight + 1
      && [...document.querySelectorAll('[data-phantom-scroll]')].some(node => node.scrollTop > 0
        && node.textContent.includes('Notification frequency'));
  }, 'the Text size command to reveal its destination on a compact screen');
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="Reduce motion"]').getAttribute('aria-checked')), 'true');

  await commandPalette();
  for (const letter of 'notification frequency') await key(letter);
  await key('\uE007');
  await focused('Notification frequency');
  assert.equal(await evaluate(() => location.pathname), '/settings');

  await open('/layout', 1240, 760);
  const dividerValue = () => evaluate(() => Number(document.querySelector('[role="separator"]').getAttribute('aria-valuenow')));
  assert.equal(await dividerValue(), draggedSplit, 'The last drag position should survive a fresh page load');
  await open('/themes', 1240, 760);
  await evaluate(() => document.querySelector('[role="radio"][aria-label="Light"]').click());
  await waitFor(() => document.querySelector('[role="radio"][aria-label="Light"]').getAttribute('aria-checked') === 'true',
    'Light to be set before resetting appearance');
  await open('/settings', 1240, 760);
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="Reduce motion"]').getAttribute('aria-checked')), 'true');
  await evaluate(() => document.querySelector('button[aria-label="Reset appearance"]').click());
  await waitFor(() => document.querySelector('button[aria-label="Reduce motion"]').getAttribute('aria-checked') === 'false'
    && document.querySelector('[role="status"]')?.textContent === 'Appearance reset.',
  'Reset appearance to restore the motion default');
  await open('/themes', 1240, 760);
  assert.equal(await evaluate(() => document.querySelector('[role="radio"][aria-checked="true"]').getAttribute('aria-label')), 'Dark');
  await open('/layout', 1240, 760);
  assert.equal(await dividerValue(), splitStart, 'Reset appearance should restore the divider default');

  await evaluate(() => localStorage.setItem('phantom:org.example.phantom.demo:gallery-appearance', '{invalid'));
  await open('/settings', 1240, 760);
  assert.equal(await evaluate(() => document.querySelector('button[aria-label="Reduce motion"]').getAttribute('aria-checked')), 'false');
  await open('/themes', 1240, 760);
  assert.equal(await evaluate(() => document.querySelector('[role="radio"][aria-checked="true"]').getAttribute('aria-label')), 'Dark');
  await open('/layout', 1240, 760);
  assert.equal(await dividerValue(), splitStart, 'An unreadable appearance record should fall back to defaults');

  await open('/themes', 390, 540);
  await accessible('button', 'Edit accent');
  const appliedAccent = () => evaluate(() => [...document.querySelectorAll('div')]
    .find(node => node.childElementCount === 0 && node.textContent.startsWith('Edit accent  #'))?.textContent);
  const originalAccent = await appliedAccent();
  assert.ok(originalAccent);
  await evaluate(() => document.querySelector('button[aria-label="Edit accent"]').focus({ preventScroll: true }));
  await focused('Edit accent');
  await key('\uE007');
  await accessible('dialog', 'Edit accent');
  await focused('Hex color');
  await evaluate(() => document.querySelector('button[aria-label="Teal"]').click());
  await waitFor(() => document.querySelector('input[aria-label="Hex color"]')?.value === '#2AC3A2',
    'choosing a swatch to update the hex field');
  await evaluate(() => document.querySelector('input[aria-label="Red"]').focus({ preventScroll: true }));
  await focused('Red');
  await key('\uE014');
  await waitFor(() => document.querySelector('input[aria-label="Hex color"]')?.value === '#2BC3A2',
    'an arrow key on the red slider to update the draft by one');
  await waitFor(() => [...document.querySelectorAll('div')].some(node => node.childElementCount === 0
    && node.textContent === 'Accent text' && getComputedStyle(node).color === 'rgb(43, 195, 162)'),
  'the preview to use the slider color');
  assert.equal(await appliedAccent(), originalAccent);
  await evaluate(() => document.querySelector('button[aria-label="Cancel"]').click());
  await focused('Edit accent');
  assert.equal(await appliedAccent(), originalAccent);

  await key('\uE007');
  await focused('Hex color');
  assert.equal(await evaluate(() => document.activeElement.value), originalAccent.slice(-7));
  async function pasteAccent(value) {
    await run('input.performActions', {
      context,
      actions: [{ type: 'key', id: 'keys', actions: [
        { type: 'keyDown', value: '\uE009' },
        { type: 'keyDown', value: 'a' }, { type: 'keyUp', value: 'a' },
        { type: 'keyUp', value: '\uE009' },
      ] }],
    });
    await delay(150);
    await evaluate(value === 'invalid' ? () => {
      const event = new Event('paste', { bubbles: true, cancelable: true });
      Object.defineProperty(event, 'clipboardData', { value: { getData: () => '#123' } });
      document.activeElement.dispatchEvent(event);
    } : () => {
      const event = new Event('paste', { bubbles: true, cancelable: true });
      Object.defineProperty(event, 'clipboardData', { value: { getData: () => '#336699' } });
      document.activeElement.dispatchEvent(event);
    });
  }
  await pasteAccent('invalid');
  await waitFor(() => document.activeElement.getAttribute('aria-invalid') === 'true'
    && document.querySelector('button[aria-label="Apply"]').disabled, 'an invalid hex value to disable Apply');
  await pasteAccent('valid');
  await waitFor(() => document.activeElement.value === '#336699'
    && !document.activeElement.hasAttribute('aria-invalid')
    && document.body.innerText.includes('Button text on accent 6.00:1'),
  'a valid pasted hex value to update the draft and its contrast readout');
  await evaluate(() => document.querySelector('button[aria-label="Apply"]').focus({ preventScroll: true }));
  await focused('Apply');
  await key('\uE007');
  await focused('Edit accent');
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Accent color applied.',
    'Apply to commit and announce the accent');
  await open('/actions', 1240, 760);
  assert.equal(await evaluate(() => [...document.querySelectorAll('div')]
    .some(node => getComputedStyle(node).backgroundColor === 'rgb(51, 102, 153)')), true,
  'the selected accent should persist and color primary buttons on another page');
  await open('/themes', 1240, 760);
  assert.equal(await appliedAccent(), 'Edit accent  #336699');
  await evaluate(() => document.querySelector('button[aria-label="Reset accent"]').click());
  await waitFor(() => document.querySelector('[role="status"]')?.textContent === 'Default accent restored.',
    'resetting the accent to restore the palette default');

  await open('/actions', 1240, 760);
  // The point sits in the button padding because a label div above the fill takes the hover.
  const addCenter = (await evaluate(() => {
    const label = [...document.querySelectorAll('div')].find(node => node.childElementCount === 0 && node.textContent === 'Add');
    const rect = label.getBoundingClientRect();
    return [rect.left - 10, rect.top + rect.height / 2].map(Math.round).join(',');
  })).split(',').map(Number);
  const fillsAt = ([x, y]) => evaluate(`() => [...document.querySelectorAll('div')].filter(node => {
    const rect = node.getBoundingClientRect();
    return rect.left <= ${x} && ${x} <= rect.right && rect.top <= ${y} && ${y} <= rect.bottom;
  }).map(node => getComputedStyle(node).backgroundColor).join('|')`);
  const rest = await fillsAt(addCenter);
  const pointer = actions => run('input.performActions', {
    context,
    actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions }],
  });
  await pointer([{ type: 'pointerMove', x: addCenter[0] - 3, y: addCenter[1] }, { type: 'pointerMove', x: addCenter[0], y: addCenter[1], duration: 50 }]);
  await delay(200);
  const hovered = await fillsAt(addCenter);
  assert.notEqual(hovered, rest, 'a hovered button should change its fill');
  await pointer([{ type: 'pointerDown', button: 0 }]);
  const pressed = await fillsAt(addCenter);
  assert.notEqual(pressed, hovered, 'a pressed button should change its fill again');
  await pointer([{ type: 'pointerUp', button: 0 }, { type: 'pointerMove', x: 4, y: 4 }]);

  async function scrollToText(text) {
    await evaluate(`() => {
      const node = [...document.querySelectorAll('div')].find(div => div.childElementCount === 0 && div.textContent === ${JSON.stringify(text)});
      node.scrollIntoView({ block: 'start' });
    }`);
    await evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  }
  await open('/themes', 1240, 760);
  await scrollToText('Tonal roles and their on colors');
  await capture('desktop-tonal-roles');
  await scrollToText('Elevation e0 to e5');
  await capture('desktop-elevation');
  await open('/decoration', 1240, 760);
  await scrollToText('Backdrop blur behind a translucent surface');
  await capture('desktop-blur');

  await run('session.end');
  await mkdir(update ? baselines : results, { recursive: true });
  const mismatches = [];
  for (const [name, png] of captures) {
    const filename = `${name}.png`;
    if (update) {
      await writeFile(join(baselines, filename), png);
    } else {
      const expected = await readFile(join(baselines, filename)).catch(error => {
        if (error.code === 'ENOENT') return null;
        throw error;
      });
      if (!expected?.equals(png)) {
        await writeFile(join(results, filename), png);
        mismatches.push(filename);
      }
    }
  }
  assert.deepEqual(mismatches, [], `Screenshot differences with ${browserVersion.stdout.trim()}. Actual captures: ${results}`);
  console.log(`${update ? 'Updated' : 'Verified'} ${captures.size} gallery screenshots with ${browserVersion.stdout.trim()}.`);
} finally {
  socket?.close();
  await Promise.all(processes.map(child => new Promise(resolve => {
    if (child.exitCode !== null || child.signalCode !== null || !child.pid) return resolve();
    child.once('exit', resolve);
    child.kill();
  })));
  await rm(profile, { recursive: true, force: true });
}
