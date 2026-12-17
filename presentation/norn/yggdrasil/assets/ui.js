// Only the initial document sees the launcher fragment. No credentials in
// requests for static assets, browser history, cookies or outbound links.
let token = location.hash.slice(1)
try {
  if (token) sessionStorage.setItem('norn', token)
  else token = sessionStorage.getItem('norn')
} catch {
  /* A private window can decline storage. */
}
if (location.hash) history.replaceState(null, '', location.pathname)

export async function request(op, fields = {}) {
  if (!token) throw new Error('unauthorized')
  const body = JSON.stringify({ op, ...fields })
  if (new TextEncoder().encode(body).length > 96 * 1024) throw new Error('too_large')
  const response = await fetch('/api', {
    method: 'POST',
    mode: 'same-origin',
    credentials: 'omit',
    redirect: 'error',
    cache: 'no-store',
    headers: { 'Content-Type': 'application/json', 'X-Norn-Token': token },
    body,
    signal: AbortSignal.timeout(op === 'fork' ? 120000 : 15000),
  })
  const message = await response.json()
  if (!response.ok) throw new Error(message.error || 'unavailable')
  return message.ok
}

export const $ = (selector) => document.querySelector(selector)
export function el(tag, text = '', name = '') {
  const node = document.createElement(tag)
  node.textContent = text
  if (name) node.className = name
  return node
}
export function button(label, click, name) {
  const node = el('button', label, name)
  node.type = 'button'
  node.onclick = click
  return node
}
export function pressed(node, value) {
  node.setAttribute('aria-pressed', String(value))
}
export function dot() {
  return el('i', '', 'dot')
}
export function tone(node, row) {
  node.dataset.status = row.status
  node.style.setProperty('--tone', row.tone)
}
export const many = (n, what) => n + ' ' + what + (n === 1 ? '' : 's')
export function pretty(reason) {
  const messages = {
    stale_request: 'This request has already been resolved or replaced.',
    busy: 'Wait for the current turn to finish.',
    idle: 'That turn has already finished.',
    stale_run: 'The active turn changed. Check the session before sending again.',
    read_only: 'Restart the viewer with --control to act on this session.',
    not_found: 'This session is no longer live.',
    invalid_session_name: 'Use 1–80 characters without control characters.',
    no_environment: 'This session has no workspace to copy.',
    queue_full: 'The queue is full. Remove a message or let a turn finish.',
    too_large: 'This message is too long. Try sending a shorter one.',
    unauthorized: 'Open the complete private link printed by Norn.',
    runtime_unavailable: 'The Norn service is unavailable.',
    disconnected: 'Connection lost. Check the terminal before trying again.',
  }
  return Object.hasOwn(messages, reason) ? messages[reason] : String(reason).replaceAll('_', ' ')
}

const states = {
  approval: ['Waiting for approval', '#ffab74'],
  running: ['Running', '#8ee4ef'],
  idle: ['Ready', '#ebce91'],
  background: ['Job running', '#8ee4ef'],
  paused: ['Queue paused', '#cab6e7'],
  failed: ['Turn failed', '#ffa083'],
}
const lineage = {
  fork: 'Forked from',
  branch: 'Branched from',
  continuation: 'Continued from',
  handoff: 'Handed off from',
  unknown: 'From',
}
export function describe(data) {
  const rows = data.sessions.map((s) => {
    const [state, tone] = s.delegating
      ? ['Delegating', '#8ee4ef']
      : states[s.status] || ['Unavailable', '#a5b2bc']
    const label = s.name || 'Session ' + s.id.slice(-5)
    const realm = !s.workspace
      ? 'No workspace'
      : data.realms[s.workspace] || 'Realm ' + s.workspace.slice(-5)
    const caption = s.parent ? lineage[s.relation] || 'From' : 'Independent conversation'
    return { ...s, label, realm, caption, state, tone }
  })
  const parents = new Set(rows.map((s) => s.parent))
  for (const s of rows) {
    if (!s.parent && parents.has(s.id)) s.caption = 'Original conversation'
  }
  return rows
}

// Treat every model message, tool argument and filename as untrusted text.
// Render fenced blocks as inert preformatted text. Never evaluate markup.
export function message(role, text, turn) {
  const node = el('div', '', 'message')
  node.dataset.role = role === 'You' || role === 'Steering' ? 'user' : 'assistant'
  node.append(el('span', role + (turn ? ' · ' + turn : ''), 'micro'))
  const code = /```([a-z0-9_-]*)[ \t]*\n([\s\S]*?)```/gi
  let offset = 0
  for (const match of text.matchAll(code)) {
    node.append(text.slice(offset, match.index))
    let block = match[2]
    if (match[1].toLowerCase() === 'json') {
      try {
        block = JSON.stringify(JSON.parse(block), null, 2)
      } catch {
        /* keep incomplete JSON */
      }
    }
    node.append(el('pre', block))
    offset = match.index + match[0].length
  }
  node.append(text.slice(offset))
  return node
}
