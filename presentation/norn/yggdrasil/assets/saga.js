import { $, el, button, many, request, pretty } from './ui.js'

const names = {
  opened: 'Session opened',
  renamed: 'Renamed',
  started: 'Turn started',
  model_started: 'Model called',
  tool_started: 'Tool started',
  delegate_started: 'Delegate sent',
  delegate_finished: 'Delegate returned',
  tool_finished: 'Tool finished',
  approval_requested: 'Approval requested',
  review_started: 'Review started',
  finished: 'Turn finished',
  queued: 'Message queued',
  dequeued: 'Message removed',
  steered: 'Direction delivered',
  queue_cleared: 'Queue cleared',
  queue_paused: 'Queue paused',
  queue_resumed: 'Queue resumed',
  edited: 'File edited',
  undone: 'Edit undone',
  job_started: 'Job started',
  job_finished: 'Job finished',
  compacted: 'Context compacted',
  files_selected: 'Files selected',
  skills_selected: 'Skills selected',
  approvals_changed: 'Approval settings changed',
}
function label(e) {
  if (e.type === 'permission')
    return (
      { allow: 'Tool allowed', deny: 'Tool denied', ask: 'Review needed' }[e.action] ||
      'Permission checked'
    )
  if (e.type === 'files_merged') return many(e.count, 'file') + ' merged back'
  if (e.type === 'delegate_finished' && !e.ok) return 'Delegate failed'
  if (e.ok === false) return e.type === 'tool_finished' ? 'Tool failed' : 'Turn interrupted'
  return names[e.type] || 'Activity'
}
const time = (e) =>
  new Date(e.at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' })

// Replay never invokes a command. It steps through a frozen, bounded window
// of the selected journal, independently of the live queue and model.
export function saga(setMoment) {
  let id = null,
    events = [],
    cursor = 0,
    omitted = 0,
    frame = -1,
    timer = null,
    pending = false,
    epoch = 0,
    lastQueue = null
  const player = $('#player'),
    seek = $('#seek'),
    list = $('#events'),
    toggle = $('#play')
  function draw() {
    const rows = events.map((e, index) => {
      const item = el('li', label(e), index === frame ? 'current' : '')
      const clock = el('time', time(e))
      clock.title = new Date(e.at).toLocaleString()
      item.append(clock)
      return item
    })
    list.replaceChildren(...rows.reverse())
    $('#omitted').hidden = !omitted
    $('#omitted').textContent = omitted + ' older events omitted.'
    $('#replay').disabled = events.length === 0
  }
  function pause() {
    clearInterval(timer)
    timer = null
    toggle.textContent = 'Play'
  }
  function end() {
    pause()
    frame = -1
    player.hidden = true
    $('#replay').hidden = false
    setMoment(null)
    draw()
  }
  function move(index) {
    frame = index
    const e = events[index]
    const waiting = e.type === 'approval_requested' || e.ok === false
    seek.value = index
    $('#position').textContent = index + 1 + ' / ' + events.length
    $('#moment').textContent = time(e) + ' · ' + label(e)
    list.querySelector('.current')?.classList.remove('current')
    list.children[events.length - index - 1]?.classList.add('current')
    setMoment({
      id,
      delegate: e.type === 'delegate_started',
      tone: waiting ? '#ffab74' : '#a3eaff',
      fraction: index / Math.max(1, events.length - 1),
    })
    if (frame === events.length - 1) pause()
  }
  function play() {
    if (frame === events.length - 1) move(0)
    if (events.length <= 1) return
    toggle.textContent = 'Pause'
    timer = setInterval(() => move(frame + 1), 1050)
  }
  toggle.onclick = () => (timer ? pause() : play())
  seek.oninput = () => {
    pause()
    move(Number(seek.value))
  }
  $('#live').onclick = end
  $('#replay').onclick = () => {
    player.hidden = false
    $('#replay').hidden = true
    seek.max = events.length - 1
    move(0)
    seek.focus()
    if (!matchMedia('(prefers-reduced-motion: reduce)').matches) play()
  }
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) pause()
  })
  function reset(next) {
    epoch++
    pending = false
    events = []
    cursor = 0
    omitted = 0
    lastQueue = null
    $('#pauseQueue').hidden = true
    id = next
    end()
    $('#now').replaceChildren()
    $('#queue').replaceChildren()
  }
  async function follow() {
    if (!id || pending || frame >= 0) return
    const key = epoch
    pending = true
    try {
      const result = await request('timeline', { id, cursor })
      if (key !== epoch || frame >= 0) return
      const changed = !cursor || result.events.length
      cursor = result.cursor
      if (!changed) return
      const all = events.concat(result.events)
      omitted += result.omitted + Math.max(0, all.length - 160)
      events = all.slice(-160)
      draw()
    } catch (e) {
      if (key !== epoch) return
      if (e.message === 'invalid_cursor') reset(id)
      $('#omitted').textContent =
        e.message === 'ephemeral_history' ? 'This session has no saved journal.' : pretty(e.message)
      $('#omitted').hidden = false
    } finally {
      if (key === epoch) pending = false
    }
  }
  function render(row, details, act, edit, clear) {
    if (frame >= 0) return
    const active = details?.active
    const now = $('#now')
    now.replaceChildren(row.state + ' · ' + many(row.turns, 'turn'))
    if (row.jobs) now.append(' · ' + many(row.jobs, 'job'))
    if (active) {
      const a = active.activity
      now.append(
        el(
          'small',
          [
            a.current,
            many(a.steps, 'step'),
            many(a.calls, 'tool call'),
            Math.floor(active.elapsed_ms / 1000) + 's',
          ]
            .filter(Boolean)
            .join(' · '),
        ),
      )
    }
    const q = details?.queue,
      hold = $('#pauseQueue'),
      queue = $('#queue')
    const key = JSON.stringify(q || row.queued)
    if (key === lastQueue) return
    lastQueue = key
    hold.hidden = !q || (!q.paused && !q.items.length)
    $('#clearQueue').hidden = !(q?.items.length > 1)
    $('#clearQueue').onclick = clear
    if (q) {
      hold.textContent = q.paused ? 'Resume' : 'Pause'
      hold.onclick = () => act(q.paused ? 'resume_queue' : 'pause_queue')
    }
    const entries = q?.items.map((item) => {
      const line = el('div')
      const text = el('span', (item.kind === 'steer' ? 'Steer · ' : '') + item.prompt)
      const attachments = [
        ...(item.files || []).map((p) => '@' + p),
        ...(item.skills || []).map((p) => '$' + p),
      ]
      if (attachments.length) text.append(el('small', attachments.join(' ')))
      const actions = el('div', '', 'inline')
      actions.append(
        button('Edit', () => edit(item), 'link'),
        button('Remove', () => act('dequeue', { item: item.id }), 'link'),
      )
      line.append(text, actions)
      return line
    })
    queue.replaceChildren(
      ...(entries?.length
        ? entries
        : [
            row.queued
              ? many(row.queued, 'message') + ' queued'
              : q?.paused
                ? 'Queue paused.'
                : 'Nothing queued.',
          ]),
    )
  }
  return { reset, render, follow, end }
}
