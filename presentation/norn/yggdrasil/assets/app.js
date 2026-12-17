import {
  $,
  request,
  el,
  button,
  dot,
  tone,
  pressed,
  describe,
  pretty,
  message,
  many,
} from './ui.js'
import { saga } from './saga.js'
import { review, branch, notes, help, dismiss, checkReview } from './dialogs.js'

const prompt = $('#prompt'),
  panel = $('#panel'),
  inspector = $('#inspector')
const reduced = matchMedia('(prefers-reduced-motion: reduce)')
let playing = !reduced.matches,
  tree = null,
  showTree = true,
  moment = null
let access,
  rows = [],
  signature = null,
  id = null,
  details = null,
  version = 0,
  pane = 'overview'
let online = false,
  busy = false,
  processing = false,
  dirty = false,
  timer = null,
  sendAs = 'enqueue'
let before = null,
  loaded = null,
  following = true,
  previousTurn = null,
  detailStamp = null,
  detailExpiry = 0,
  responseStamp = null
const drafts = new Map()
const current = () => rows.find((s) => s.id === id)
const rowOf = (key) => rows.find((s) => s.id === key)
const number = (n) => String(n).padStart(2, '0')
const editing = () => access === 'control' || access === 'demo'
const updateTree = () => tree?.(rows, id, showTree, playing, moment)
const log = saga((next) => {
  moment = next
  updateTree()
  controls()
})

function showView(on) {
  showTree = on
  $(on ? '#scene' : '#list .row').append($('#waiting'))
  for (const part of ['#world', '#rings', '#nodes', 'footer']) $(part).hidden = !on
  $('#list').hidden = on
  pressed($('#tree'), on)
  pressed($('#flat'), !on)
  if (!on) drawList()
  updateTree()
}
function noGraphics() {
  tree = null
  $('#tree').hidden = true
  showView(false)
  $('#announce').textContent = '3D unavailable. The session list has the same controls.'
}
function motion() {
  $('#motion').textContent = playing ? 'Ⅱ   Pause motion' : '▷   Play motion'
  updateTree()
}
$('#tree').onclick = () => showView(true)
$('#flat').onclick = () => showView(false)
$('#access').onclick = () => help(access)
$('#motion').onclick = () => {
  playing = !playing
  motion()
}
reduced.onchange = () => {
  playing = !reduced.matches
  motion()
}
motion()

function drawList() {
  const groups = $('#groups')
  const focus = document.activeElement?.dataset.item
  const sections = new Map()
  groups.replaceChildren()
  $('#total').textContent = many(rows.length, 'session')
  for (const s of rows) {
    if (!sections.has(s.workspace)) {
      const heading = el('h3', s.realm)
      if (s.backend) heading.append(el('span', s.backend, 'micro'))
      const group = el('div')
      groups.append(heading, group)
      sections.set(s.workspace, group)
    }
    const item = button('', () => select(s.id))
    const name = el('span'),
      state = el('span', s.state)
    const relation =
      s.caption + (s.parent ? ' ' + (rowOf(s.parent)?.label || 'inactive session') : '')
    name.append(dot(), s.label, el('small', relation))
    item.append(name, state)
    item.dataset.item = s.id
    pressed(item, s.id === id)
    tone(item, s)
    sections.get(s.workspace).append(item)
    if (focus === s.id) item.focus({ preventScroll: true })
  }
  if (!rows.length) groups.append(el('p', 'No live sessions.'))
}
function notice(text = '', failed = false) {
  $('#notice').className = failed ? 'error' : ''
  $('#notice').textContent = text
}
function go(delta) {
  if (rows.length > 1)
    select(rows[(rows.findIndex((s) => s.id === id) + rows.length + delta) % rows.length].id)
}
$('#prev').onclick = () => go(-1)
$('#next').onclick = () => go(1)
addEventListener('keydown', (event) => {
  if (
    $('#modal').open ||
    event.target.matches('input,textarea,select') ||
    event.ctrlKey ||
    event.altKey ||
    event.metaKey
  )
    return
  if (['ArrowRight', 'ArrowLeft'].includes(event.key)) {
    event.preventDefault()
    go(event.key === 'ArrowRight' ? 1 : -1)
  } else if (event.key === '?' && access) {
    event.preventDefault()
    help(access)
  }
})

function select(next, poll = true) {
  if (next === id) return
  if (id && prompt.value) drafts.set(id, prompt.value)
  dismiss()
  id = next
  version++
  details = null
  detailStamp = null
  responseStamp = null
  loaded = null
  before = null
  previousTurn = null
  sendAs = 'enqueue'
  prompt.value = drafts.get(id) || ''
  prompt.style.height = ''
  $('#history').replaceChildren()
  $('#response').replaceChildren()
  $('#latest').hidden = true
  $('#earlier').hidden = true
  notice()
  log.reset(next)
  inspector.hidden = !next
  $('#empty').hidden = !!next
  if (!next) return
  $('#announce').textContent = current().label + ', ' + current().state
  drawSelection()
  switchPane('overview', false)
  if (poll) refresh()
}

function drawSelection() {
  const s = current()
  updateTree()
  if (!showTree) drawList()
  const waiting = rows.filter((r) => r.status === 'approval' && r.id !== id)
  $('#waiting').hidden = !waiting.length
  $('#total').hidden = !!waiting.length
  $('#waiting').textContent = '◆  ' + waiting.length + ' waiting'
  $('#waiting').onclick = () => select(waiting[0].id)
  if (!s) return
  $('#count').textContent = 'Session ' + number(rows.indexOf(s) + 1) + ' / ' + number(rows.length)
  $('#prev').disabled = $('#next').disabled = rows.length === 1
  $('#title').textContent = s.label
  $('#title').title = s.label + ' · ' + s.id
  tone($('#status'), s)
  $('#status').replaceChildren(dot(), s.state)
  const [rune, mode, color] = {
    agent: ['ᚨ', 'Agent', '#e4c18a'],
    chat: ['ᚲ', 'Chat', '#9ae2ed'],
    read: ['ᚱ', 'Read', '#90cfba'],
    isolated: ['ᛁ', 'Isolated', '#d3b5ea'],
  }[s.mode] || ['ᛟ', 'Custom', '#b4c1d1']
  const mark = el('b', rune)
  mark.setAttribute('aria-hidden', 'true')
  $('#mode').replaceChildren(mark, mode)
  $('#mode').style.setProperty('--mode', color)
  $('#via').replaceChildren(s.caption)
  if (s.parent) {
    const from = rowOf(s.parent)
    $('#via').append(' ', from ? link(from, ' ↗') : 'an inactive session')
  }
  const children = rows.filter((r) => r.parent === s.id)
  $('#children').replaceChildren(...children.map((r) => link(r, ' ↘')))
  $('#merge').hidden = !s.merged
  $('#merge').textContent = many(s.merged, 'file') + ' merged back'
  const peers = rows.filter((r) => s.workspace && r.workspace === s.workspace && s.id !== r.id)
  $('#share').textContent = peers.length
    ? 'Shares files with'
    : !s.workspace
      ? 'No files attached'
      : s.relation === 'fork'
        ? 'Private copy · no other sessions'
        : 'No other sessions share these files.'
  $('#others').replaceChildren(...peers.map((r) => link(r)))
  describeSession()
  controls()
}

function link(row, suffix = '') {
  return button(row.label + suffix, () => select(row.id))
}
function describeSession() {
  const s = current()
  if (!s) return
  const mode =
    access === 'demo' ? 'Offline guide' : [s.provider, s.model].filter(Boolean).join(' / ')
  const path = details?.workspace
  $('#space').replaceChildren(
    path && access !== 'demo' ? path.split('/').filter(Boolean).pop() || '/' : s.realm,
  )
  if (path && access !== 'demo') $('#space').append(el('small', path))
  const stats = [mode, s.backend, many(s.turns, 'turn')]
  const counts = []
  const usage = details?.usage
  if (usage) {
    for (const key of ['total_tokens', 'cost_usd']) {
      const value = usage.totals[key]
      if (value == null) continue
      const measured =
        key === 'cost_usd' ? '$' + value.toFixed(4) : value.toLocaleString() + ' tokens'
      counts.push(measured + (usage.coverage[key] < usage.reports ? ' (partial)' : ''))
    }
  }
  $('#stats').textContent = stats.filter(Boolean).join(' · ')
  if (counts.length) $('#stats').append(el('div', counts.join(' · '), 'usage'))
  $('#memory').hidden = !details?.memory
  const activity = details?.active
  const description = {
    idle: s.turns ? 'The latest turn is complete.' : 'Ready for a first message.',
    approval: 'A tool is waiting for a decision.',
    running: 'A turn is in progress.',
    background: 'A job is running in the background.',
    paused: 'The queue is paused.',
    failed: 'The last turn did not finish.',
  }[s.status]
  const text =
    details?.error && !activity
      ? pretty(details.error)
      : activity?.activity.current
        ? 'Using ' + activity.activity.current
        : activity?.prompt || details?.last || description
  $('#task').textContent = text
  $('#queued').hidden = !s.queued || pane === 'saga'
  $('#queued').textContent = s.queued + ' queued · View saga →'
}

function switchPane(next, poll = true) {
  if (moment) log.end()
  pane = next
  $('#latest').hidden = true
  inspector.dataset.pane = pane
  for (const part of ['overview', 'chat', 'saga']) {
    $('#' + part).hidden = pane !== part
    pressed($('#' + part + 'Tab'), pane === part)
  }
  describeSession()
  controls()
  following = true
  panel.scrollTop = pane === 'chat' ? panel.scrollHeight : 0
  if (poll) refresh()
}
for (const part of ['overview', 'chat', 'saga'])
  $('#' + part + 'Tab').onclick = () => switchPane(part)
$('#queued').onclick = () => switchPane('saga')
$('#memory').onclick = () => notes(current())
$('#branch').onclick = () => branch(current(), act)
$('#review').onclick = () => review(current(), details.approval, act)

function controls() {
  const s = current()
  const enabled = s && online && !busy && !moment && editing() && details
  const run = details?.active
  const approval = s?.status === 'approval' || !!details?.approval
  $('#chatTab').hidden = !editing()
  $('#gate').hidden = !approval || !editing() || !!moment
  $('#review').disabled = !enabled || !details?.approval
  const name = details?.approval?.name
  $('#review').textContent = ['replace_text', 'apply_patch', 'create_file'].includes(name)
    ? 'Review file change'
    : name === 'bash'
      ? 'Review Bash command'
      : 'Review request'
  $('#branch').hidden = !editing() || !!moment
  $('#branch').disabled = !enabled || !!run
  $('#branch').title = run ? 'Wait for this turn to finish' : 'Branch or fork this session'
  $('#composer').hidden =
    !editing() || !!moment || (approval && pane === 'overview' && !prompt.value)
  $('#observe').hidden = editing() || !!moment
  for (const button of document.querySelectorAll('#pauseQueue, #queue button'))
    button.disabled = !enabled
  $('#during').hidden = !run
  $('#stop').disabled = !enabled
  $('#steer').disabled = !enabled || !!run?.tool
  $('#enqueue').disabled = !enabled
  pressed($('#steer'), sendAs === 'steer')
  pressed($('#enqueue'), sendAs === 'enqueue')
  const verb = run ? (sendAs === 'steer' ? 'Steer this turn' : 'Queue a follow-up') : 'Send message'
  prompt.placeholder = (run ? verb : 'Message ' + (s?.label || 'session')) + '…'
  prompt.readOnly = busy
  $('.send').disabled = !enabled || !prompt.value.trim()
  $('.send').setAttribute('aria-label', verb)
  const help =
    run && sendAs === 'steer'
      ? approval
        ? 'Steering will deny the pending request.'
        : 'Steering takes effect at the next opportunity.'
      : details?.queue.paused
        ? 'The follow-up queue is paused.'
        : ''
  $('#sendHelp').textContent = help
  $('#sendHelp').hidden = !help
}

function fit() {
  prompt.style.height = 'auto'
  prompt.style.height = Math.min(140, prompt.scrollHeight) + 'px'
}
prompt.oninput = () => {
  if (prompt.value) drafts.set(id, prompt.value)
  else drafts.delete(id)
  fit()
  controls()
}
prompt.onkeydown = (e) => {
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
    e.preventDefault()
    if (!$('.send').disabled) $('#composer').requestSubmit()
  }
}
$('#enqueue').onclick = () => {
  sendAs = 'enqueue'
  controls()
  prompt.focus()
}
$('#steer').onclick = () => {
  sendAs = 'steer'
  controls()
  prompt.focus()
}
$('#stop').onclick = () => perform('cancel', { run: details.active.id }, 'Turn stopped.')
$('#composer').onsubmit = async (e) => {
  e.preventDefault()
  if ($('.send').disabled) return
  const key = id,
    run = details.active,
    op = run ? sendAs : 'submit'
  const message = op === 'steer' ? 'Direction sent.' : run ? 'Follow-up queued.' : ''
  if ((await perform(op, { prompt: prompt.value, run: run?.id }, message)) && id === key) {
    prompt.value = ''
    drafts.delete(key)
    sendAs = 'enqueue'
    fit()
    if (op === 'submit') switchPane('chat')
    controls()
    prompt.focus({ preventScroll: true })
  }
}

async function perform(...args) {
  try {
    await act(...args)
    return true
  } catch (e) {
    notice(pretty(e.message), true)
    return false
  }
}
async function act(op, fields = {}, success = '') {
  if (!online || busy || !id || moment || !editing()) throw new Error('unavailable')
  const selected = id
  busy = true
  version++
  controls()
  notice(op === 'fork' ? 'Copying workspace…' : '')
  try {
    const result = await request(op, { id: selected, ...fields })
    if (id !== selected) return
    if (op === 'branch' || op === 'fork') {
      const data = await request('graph')
      updateGraph(data, result)
      notice(op === 'fork' ? 'Workspace copied.' : 'Conversation branched.')
    } else notice(success)
  } finally {
    busy = false
    detailExpiry = 0
    version++
    controls()
    refresh()
  }
}

function renderMessages(messages) {
  return messages.map((m) =>
    message(m.steering ? 'Steering' : m.role === 'user' ? 'You' : 'Norn', m.content, m.turn),
  )
}
function atEnd() {
  return panel.scrollHeight - panel.scrollTop - panel.clientHeight < 55
}
$('#latest').onclick = () => {
  $('#latest').hidden = true
  following = true
  panel.scrollTop = panel.scrollHeight
  refresh()
}
panel.addEventListener('scroll', () => {
  if (pane !== 'chat') return
  following = atEnd()
  if (!$('#latest').hidden && following) $('#latest').click()
})
// The approval gate, textarea and queue can all change the viewport height
// without a scroll. Keep following the tail until a reader scrolls away.
new ResizeObserver(() => {
  if (pane === 'chat' && following) panel.scrollTop = panel.scrollHeight
}).observe(panel)
async function chat(key) {
  const s = current()
  const history = $('#history'),
    response = $('#response')
  if (loaded !== s.turns) {
    // Don't replace a reader's earlier pages when another client finishes a turn.
    if (loaded !== null && !following) {
      $('#latest').hidden = false
      return
    }
    const page = await request('dialogue', { id })
    if (key !== version || pane !== 'chat') return
    if (loaded !== null && !following) {
      $('#latest').hidden = false
      return
    }
    loaded = page.turns
    responseStamp = null
    before = page.before
    $('#earlier').hidden = before === null
    $('#latest').hidden = true
    history.replaceChildren(...renderMessages(page.messages))
  }
  const active = details.active
  const stamp = JSON.stringify([active?.id, active?.activity, details.approval, details.error])
  if (stamp === responseStamp) {
    if (following) panel.scrollTop = panel.scrollHeight
    return
  }
  responseStamp = stamp
  const nodes = []
  if (active) {
    if (!active.tool) nodes.push(message('You', active.prompt))
    const a = active.activity
    const partial = (a.clipped ? '… ' : '') + a.partial
    const feedback = details.approval
      ? 'Waiting for a decision.'
      : a.current
        ? 'Using ' + a.current + '…'
        : 'Working…'
    nodes.push(message('Norn', partial || a.progress || feedback))
  } else if (details.error) nodes.push(el('p', pretty(details.error), 'warn'))
  else if (!history.childElementCount)
    nodes.push(el('p', 'Send a message to start this conversation.'))
  response.replaceChildren(...nodes)
  if (following) panel.scrollTop = panel.scrollHeight
}
$('#earlier').onclick = async () => {
  const key = version
  $('#earlier').disabled = true
  try {
    const page = await request('dialogue', { id, before })
    if (key !== version || pane !== 'chat') return
    const height = panel.scrollHeight
    before = page.before
    $('#earlier').hidden = before === null
    $('#history').prepend(...renderMessages(page.messages))
    panel.scrollTop += panel.scrollHeight - height
  } catch (e) {
    notice(pretty(e.message), true)
  } finally {
    $('#earlier').disabled = false
  }
}

function updateGraph(data, preferred) {
  if (access !== data.access) {
    access = data.access
    $('#access').textContent = {
      demo: 'Offline demo',
      control: 'Live control',
      observe: 'Read only',
    }[access]
    $('#access').disabled = false
  }
  const next = JSON.stringify(data.sessions)
  if (next === signature && !preferred) return
  signature = next
  rows = describe(data)
  for (const key of drafts.keys()) if (!rowOf(key)) drafts.delete(key)
  const target =
    rowOf(preferred) ||
    current() ||
    rowOf(data.selected) ||
    rows.find((s) => s.status === 'approval') ||
    rows[0]
  if (target?.id !== id) select(target?.id || null, false)
  if (!target) {
    $('#emptyTitle').textContent = 'No live sessions'
    $('#emptyText').textContent =
      'Start a session in the Norn service. It will appear here as soon as it opens.'
    $('#example').hidden = false
  }
  drawSelection()
}

function connection(ok, error) {
  online = ok
  detailExpiry = 0
  $('#connection').hidden = ok
  if (!ok) {
    $('#connection').textContent =
      error === 'unauthorized' ? pretty(error) : 'Connection lost. Retrying…'
    if (!rows.length) $('#emptyTitle').textContent = 'Waiting for Norn'
    dismiss()
  }
  controls()
}

// Poll the lightweight directory, never the transcripts of all peers.
// The selection version discards late responses during navigation or writes.
function refresh() {
  clearTimeout(timer)
  if (processing || busy) {
    dirty = true
    return
  }
  if (document.hidden) return
  tick()
}
async function tick() {
  processing = true
  dirty = false
  try {
    const key = version
    const data = await request('graph')
    if (key !== version || busy) return
    updateGraph(data)
    if (!online) connection(true)
    if (!id || moment) return
    const selected = version,
      s = current()
    // A full info call can include a skill catalogue and recent dialogue.
    // When a session is quiet, use its directory entry to invalidate this
    // snapshot, plus an occasional refresh for settings-only changes.
    const stamp = JSON.stringify(s)
    if (editing() && (stamp !== detailStamp || performance.now() >= detailExpiry)) {
      const d = await request('details', { id })
      if (selected !== version || busy) return
      detailStamp = stamp
      detailExpiry = performance.now() + (d.active || s.jobs ? 0 : 15000)
      checkReview(d.approval?.id)
      if (d.active?.id !== previousTurn) {
        sendAs = 'enqueue'
        if (previousTurn && prompt.value)
          notice('The previous turn ended. Check your message before sending.')
        previousTurn = d.active?.id
      }
      details = d
      describeSession()
      controls()
    }
    if (pane === 'chat' && details) await chat(selected)
    if (pane === 'saga') {
      log.render(s, details, perform)
      await log.follow()
    }
  } catch (error) {
    connection(false, error.message)
  } finally {
    processing = false
    if (!busy && !document.hidden) {
      const delay = dirty ? 0 : !online ? 3200 : current()?.status === 'running' ? 590 : 1550
      timer = setTimeout(refresh, delay)
    }
  }
}
document.addEventListener('visibilitychange', () => {
  detailExpiry = 0
  refresh()
})
refresh()
import('./tree.js')
  .then(({ grove }) => {
    tree = grove(select, noGraphics)
    updateTree()
  })
  .catch(noGraphics)
