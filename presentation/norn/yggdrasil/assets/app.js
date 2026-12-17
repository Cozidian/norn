import {
  $,
  request,
  watch,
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
import {
  review,
  branch,
  help,
  dismiss,
  directoryChanged,
  checkReview,
  close,
  confirmAction,
  visible,
} from './dialogs.js'
import {
  sessions,
  newSession,
  contextPicker,
  permissions,
  changeModel,
  promptHistory,
  usePrompt,
} from './sessions.js'
import { commands } from './commands.js'
import { jobs, memory } from './work.js'

const prompt = $('#prompt'),
  panel = $('#panel'),
  inspector = $('#inspector')
const reduced = matchMedia('(prefers-reduced-motion: reduce)')
let playing = !reduced.matches,
  tree = null,
  showTree = true,
  expanded = false,
  moment = null
let access,
  privateScope = false,
  stream = null,
  update = null,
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
const context = new Map()
const emptyAttachments = () => ({ files: [], skills: [] })
const attached = () => context.get(id) || emptyAttachments()
const hasAttachments = () => attached().files.length + attached().skills.length > 0
const hasDraft = () => !!prompt.value || hasAttachments()
const current = () => rows.find((s) => s.id === id)
const rowOf = (key) => rows.find((s) => s.id === key)
const number = (n) => String(n).padStart(2, '0')
const updateTree = () => tree?.(rows, id, showTree && !expanded, playing, moment)
const log = saga((next) => {
  moment = next
  updateTree()
  controls()
})

function session() {
  const target = id
  return {
    row: current(),
    get rows() {
      return rows
    },
    details,
    demo: access === 'demo',
    private: privateScope,
    attachments: attached(),
    activity: !$('#activity').hidden,
    earlier: pane === 'chat' && before != null,
    loadEarlier: () => $('#earlier').click(),
    steer: () => $('#steer').click(),
    toggleActivity: () => {
      if (pane !== 'chat') switchPane('chat')
      const activity = $('#activity')
      activity.open = !activity.open
      activity.scrollIntoView({ block: 'nearest' })
    },
    clear: () => {
      context.delete(target)
      renderContext()
      prompt.focus()
    },
    hasDraft,
    pick: select,
    pane: switchPane,
    act: (...args) => {
      if (target !== id) throw new Error('Session changed. Choose the action again.')
      return act(...args)
    },
    toggle: (kind, item) => {
      if (target !== id) return
      const items = attached()
      const group = items[kind]
      if (group.includes(item)) group.splice(group.indexOf(item), 1)
      else {
        if (kind === 'files' && group.length >= 12) throw new Error('invalid_attachments')
        group.push(item)
      }
      context.set(id, items)
      close()
      renderContext()
      prompt.focus()
    },
    focus: () => prompt.focus(),
    insert: (text, owner = target) => {
      if (id !== owner) return
      prompt.setRangeText(text, prompt.selectionStart, prompt.selectionEnd, 'end')
      prompt.oninput()
      prompt.focus()
    },
    branch: (turn) => branch(current(), act, access === 'demo', turn),
  }
}

function renderContext() {
  const holder = $('#attached')
  holder.replaceChildren()
  for (const [kind, list] of Object.entries(attached()))
    for (const item of list) {
      const chip = button((kind === 'files' ? '@' : '$') + item + ' ×', () =>
        session().toggle(kind, item),
      )
      chip.title = 'Remove ' + visible(item)
      chip.disabled = busy
      holder.append(chip)
    }
  if (hasAttachments()) sendAs = 'enqueue'
  controls()
}

function listen() {
  stream?.abort()
  clearTimeout(update)
  update = null
  if (!id || document.hidden) return
  stream = new AbortController()
  const selected = id
  watch(id, stream.signal, (event) => {
    if (id !== selected) return
    if (['tool_started', 'tool_finished', 'files', 'skills'].includes(event.type))
      showActivity(event)
    if (update) return
    update = setTimeout(
      () => {
        update = null
        detailExpiry = 0
        refresh()
      },
      event.type === 'progress' ? 180 : 45,
    )
  })
}

function showActivity(event) {
  const activity = $('#activity')
  const body = activity.querySelector('div')
  const title = activity.querySelector('summary')
  if (event.names) {
    body.append(
      el(
        'small',
        event.names
          .map((name) => (event.type === 'skills' ? '$' : '@') + visible(name))
          .join(' · '),
      ),
    )
  } else {
    const item = el('details')
    const started = event.type === 'tool_started'
    const name = (started ? 'Run ' : event.ok ? 'Result · ' : 'Failed · ') + visible(event.name)
    let text = event.preview
    try {
      text = JSON.stringify(JSON.parse(text), null, 2)
    } catch {
      /* plain text */
    }
    item.append(el('summary', name, started || event.ok ? '' : 'warn'), el('pre', visible(text)))
    body.append(item)
  }
  while (body.childElementCount > 36) body.firstChild.remove()
  title.textContent = 'Live tool activity · ' + body.childElementCount
  activity.hidden = false
}

function expand(on) {
  expanded = on
  const toggle = $('#expand')
  const label = on ? 'Restore split view' : 'Expand conversation'
  toggle.title = label
  toggle.setAttribute('aria-label', label)
  pressed(toggle, on)
  pressed($('#tree'), !on && showTree)
  pressed($('#flat'), !on && !showTree)
  $('main').classList.toggle('expanded', on)
  $('#scene').hidden = on
  fit()
  updateTree()
  if (on) window.scrollTo(0, 0)
}
$('#expand').onclick = () => expand(!expanded)
function showView(on) {
  if (expanded) expand(false)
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
$('#new').onclick = $('#create').onclick = () => newSession(session())
$('#sessions').onclick = () => sessions(session())
$('#resume').onclick = () => sessions(session(), true)
$('#actionsMenu').onclick = () => commands(session())
$('#mode').onclick = () => permissions(session())
$('#model').onclick = () => changeModel(session())
$('#addFile').onclick = () => {
  if (!details?.workspace || current()?.mode === 'chat') permissions(session())
  else contextPicker(session(), 'files')
}
$('#addSkill').onclick = () => contextPicker(session(), 'skills')
$('#jobLink').onclick = () => jobs(session())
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
      const ambiguous = s.root && rows.some((t) => t.realm === s.realm && t.root !== s.root)
      const heading = el('h3', ambiguous ? s.root : s.realm)
      if (s.root) heading.title = s.root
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
  if ($('#modal').open) return
  if (expanded && event.key === 'Escape' && !event.isComposing) {
    expand(false)
    return
  }
  if ((event.ctrlKey || event.metaKey) && !event.altKey && online && !busy && !moment) {
    const action = {
      s: () => sessions(session()),
      o: $('#activity').hidden ? null : () => session().toggleActivity(),
      k: () => commands(session()),
      p: () => changeModel(session()),
      r: () => promptHistory(session()),
    }[event.key.toLowerCase()]
    if (
      action &&
      (event.key.toLowerCase() === 's' ||
        (current() && details && !(access === 'demo' && event.key.toLowerCase() === 'p')))
    ) {
      event.preventDefault()
      action()
      return
    }
  }
  if (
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
  if (next === id || (poll && busy) || (next && !rowOf(next))) return
  if (id && prompt.value && (current() || !privateScope)) drafts.set(id, prompt.value)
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
  $('#activity').hidden = true
  $('#activity').open = false
  $('#activity div').replaceChildren()
  $('#history').replaceChildren()
  $('#response').replaceChildren()
  $('#latest').hidden = true
  $('#earlier').hidden = true
  notice()
  log.reset(next)
  inspector.hidden = !next
  $('#empty').hidden = !!next
  renderContext()
  listen()
  if (!next) {
    if (expanded) expand(false)
    return
  }
  $('#announce').textContent = current().label + ', ' + current().state
  drawSelection()
  switchPane(access === 'demo' ? 'overview' : 'chat', false)
  fit()
  if (poll) refresh()
}

function drawSelection() {
  const s = current()
  updateTree()
  if (!showTree) drawList()
  const waiting = rows.filter((r) => r.status === 'approval' && r.id !== id)
  $('#sessions').classList.toggle('attention', waiting.length > 0)
  $('#sessions').title = waiting.length
    ? many(waiting.length, 'session') + ' waiting for approval'
    : 'Find a session (Ctrl S)'
  $('#waiting').hidden = !waiting.length
  $('#total').hidden = !!waiting.length
  $('#waiting').textContent = '◆  ' + waiting.length + ' waiting'
  $('#waiting').onclick = () => select(waiting[0].id)
  if (!s) return
  const position = 'Session ' + number(rows.indexOf(s) + 1) + ' / ' + number(rows.length)
  $('#count').textContent = s.root ? s.realm : position
  $('#count').classList.toggle('folder', !!s.root)
  $('#count').title = s.root ? s.root + ' · ' + position : position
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
  if (access !== 'demo') {
    const approval = (s.auto ?? details?.auto) === false ? 'Ask' : 'Auto'
    if (s.mode === 'agent' || s.mode === 'isolated') $('#mode').append(' · ' + approval)
    $('#mode').title = 'Workspace and access' + (s.root ? ' · ' + s.root : '')
  }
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
  $('#jobLink').hidden = access === 'demo' || !details?.jobs?.length
  $('#jobLink').textContent = 'Background jobs · ' + (details?.jobs?.length || 0)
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
$('#memory').onclick = () => memory(session())
$('#branch').onclick = () => session().branch()
$('#review').onclick = () => review(current(), details.approval, act)

function controls() {
  const s = current()
  const enabled = s && online && !busy && !moment && details
  const demo = access === 'demo'
  $('#actionsMenu').disabled = !enabled
  $('#mode').disabled = demo || !enabled
  $('#composerBar').hidden = demo
  $('#model').textContent = s?.model || 'Choose model'
  $('#model').disabled = !enabled
  $('#addSkill').disabled = !enabled || !details?.skills || s.mode === 'chat'
  $('#addFile').disabled = !enabled
  for (const part of ['#new', '#sessions', '#create', '#resume'])
    $(part).disabled = !online || busy || !!moment
  const run = details?.active
  const approval = s?.status === 'approval' || !!details?.approval
  $('#gate').hidden = !approval || !!moment
  $('#review').disabled = !enabled || !details?.approval
  const name = details?.approval?.name

  $('#review').textContent = ['replace_text', 'apply_patch', 'create_file'].includes(name)
    ? 'Review file change'
    : name === 'bash'
      ? 'Review Bash command'
      : 'Review request'
  $('#branch').hidden = !!moment
  $('#branch').disabled = !enabled || !!run
  $('#branch').title = run ? 'Wait for this turn to finish' : 'Branch or fork this session'
  $('#composer').hidden = !!moment || (approval && pane === 'overview' && !prompt.value)
  for (const button of document.querySelectorAll('#clearQueue, #pauseQueue, #queue button'))
    button.disabled = !enabled
  $('#during').hidden = !run
  $('#stop').disabled = !enabled
  $('#steer').disabled = !enabled || !!run?.tool || hasAttachments()
  $('#enqueue').disabled = !enabled
  pressed($('#steer'), sendAs === 'steer')
  pressed($('#enqueue'), sendAs === 'enqueue')
  const queued = run || details?.queue.paused || details?.queue.items.length
  const verb = queued
    ? run && sendAs === 'steer'
      ? 'Steer this turn'
      : 'Queue a follow-up'
    : 'Send message'
  prompt.placeholder = (queued ? verb : s?.name ? 'Message ' + s.name : 'Message Norn') + '…'
  prompt.readOnly = busy
  for (const chip of document.querySelectorAll('#attached button')) chip.disabled = busy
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
  if (!e.isComposing && !e.ctrlKey && !e.altKey && !e.metaKey && !busy && details) {
    const start = prompt.selectionStart
    if (e.key === '/' && !prompt.value) {
      e.preventDefault()
      commands(session())
      return
    }
    const node = e.key === '$' ? $('#addSkill') : e.key === '@' ? $('#addFile') : null
    if (
      node &&
      access !== 'demo' &&
      !node.disabled &&
      (start === 0 || /\s/.test(prompt.value[start - 1]))
    ) {
      e.preventDefault()
      node.click()
      return
    }
  }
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
    op = run ? sendAs : details.queue.paused || details.queue.items.length ? 'enqueue' : 'submit'
  const message = op === 'steer' ? 'Direction sent.' : op === 'enqueue' ? 'Follow-up queued.' : ''
  if (await perform(op, { prompt: prompt.value, run: run?.id, ...attached() }, message)) {
    drafts.delete(key)
    context.delete(key)
    if (id !== key) return
    prompt.value = ''
    renderContext()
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
  const global = ['new', 'resume'].includes(op)
  if (!online || busy || (!id && !global) || moment) throw new Error('unavailable')
  const selected = id
  busy = true
  version++
  controls()
  notice(op === 'fork' ? 'Copying workspace…' : '')
  try {
    const result = await request(op, global ? fields : { id: selected, ...fields })
    if (id !== selected) return
    const changes = [
      'new',
      'new_session',
      'handoff',
      'resume',
      'fork',
      'branch',
      'permissions',
      'archive',
    ].includes(op)
    if (changes) {
      const data = await request('directory')
      if (id !== selected) return
      const next = op === 'archive' ? null : result
      updateGraph(data, next)
      if (next && current() && (global || id !== selected)) {
        switchPane('chat', false)
        if (!$('#composer').hidden) prompt.focus({ preventScroll: true })
      }
      if (!next && !id) dismiss()
      notice(
        success ||
          {
            fork: 'Workspace copied.',
            branch: 'Conversation branched.',
            handoff: 'Dialogue copied.',
          }[op],
      )
    } else notice(success)
    return result
  } finally {
    busy = false
    detailExpiry = 0
    version++
    controls()
    refresh()
  }
}

function renderMessages(messages) {
  return messages.map((m) => {
    const node = message(
      m.steering ? 'Steering' : m.role === 'user' ? 'You' : 'Norn',
      m.content,
      m.turn,
    )
    if (m.role === 'user' && !m.steering && m.turn) {
      const more = button('•••', () => usePrompt(session(), m), 'promptMenu')
      more.setAttribute('aria-label', 'Prompt actions for turn ' + m.turn)
      node.querySelector('.micro').append(more)
    }
    return node
  })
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
    privateScope = data.private
    $('#resume').hidden = privateScope
    $('#access').textContent = {
      demo: 'Offline demo',
      control: privateScope ? 'Private' : 'Help',
    }[access]
    $('#access').disabled = false
  }
  const next = JSON.stringify(data.sessions)
  if (next === signature && !preferred) return
  signature = next
  rows = describe(data)
  directoryChanged(rows)
  // A new peer must not close setup or the chooser on an empty tree.
  if (!id && !preferred && rows.length && $('#modal').open) {
    drawSelection()
    return
  }
  // Another client can archive the selected chat mid-keystroke. Keep its
  // text in this tab for an explicit resume, but drop file and skill grants.
  const closed = id && !current()
  const keptDraft = closed && !privateScope && drafts.has(id)
  if (closed) prompt.blur()
  for (const key of context.keys()) if (!rowOf(key)) context.delete(key)
  if (privateScope) for (const key of drafts.keys()) if (!rowOf(key)) drafts.delete(key)
  const target =
    rowOf(preferred) ||
    current() ||
    rowOf(data.selected) ||
    rows.find((s) => s.status === 'approval') ||
    rows[0]
  if ((target?.id || null) !== id) select(target?.id || null, false)
  const reminder = 'That chat closed elsewhere. Resume it in this tab to recover your draft.'
  if (!target) {
    $('#emptyTitle').textContent = 'Start a conversation'
    $('#emptyText').textContent = keptDraft
      ? reminder
      : 'Choose a model and workspace here. Chats and jobs you start in the terminal will appear here too.'
    $('#begin').hidden = false
  } else if (keptDraft) notice(reminder)
  drawSelection()
}

$('#modal').addEventListener('close', () => {
  if (!id && rows.length && !$('#modal').open) {
    signature = null
    refresh()
  }
})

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
    const data = await request('directory')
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
    if (stamp !== detailStamp || performance.now() >= detailExpiry) {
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
      if (
        (s.mode === 'chat' || (details && d.workspace !== details.workspace)) &&
        hasAttachments()
      ) {
        context.delete(id)
        renderContext()
        notice('Workspace changed. Choose your attachments again.')
      }
      details = d
      describeSession()
      controls()
    }
    if (pane === 'chat' && details) await chat(selected)
    if (pane === 'saga') {
      log.render(s, details, perform, editQueue, clearQueue)
      await log.follow()
    }
  } catch (error) {
    if (error.message === 'not_found') dirty = true
    else connection(false, error.message)
  } finally {
    processing = false
    if (!busy && !document.hidden) {
      const delay = dirty ? 0 : !online ? 3200 : current()?.status === 'running' ? 590 : 1550
      timer = setTimeout(refresh, delay)
    }
  }
}
async function editQueue(item) {
  if (hasDraft()) return notice('Clear your draft before editing a queued message.', true)
  const key = id
  if ((await perform('dequeue', { item: item.id })) && id === key) {
    context.set(key, { files: item.files || [], skills: item.skills || [] })
    prompt.value = item.prompt
    prompt.oninput()
    renderContext()
    prompt.focus()
  }
}
function clearQueue() {
  confirmAction(
    current(),
    'Clear queued messages?',
    'Remove all waiting messages from this session. The current turn keeps running.',
    'Clear queue',
    () => act('clear_queue'),
  )
}
document.addEventListener('visibilitychange', () => {
  listen()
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
