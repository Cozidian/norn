// Uses the production escript and a fresh browser profile. No provider, package
// manager, network service or debugging port. Set CHROME to the browser path.
import { spawn } from 'node:child_process'
import { rmSync, mkdtempSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { once } from 'node:events'
import { setTimeout as wait } from 'node:timers/promises'
import assert from 'node:assert/strict'
import { sharedFixture } from './yggdrasil_shared.mjs'

const profile = mkdtempSync(join(tmpdir(), 'norn-browser-'))
const shared = process.argv.includes('--shared') ? sharedFixture(profile) : null
const browser = spawn(
  process.env.CHROME || 'chromium',
  [
    '--headless',
    '--no-first-run',
    '--disable-extensions',
    '--disable-sync',
    '--disable-background-networking',
    '--disable-component-update',
    '--disable-breakpad',
    '--disable-dev-shm-usage',
    '--user-data-dir=' + profile,
    '--use-gl=angle',
    '--use-angle=swiftshader',
    '--enable-unsafe-swiftshader',
    '--remote-debugging-pipe',
    ...(process.env.NO_WEBGL ? ['--disable-webgl'] : []),
    'about:blank',
  ],
  { stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'] },
)
browser.stderr.resume()
const demo = shared
  ? shared.launch()
  : spawn('./norn', ['yggdrasil', '--demo', '--no-open'], {
      env: { ...process.env, TMPDIR: profile, NORN_HOME: join(profile, 'isolated') },
      stdio: ['ignore', 'pipe', 'inherit'],
    })
const address = new Promise((resolve, reject) => {
  let output = ''
  demo.stdout.on('data', (part) => {
    output += part
    const url = output.match(/http:\/\/127\.0\.0\.1:\d+\/#[\w-]{43}/)
    if (url) resolve(url[0])
  })
  demo.once('exit', () => reject(new Error('Demo stopped before launch')))
})
let seq = 0,
  buffer = '',
  pending = new Map(),
  sessionId
const errors = []
const deadline = setTimeout(() => {
  console.error('Browser smoke test timed out')
  shared?.cleanup()
  browser.kill()
  demo.kill()
  process.exit(1)
}, 120000)
browser.stdio[4].setEncoding('utf8')
browser.stdio[4].on('data', (data) => {
  const frames = (buffer + data).split('\0')
  buffer = frames.pop()
  for (const s of frames) {
    const m = JSON.parse(s)
    if (m.method === 'Runtime.exceptionThrown')
      errors.push(
        m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text,
      )
    if (
      m.method === 'Log.entryAdded' &&
      m.params.entry.level === 'error' &&
      m.params.entry.source !== 'network'
    )
      errors.push(m.params.entry.text)
    if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error')
      errors.push(m.params.args.map((a) => a.value || a.description).join(' '))
    const call = pending.get(m.id)
    if (call) {
      pending.delete(m.id)
      m.error ? call.reject(new Error(m.error.message)) : call.resolve(m.result)
    }
  }
})
function cdp(method, params = {}) {
  const id = ++seq
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject })
    browser.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0')
  })
}
async function js(expression) {
  const r = await cdp('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true })
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description)
  return r.result.value
}
const resize = (width, height) =>
  cdp('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false })
async function click(sel) {
  const node = 'document.querySelector(' + JSON.stringify(sel) + ')'
  await until(node + '?.getClientRects().length && !' + node + '.disabled')
  await js(node + '.click()')
}
async function until(expr, n = 180) {
  for (let i = 0; i < n; i++) {
    if (await js(expr)) return
    await wait(95)
  }
  throw new Error('Not observed ' + expr + ': ' + (await js('document.body.innerText.slice(-750)')))
}
const press = async (key, n) => {
  for (const type of ['keyDown', 'keyUp'])
    await cdp('Input.dispatchKeyEvent', { type, key, code: key, windowsVirtualKeyCode: n })
}
async function init(url) {
  const { targetId } = await cdp('Target.createTarget', { url: 'about:blank' })
  sessionId = (await cdp('Target.attachToTarget', { targetId, flatten: true })).sessionId
  await cdp('Page.enable')
  await cdp('Runtime.enable')
  await cdp('Log.enable')
  await resize(1280, 800)
  await cdp('Emulation.setEmulatedMedia', {
    features: [{ name: 'prefers-reduced-motion', value: 'reduce' }],
  })
  await cdp('Page.navigate', { url })
}
async function stop() {
  await Promise.all(
    [demo, browser].map(async (child) => {
      if (child.exitCode !== null || child.signalCode !== null) return
      const done = once(child, 'exit')
      child.kill()
      await done
    }),
  )
  shared?.cleanup()
  rmSync(profile, { recursive: true, force: true, maxRetries: 3 })
  if (errors.length) console.error(errors)
}

try {
  await init(await address)
  if (!shared)
    await until(
      "document.querySelector('#title')?.textContent==='Map study' && !document.querySelector('#review').disabled",
    )
  const get = (sel) => js('document.querySelector(' + JSON.stringify(sel) + ').textContent')
  const has = (sel, part) =>
    until(
      'document.querySelector(' +
        JSON.stringify(sel) +
        ')?.innerText.includes(' +
        JSON.stringify(part) +
        ')',
    )
  const insert = async (sel, text) => {
    await js('document.querySelector(' + JSON.stringify(sel) + ').focus()')
    await cdp('Input.insertText', { text })
  }
  if (shared) await until("document.querySelector('#new')?.disabled===false")
  assert.equal(await js('location.hash.length'), 0)
  const sample =
    '## Guide\nUse **care** with `<tags>`.\n<img src=x onerror="alert(1)">\n```json\n{"body":"inline"}\n```\n```diff\n- old\n+ new\n```'
  const rendered = await js(
    '(async()=>{ const {message}=await import("/ui.js"); const n=message("Norn",' +
      JSON.stringify(sample) +
      '); return [n.querySelector("strong").textContent,n.querySelector("code").textContent,n.querySelector("img")===null,n.querySelectorAll(".snippet").length,n.querySelector(".add").textContent,n.querySelector("pre").textContent]})()',
  )
  assert.deepEqual(rendered, ['Guide', '<tags>', true, 2, '+ new\n', '{\n  "body": "inline"\n}'])
  if (shared) {
    await shared.exercise({ click, js, resize, press, has, get, insert, until, cdp })
    assert.deepEqual(errors, [])
  } else {
    await click('#access')
    await has('#modalBody', 'Send a raven')
    await click('#actions .primary')
    if (!process.env.NO_WEBGL) {
      await until("document.querySelectorAll('.tag').length===4")
      assert.equal(await js('document.documentElement.scrollHeight <= innerHeight'), true)
      assert.match(await get('#motion'), /Play motion/)
      await click('#motion')
      await until("document.querySelector('#motion').textContent.includes('Pause')")
      await click('#motion')
    } else await until("document.querySelector('#tree').hidden")
    await press('ArrowLeft', 37)
    await has('#title', 'Copy edit')
    await has('#others', 'Field notes')
    await has('#others', 'Index')
    await click('#via button')
    await has('#title', 'Field notes')
    await has('#children', 'Map study')
    await click('#flat')
    await has('#groups', 'Hearth')
    await has('#groups', 'Fjord')
    await resize(320, 710)
    assert.equal(
      await js(
        "document.body.scrollWidth <= innerWidth && document.querySelector('#total').hidden",
      ),
      true,
    )
    await click('#waiting')
    await has('#title', 'Map study')
    await resize(1280, 800)
    if (!process.env.NO_WEBGL) await click('#tree')
    await until("!document.querySelector('#review').disabled")
    await click('#sagaTab')
    await has('#events', 'Approval requested')
    await has('#queue', 'What should we check')
    await click('#replay')
    await has('#moment', 'Session opened')
    assert.equal(await js("document.querySelector('#composer').hidden"), true)
    assert.equal(await js("document.querySelector('#pauseQueue').disabled"), true)
    await click('#live')
    await click('#pauseQueue')
    await has('#pauseQueue', 'Resume')
    await until("!document.querySelector('#review').disabled")
    await click('#review')
    await has('#modalBody', 'Lighthouse')
    await click('#actions .primary')
    await until("document.querySelector('#gate').hidden")
    await has('#events', 'File edited')
    await has('#status', 'Queue paused')
    await click('#pauseQueue')
    await has('#status', 'Ready')
    await click('#chatTab')
    await has('#history', 'The original field guide is untouched')
    await has('#history', 'Check the tide')
    console.log('graph, queue, replay, approval and dialogue passed')
    await click('#overviewTab')
    await click('#branch')
    await insert('#modalBody input[type=text]', 'Next draft')
    await click('#actions .primary')
    await has('#title', 'Next draft')
    await has('#via', 'Branched from Map study')
    await has('#others', 'Map study')
    await until("!document.querySelector('#branch').disabled")
    await click('#branch')
    await click('#modalBody input[value=fork]')
    await insert('#modalBody input[type=text]', 'Third copy')
    await click('#actions .primary')
    await has('#title', 'Third copy')
    await has('#via', 'Forked from Next draft')
    await has('#share', 'Private copy')
    await until("!document.querySelector('#branch').disabled")
    console.log('branch and fork passed')
    const send = async (text) => {
      await insert('#prompt', text)
      await until("!document.querySelector('.send').disabled")
      await click('.send')
    }
    await send('Save a note <img src=x onerror=alert(1)>')
    await has('#status', 'Waiting for approval')
    await click('#review')
    await has('#modalBody', '<img src=x')
    assert.equal(await js('document.images.length'), 0)
    await click('#actions .secondary')
    await has('#status', 'Ready')
    await has('#history', 'I left the file as it was')
    await send('Save one more note')
    await has('#status', 'Waiting for approval')
    await click('#review')
    await has('#actions', 'Allow once')
    // Simulate the same action being resolved from another attached client.
    await js(
      "(async()=>{const {request} = await import('/ui.js'); const {id} = (await request('graph')).sessions.find(s=>s.name==='Third copy'); const {approval} = await request('details',{id}); await request('deny',{id,request:approval.id})})()",
    )
    await has('#modalNotice', 'no longer pending')
    assert.equal(await js("document.querySelectorAll('#actions button').length"), 0)
    await click('.close')
    await has('#status', 'Ready')
    await send('Save a different note')
    await has('#status', 'Waiting for approval')
    await click('#steer')
    await has('#sendHelp', 'deny')
    await send('Back to port')
    await has('#history', 'I changed course')
    await send('Test streaming')
    await until("!document.querySelector('#during').hidden")
    await insert('#prompt', 'keep this draft')
    await press('ArrowLeft', 37)
    assert.equal(await get('#title'), 'Third copy')
    await click('#prev')
    await has('#title', 'Next draft')
    await click('#next')
    await has('#title', 'Third copy')
    assert.equal(await js("document.querySelector('#prompt').value"), 'keep this draft')
    await click('#next')
    await has('#title', 'Field notes')
    await click('#sagaTab')
    await has('#events', 'Delegate sent')
    await has('#events', 'Delegate returned')
    await click('#chatTab')
    await has('#history', 'The scout returned')
    await click('#expand')
    assert.ok(
      await js(
        "document.querySelector('#scene').hidden && document.querySelector('#panel').clientWidth > 700",
      ),
    )
    await press('Escape', 27)
    assert.equal(await js("document.querySelector('#scene').hidden"), false)
    const older = 'Look up the tides in the logbook. '.repeat(75)
    await send(older)
    await has('#status', 'Running')
    await js("document.querySelector('#panel').scrollTop=0")
    await has('#status', 'Ready')
    await until("!document.querySelector('#latest').hidden")
    assert.ok(await js("document.querySelector('#panel').scrollTop < 5"))
    await click('#latest')
    await has('#history', 'Look up the tides')
    await until(
      "((p)=>p.scrollTop+p.clientHeight>=p.scrollHeight-5)(document.querySelector('#panel'))",
    )
    await resize(390, 844)
    await wait(300)
    await click('#expand')
    assert.ok(
      await js(
        "((t)=>t.clientHeight>=Math.floor(parseFloat(getComputedStyle(t).lineHeight)))(document.querySelector('#title'))",
      ),
      'A long chat must not squeeze the session title out of view',
    )
    assert.ok(
      await js("document.querySelector('#entry').getBoundingClientRect().bottom <= innerHeight"),
    )
    await click('#expand')
    assert.equal(await js('document.body.scrollWidth <= innerWidth'), true)
    if (!process.env.NO_WEBGL) {
      await js(
        "document.querySelector('#world').dispatchEvent(new Event('webglcontextlost', {cancelable:true}))",
      )
      await until(
        "document.querySelector('#tree').hidden && !document.querySelector('#list').hidden",
      )
      await has('#title', 'Field notes')
      await has('#history', 'Look up the tides')
    }
    assert.deepEqual(errors, [])
    console.log('deny, stale approval, steering, streaming, drafts, delegation and mobile passed')
  }
} finally {
  await stop()
  clearTimeout(deadline)
}
