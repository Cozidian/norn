import { $, el, button, request, pretty } from './ui.js'

const modal = $('#modal'),
  body = $('#modalBody'),
  actions = $('#actions'),
  error = $('#modalNotice')
const close = () => modal.close()
$('.close').onclick = close
let version = 0
let reviewing = null
export function checkReview(id) {
  if (modal.open && reviewing && id !== reviewing) {
    version++
    reviewing = null
    actions.replaceChildren()
    error.textContent = 'This request is no longer pending. Close to see the current session.'
  }
}
export function dismiss() {
  version++
  if (modal.open) close()
}
modal.addEventListener('close', () => {
  version++
  reviewing = null
  body.onchange = null
  body.replaceChildren()
  actions.replaceChildren()
})
function show(row, title) {
  const key = ++version
  $('#modalLabel').textContent = row.label
  $('#modalTitle').textContent = title
  body.replaceChildren()
  actions.replaceChildren()
  error.textContent = ''
  modal.showModal()
  return key
}

export function help(access) {
  const demo = access === 'demo'
  const label = { demo: 'Offline demo', control: 'Live control', observe: 'Read only' }[access]
  show({ label }, 'Exploring Yggdrasil')
  const hint = demo
    ? 'These four sessions run on a scripted model. Files live in a temporary folder. Try reviewing the lighthouse edit in Map study.'
    : access === 'control'
      ? 'This link controls live sessions. Prompts use your configured provider and approved tools can act as your user. Each decision applies once.'
      : 'This view shows live activity and names. Use the terminal for messages and decisions. Open /tree control from the terminal if you want to act here.'
  body.append(el('p', hint))
  function topic(title, text) {
    const section = el('section')
    section.append(el('strong', title), el('small', text))
    body.append(section)
  }
  topic(
    'Lanterns',
    'Select a lantern or use ← and → to switch sessions. A line connects a conversation to its parent. An amber diamond needs your attention.',
  )
  topic(
    'Realms',
    'List groups sessions by workspace. Branches share files. A fork gets its own copy.',
  )
  topic(
    'Saga',
    'Check the queue or replay recent activity. Replay never runs a tool or pauses live work.',
  )
  if (demo)
    topic(
      'Try it in Field notes',
      'When the session is ready, send “Send a raven” to dispatch a scout or “Save a note” to review a new file.',
    )
  else
    topic(
      'Private link',
      'Keep this link private. Use /tree stop in the terminal or stop the viewer process to revoke access.',
    )
  actions.append(button('Got it', close, 'primary'))
}
function controls(key, secondary, primary, action) {
  const send = async (op) => {
    if (key !== version) return
    buttons.forEach((b) => (b.disabled = true))
    error.textContent = ''
    try {
      await action(op)
      if (version === key) close()
    } catch (e) {
      if (version !== key) return
      error.textContent = pretty(e.message)
      if (!['stale_request', 'not_found'].includes(e.message))
        buttons.forEach((b) => (b.disabled = false))
    }
  }
  const buttons = [
    button(secondary, () => send(false), 'secondary'),
    button(primary, () => send(true), 'primary'),
  ]
  actions.replaceChildren(...buttons)
}

const scopes = {
  host: 'Runs as your user. This command can reach files outside the workspace.',
  container: 'Runs in the session container.',
  disposable_copy: 'Runs in a temporary workspace copy.',
  isolated_query: 'Runs a query in isolation.',
  output_directory: 'Creates a folder outside the workspace.',
  local_preview: 'Page content may be sent to the model.',
  file_export: 'Copies a workspace file to the specified destination.',
  native: 'Checks local files or system information without starting a shell.',
  native_and_read_only_git: 'Reads local information and Git status.',
}
const visible = (text) =>
  text.replace(
    /[\p{Cf}\x00-\x08\x0b-\x1f\x7f-\x9f]/gu,
    (c) => '\\u{' + c.codePointAt(0).toString(16) + '}',
  )
export async function review(row, ticket, act) {
  const key = show(row, 'Review request')
  reviewing = ticket.id
  body.append(el('p', 'Checking the current request…'))
  try {
    const data = await request('review', { id: row.id, request: ticket.id })
    if (version !== key) return
    const args = data.arguments
    const replace = ['apply_patch', 'replace_text', 'create_file'].includes(data.name)
    const title = visible(data.name).replaceAll('_', ' ')
    $('#modalTitle').textContent = title.charAt(0).toUpperCase() + title.slice(1)
    body.replaceChildren()
    if (scopes[data.scope]) body.append(el('p', scopes[data.scope], 'warn'))
    if (replace && typeof args.path === 'string') body.append(el('strong', visible(args.path)))
    if (replace && !data.preview)
      body.append(el('p', 'No diff available. Review the exact arguments below.', 'warn'))
    if (data.preview) {
      const pre = el('pre')
      for (const line of data.preview.split('\n')) {
        const name = line.startsWith('+') ? 'add' : line.startsWith('-') ? 'del' : ''
        pre.append(el('span', visible(line) + '\n', name))
      }
      body.append(pre)
    }
    const command = typeof args.command === 'string' && args.command
    if (command) body.append(el('pre', visible(command)))
    const raw = el('pre', visible(JSON.stringify(args, null, 2)))
    if (data.preview || (command && Object.keys(args).length === 1)) {
      const details = el('details')
      details.append(el('summary', 'Exact arguments'), raw)
      body.append(details)
    } else body.append(raw)
    body.append(el('p', 'Your decision applies only to this request.'))
    controls(key, 'Deny', 'Allow once', (allow) =>
      act(
        allow ? 'allow' : 'deny',
        { request: data.id },
        allow ? 'Allowed once.' : 'Request denied.',
      ),
    )
  } catch (e) {
    if (version === key) body.replaceChildren(el('p', pretty(e.message), 'warn'))
  }
}

export function branch(row, act) {
  const key = show(row, 'New conversation')
  const field = el('label', 'Name')
  const name = el('input')
  name.type = 'text'
  name.maxLength = 80
  name.placeholder = 'e.g. Second draft'
  field.append(name)
  body.append(field)
  function option(value, label, description) {
    const item = el('label'),
      radio = el('input')
    radio.type = 'radio'
    radio.name = 'kind'
    radio.value = value
    item.append(radio, label, el('small', description))
    body.append(item)
    return radio
  }
  const original = option(
    'branch',
    'Branch',
    row.workspace
      ? 'Share the current files and tool permissions.'
      : 'Keep the current permissions.',
  )
  original.checked = true
  const fork =
    row.workspace &&
    option(
      'fork',
      'Fork workspace',
      'Copy files to a new temporary directory. Host commands and project skills stay behind. The copy can take a while.',
    )
  const turn = el('input'),
    label = el('label', 'Copy through turn')
  turn.type = 'number'
  turn.step = 1
  turn.min = '0'
  turn.max = row.turns
  turn.value = row.turns
  label.append(turn, el('small', 'Enter 0 to start without the dialogue.'))
  label.hidden = !row.turns
  body.append(label)
  body.append(el('p', 'Forks include all completed turns. Neither option sends a prompt.'))
  body.onchange = () => {
    label.hidden = !row.turns || !!fork?.checked
  }
  controls(key, 'Cancel', 'Create', async (ok) => {
    if (!ok) return
    const args = { name: name.value.trim() || null }
    if (!fork?.checked && row.turns) {
      if (!turn.checkValidity() || turn.value === '')
        throw new Error('Choose a completed turn from 0 to ' + row.turns + '.')
      args.turn = Number(turn.value)
    }
    await act(fork?.checked ? 'fork' : 'branch', args)
  })
  name.focus()
}

export async function notes(row) {
  const key = show(row, 'Well of Urd')
  body.append(el('p', 'Reading memory…'))
  try {
    const data = await request('notes', { id: row.id })
    if (version !== key) return
    body.replaceChildren()
    for (const note of data) {
      body.append(el('strong', note.scope + ' · ' + note.key), el('pre', note.text))
    }
    if (!data.length) body.append(el('p', 'No saved notes.'))
  } catch (e) {
    if (key === version) body.replaceChildren(el('p', pretty(e.message), 'warn'))
  }
}
