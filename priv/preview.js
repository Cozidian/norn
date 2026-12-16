// Executed with node -e in Norn's offline Bubblewrap profile only. The pipe
// is private to this process. No debug listener, user profile or host shell.
const { spawn } = require('node:child_process');
const { pathToFileURL } = require('node:url');
const { readFileSync } = require('node:fs');
const { extname } = require('node:path');
const { setTimeout: wait } = require('node:timers/promises');
const spec = JSON.parse(process.argv[1]);
const browser = spawn(process.argv[2], [
  '--headless', '--no-sandbox', '--no-zygote', '--disable-dev-shm-usage',
  // No host graphics devices are mapped into the sandbox.
  '--use-gl=angle', '--use-angle=swiftshader',
  '--disable-background-networking', '--disable-extensions', '--disable-sync',
  '--no-first-run', '--user-data-dir=/tmp/browser', '--remote-debugging-pipe',
  '--disable-breakpad', '--disable-component-update', 'about:blank'
], {stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe']});

let seq = 0, pending = new Map(), buffer = '', sessionId, loaded;
browser.on('error', () => process.exit(1));
browser.on('exit', () => { if (pending.size) process.exit(1); });
browser.stdio[4].setEncoding('utf8');
browser.stdio[4].on('data', chunk => {
  const frames = (buffer + chunk).split('\0');
  buffer = frames.pop();
  for (const frame of frames) {
    const msg = JSON.parse(frame);
    if (msg.method === 'Page.loadEventFired' && msg.sessionId === sessionId) loaded?.();
    const call = pending.get(msg.id);
    if (!call) continue;
    pending.delete(msg.id);
    if (msg.error) call.reject(new Error('cdp'));
    else call.resolve(msg.result);
  }
});

function send(method, params = {}) {
  const id = ++seq;
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    browser.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0');
  });
}

async function press(code) {
  const codes = { Space: 32, Enter: 13, Tab: 9, Escape: 27, Backspace: 8,
    ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40 };
  const key = code === 'Space' ? ' ' : code;
  const windowsVirtualKeyCode = codes[code] || code.toUpperCase().charCodeAt(0);
  if (code.length === 1) code = (/\d/.test(code) ? 'Digit' : 'Key') + code.toUpperCase();
  const params = { key, code, windowsVirtualKeyCode };
  await send('Input.dispatchKeyEvent', { ...params, type: 'keyDown', text: key.length === 1 ? key : '' });
  await wait(40);
  await send('Input.dispatchKeyEvent', { ...params, type: 'keyUp' });
  await wait(40);
}

async function render() {
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
  sessionId = (await send('Target.attachToTarget', { targetId, flatten: true })).sessionId;
  await send('Page.enable');
  await send('Emulation.setDeviceMetricsOverride', {
    width: spec.width, height: spec.height, deviceScaleFactor: 1, mobile: false
  });
  await send('Emulation.setEmulatedMedia', {
    features: [{ name: 'prefers-color-scheme', value: spec.theme }]
  });
  const ready = new Promise(resolve => { loaded = resolve; });
  if (spec.page) {
    const file = pathToFileURL(spec.path);
    file.hash = spec.fragment;
    const result = await send('Page.navigate', { url: file.href });
    if (result.errorText) throw new Error('navigation');
  } else {
    // SVG is embedded as an image, never opened as an active document.
    const ext = extname(spec.path).slice(1).toLowerCase();
    const mime = {svg:'svg+xml', jpg:'jpeg'}[ext] || ext;
    const bytes = readFileSync(spec.path).toString('base64');
    const html = '<body style="margin:0"><img style="width:100%;height:100%;object-fit:contain" src="data:image/'
      + mime + ';base64,' + bytes + '">';
    const { frameTree } = await send('Page.getFrameTree');
    await send('Page.setDocumentContent', { frameId: frameTree.frame.id, html });
  }
  await ready;
  if (!spec.page) {
    const check = await send('Runtime.evaluate', {expression:'document.images[0].naturalWidth'});
    if (!check.result.value) throw new Error('invalid image');
  }
  await wait(100);
  for (const key of spec.keys) await press(key);
  await wait(spec.delay);
  const { data } = await send('Page.captureScreenshot', { format: 'jpeg', quality: 75 });
  process.stdout.write(data, () => process.exit(0));
}

render().catch(() => process.exit(1));
