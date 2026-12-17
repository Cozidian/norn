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
    signal: AbortSignal.timeout(
      ['fork', 'models', 'new', 'permissions', 'saved', 'checkpoint', 'resume'].includes(op)
        ? 120000
        : 15000,
    ),
  })
  const message = await response.json()
  if (!response.ok) throw new Error(message.error || 'unavailable')
  return message.ok
}

// Subscribe only while this tab is showing the conversation. The ordinary
// directory poll doubles as a fallback when streams are full or unsupported.
export async function watch(id, signal, receive) {
  while (!signal.aborted) {
    try {
      const stream = await fetch('/events', {
        method: 'POST',
        mode: 'same-origin',
        credentials: 'omit',
        redirect: 'error',
        cache: 'no-store',
        headers: { 'Content-Type': 'application/json', 'X-Norn-Token': token },
        body: JSON.stringify({ id }),
        signal,
      })
      if (stream.ok) {
        const reader = stream.body.pipeThrough(new TextDecoderStream()).getReader()
        let tail = ''
        while (!signal.aborted) {
          const { done, value } = await reader.read()
          if (done) break
          const lines = (tail + value).split('\n')
          tail = lines.pop()
          for (const line of lines) if (line && !signal.aborted) receive(JSON.parse(line))
        }
      }
    } catch {
      // A stream cannot submit, retry or replay a command. Re-read snapshots.
    }
    if (!signal.aborted) await new Promise((resolve) => setTimeout(resolve, 5000))
  }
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
    incompatible_service:
      'This action needs a newer service. When work is idle, run norn stop and reopen Norn.',
    invalid_request: 'Check the selection and try again.',
    jobs_running: 'Stop running jobs first.',
    queue_pending: 'Finish or clear queued messages before archiving.',
    live_forks: 'A workspace copy is still live. Review it and archive it first.',
    invalid_model: 'Choose a model or enter a valid ID.',
    no_environment: 'This session has no workspace to copy.',
    session_unavailable:
      'This session is unavailable. Choose another or reopen it from Saved conversations.',
    stale_edit: 'This file has changed. Reopen Changes before trying again.',
    no_provider: 'Choose a provider.',
    missing_model: 'Choose a model or enter its exact ID.',
    invalid_note_key: 'Use letters, numbers, underscores or dashes. Start with a letter or number.',
    backend_mismatch:
      'This directory is open with a different engine. Choose another folder or make an isolated copy from Permissions.',
    workspace_required: 'Choose a workspace and grant file access first.',
    enoent: 'That path does not exist. Check the folder on this computer.',
    eexist: 'That path already exists. Choose a new name.',
    invalid_attachments: 'Check your files. You can attach up to 12 per message.',
    unknown_skill: 'This skill is no longer available. Choose it again.',
    unknown_job: 'This job is no longer available.',
    missing_key: 'Configure this provider in the terminal first.',
    parent_read_only: 'The original workspace must allow edits to import this file.',
    memory_disabled: 'Memory is disabled or this session cannot access those notes.',
    queue_paused: 'Resume the waiting queue first.',
    steer_text_only: 'Steering accepts text only. Queue your attachments instead.',
    not_found: 'This session is no longer live.',
    invalid_session_name: 'Use 1–80 characters without control characters.',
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
    const label = s.name || s.title || 'Session ' + s.id.slice(-5)
    const realm = !s.workspace
      ? 'No workspace'
      : data.realms[s.workspace] ||
        s.root?.split('/').filter(Boolean).pop() ||
        'Realm ' + s.workspace.slice(-5)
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
// Provider output is data. Render a small subset as text nodes without
// loading remote images, making live links, or parsing arbitrary HTML.
function prose(node, text) {
  let start = 0
  const markers =
    /^ {0,3}#{1,6} ([^\n]{1,256})$|`([^`\n]{1,512})`|\*\*([^*\n]{1,512})\*\*|^([ \t]{0,3})[-*] (?=\S)/gm
  let budget = 768
  for (const match of text.matchAll(markers)) {
    if (!budget--) break
    if (start < match.index) node.append(text.slice(start, match.index))
    if (match[1]) node.append(el('strong', match[1], 'heading'))
    else if (match[2]) node.append(el('code', match[2]))
    else if (match[3]) node.append(el('strong', match[3]))
    else node.append(match[4] + '• ')
    start = match.index + match[0].length
  }
  if (start < text.length) node.append(text.slice(start))
}

function jsonText(text) {
  if (text.length > 64000 || /(?:^|[[:,\s])-?\d{16,}/.test(text)) return null
  try {
    const formatted = JSON.stringify(JSON.parse(text), null, 2)
    if (formatted.length <= 512 * 1024) return formatted
  } catch {
    /* incomplete or invalid JSON stays verbatim */
  }
  return null
}

function snippet(language, source, formatted) {
  const section = el('div', '', 'snippet')
  const bar = el('div', '', 'row')
  const pre = el('pre')
  if (['diff', 'patch'].includes(language) && source.length < 32000) {
    for (const line of source.split(/(?<=\n)/)) {
      if (line.startsWith('+') || line.startsWith('-'))
        pre.append(el('span', line, line[0] === '+' ? 'add' : 'del'))
      else pre.append(line)
    }
  } else pre.textContent = language === 'json' ? (formatted ?? jsonText(source) ?? source) : source
  const copy = button('Copy', async () => {
    try {
      await navigator.clipboard.writeText(source)
      copy.textContent = 'Copied'
    } catch {
      const range = document.createRange()
      range.selectNodeContents(pre)
      const selection = getSelection()
      selection.removeAllRanges()
      selection.addRange(range)
      copy.textContent = 'Selected'
    }
    setTimeout(() => {
      copy.textContent = 'Copy'
    }, 1800)
  })
  copy.setAttribute('aria-label', 'Copy code')
  bar.append(el('span', language || 'Code'), copy)
  section.append(bar, pre)
  return section
}

export function message(role, text, turn) {
  const node = el('div', '', 'message')
  node.dataset.role = role === 'You' || role === 'Steering' ? 'user' : 'assistant'
  node.append(el('span', role + (turn ? ' · ' + turn : ''), 'micro'))
  if (node.dataset.role === 'user') {
    node.append(text)
    return node
  }
  const standalone = /^\s*[\[{]/.test(text) && jsonText(text)
  if (standalone) {
    node.append(snippet('json', text, standalone))
    return node
  }
  const code = /```([a-z0-9_+#.-]*)[ \t]*\n([\s\S]*?)```/gi
  let offset = 0,
    count = 0
  for (const match of text.matchAll(code)) {
    if (++count > 64) break
    prose(node, text.slice(offset, match.index))
    node.append(snippet(match[1].toLowerCase(), match[2]))
    offset = match.index + match[0].length
  }
  prose(node, text.slice(offset))
  return node
}
