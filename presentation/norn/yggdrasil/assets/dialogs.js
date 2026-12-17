import { $, el, button, request, pretty } from './ui.js'

const modal = $('#modal'),
  body = $('#modalBody'),
  actions = $('#actions'),
  error = $('#modalNotice')
export const close = () => modal.close()
$('.close').onclick = close
let version = 0
let reviewing = null
let refreshDirectory = null
export function directoryChanged(rows) {
  if (modal.open) refreshDirectory?.(rows)
}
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
  if (modal.open) return
  version++
  reviewing = null
  refreshDirectory = null
  body.onchange = null
  body.replaceChildren()
  actions.replaceChildren()
})
function show(row, title) {
  const key = ++version
  reviewing = null
  refreshDirectory = null
  body.onchange = null
  body.onkeydown = null
  modal.scrollTop = 0
  $('#modalLabel').textContent = row.label
  $('#modalTitle').textContent = title
  body.replaceChildren()
  actions.replaceChildren()
  error.textContent = ''
  if (!modal.open) modal.showModal()
  return key
}

export function help(access) {
  const demo = access === 'demo'
  const label = demo ? 'Offline demo' : 'Your sessions'
  show({ label }, 'Exploring Yggdrasil')
  const hint = demo
    ? 'These four sessions run on a scripted model. Files live in a temporary folder. Try reviewing the lighthouse edit in Map study.'
    : 'The terminal and this browser share the same sessions. Your chosen provider receives messages. Approved commands can run as your user.'
  body.append(el('p', hint))
  function topic(title, text) {
    const section = el('section')
    section.append(el('strong', title), el('small', text))
    body.append(section)
  }
  if (!demo) {
    topic(
      'Continue anywhere',
      'Use Sessions or Ctrl S here and in the TUI. You can switch workspaces without leaving either window. Closing this tab leaves your work running.',
    )
    topic(
      'Shortcuts',
      'Ctrl K opens Actions. Type / in an empty message, $ for a skill or @ for a file. Enter sends, Shift Enter inserts a line. Ctrl P picks a model, Ctrl R opens prompt history and Ctrl O toggles live tool details. Expand the conversation beside Actions and press Esc to return.',
    )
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
      'Use the private browser link only on this device. Run /tree stop in the terminal or end the browser server to revoke access.',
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
export const visible = (text) =>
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
    if (data.reason) body.append(el('small', 'Review reason · ' + pretty(data.reason)))
    const scope = selectBox([
      ['allow', 'Only this request'],
      ['always', 'This exact request for the rest of this session'],
    ])
    scope.id = 'scope'
    if (data.grant) scope.add(new Option('This folder for the rest of this session', 'grant'))
    const explanation = el('small')
    const option = field('Allow for', scope, explanation)
    body.append(option)
    controls(key, 'Deny', 'Allow once', (allow) =>
      act(
        allow ? scope.value : 'deny',
        { request: data.id },
        allow ? 'Request allowed.' : 'Request denied.',
      ),
    )
    scope.onchange = () => {
      const grant = data.grant
      $('.actions .primary').textContent = {
        allow: 'Allow once',
        always: 'Always allow',
        grant: 'Allow folder',
      }[scope.value]
      explanation.textContent =
        scope.value === 'grant'
          ? visible(
              grant.kind === 'preview'
                ? 'Preview pages in ' + grant.directory
                : 'Export files from ' + grant.source + ' to ' + grant.directory,
            )
          : scope.value === 'always'
            ? 'Norn will remember the exact arguments. Clear them in Approvals.'
            : ''
    }
  } catch (e) {
    if (version === key) body.replaceChildren(el('p', pretty(e.message), 'warn'))
  }
}

export function branch(row, act, demo = false, through = row.turns) {
  const key = show(row, 'New conversation')
  const nameField = el('label', 'Name')
  const name = el('input')
  name.type = 'text'
  name.maxLength = 80
  name.placeholder = 'e.g. Second draft'
  nameField.append(name)
  body.append(nameField)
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
  turn.value = through
  label.append(turn, el('small', 'Enter 0 to start without the dialogue.'))
  label.hidden = !row.turns
  body.append(label)
  const dest = input('Leave blank for a private temporary folder')
  const location = field('Destination folder', dest)
  location.hidden = true
  if (!demo && fork) body.append(location)
  body.append(el('p', 'Forks include all completed turns. Neither option sends a prompt.'))
  body.onchange = () => {
    label.hidden = !row.turns || !!fork?.checked
    location.hidden = !fork?.checked
  }
  controls(key, 'Cancel', 'Create', async (ok) => {
    if (!ok) return
    const args = { name: name.value.trim() || null }
    if (!fork?.checked && row.turns) {
      if (!turn.checkValidity() || turn.value === '')
        throw new Error('Choose a completed turn from 0 to ' + row.turns + '.')
      args.turn = Number(turn.value)
    }
    if (fork?.checked && !demo && dest.value.trim()) args.into = dest.value.trim()
    await act(fork?.checked ? 'fork' : 'branch', args)
  })
  name.focus()
}

// Every asynchronous view owns a generation. Closing, switching sessions or
// opening another view makes late results inert.
export function page(row, title) {
  const key = show(row, title)
  const active = () => version === key && modal.open
  function fail(e) {
    if (active()) error.textContent = pretty(e.message)
  }
  const step = async (fn) => {
    if (!active()) return
    error.textContent = ''
    try {
      await fn()
    } catch (e) {
      fail(e)
    }
  }
  function submit(label, run, back) {
    controls(key, back ? 'Back' : 'Cancel', label, async (ok) => {
      if (ok) await run()
      else if (back) back()
    })
    body.onkeydown = (event) => {
      if (
        event.key === 'Enter' &&
        event.target.matches('input[type="text"]') &&
        !event.isComposing
      ) {
        event.preventDefault()
        actions.querySelector('.primary')?.click()
      }
    }
  }
  return {
    body,
    actions,
    active,
    fail,
    step,
    submit,
    error,
    onDirectory(fn) {
      if (active()) refreshDirectory = fn
    },
  }
}

export function input(placeholder = '', value = '') {
  const node = el('input')
  node.type = 'text'
  node.placeholder = placeholder
  node.value = value
  node.autocomplete = 'off'
  return node
}
export function field(label, node, hint) {
  const wrap = el('label', label, 'field')
  wrap.append(node)
  if (hint) wrap.append(typeof hint === 'string' ? el('small', hint) : hint)
  return wrap
}
export function selectBox(items, value) {
  const select = el('select')
  for (const item of items) {
    const [key, label] = typeof item === 'string' ? [item, item] : item
    select.add(new Option(label, key))
  }
  if ([...select.options].some((o) => o.value === value)) select.value = value
  return select
}
export function confirmAction(row, title, explanation, label, run, back) {
  const win = page(row, title)
  win.body.append(el('p', explanation, 'warn'))
  win.submit(label, run, back)
  win.actions.querySelector('.secondary').focus()
}

export function diffBlock(text) {
  const pre = el('pre')
  for (const line of text.split('\n')) {
    const name = line.startsWith('+') ? 'add' : line.startsWith('-') ? 'del' : ''
    pre.append(el('span', visible(line) + '\n', name))
  }
  return pre
}

// Searchable choices keep keyboard navigation inside the dialog.
export function choices(win, placeholder, items, empty = 'No matches.') {
  const search = input(placeholder)
  search.setAttribute('aria-label', placeholder)
  const list = el('div', '', 'choices')
  win.body.append(search, list)
  let selected = 0,
    shown = []
  function highlight(next) {
    if (!shown.length) return
    shown[selected]?.classList.remove('chosen')
    selected = (next + shown.length) % shown.length
    const target = shown[selected]
    target.classList.add('chosen')
    target.scrollIntoView({ block: 'nearest' })
  }
  function draw() {
    const query = search.value.toLowerCase().trim()
    list.replaceChildren()
    shown = []
    let last = null
    const entries = items.filter((item) =>
      [item.title, item.detail, item.key, item.group, item.search]
        .join(' ')
        .toLowerCase()
        .includes(query),
    )
    for (const item of entries.slice(0, 100)) {
      if (item.group && item.group !== last) list.append(el('div', item.group, 'micro'))
      last = item.group
      const pick = button(item.title, () => win.step(item.run), 'choice')
      if (item.key) pick.dataset.key = item.key
      if (item.detail) pick.append(el('small', item.detail))
      if (item.active) pick.setAttribute('aria-current', 'true')
      list.append(pick)
      shown.push(pick)
    }
    if (entries.length > 100)
      list.append(el('small', 'Showing 100 results. Type to narrow the list.'))
    if (!shown.length) list.append(el('p', empty))
    selected = 0
    shown[0]?.classList.add('chosen')
    list.scrollTop = 0
  }
  search.oninput = draw
  search.onkeydown = (e) => {
    if (e.isComposing) return
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault()
      highlight(selected + (e.key === 'ArrowDown' ? 1 : -1))
    } else if (e.key === 'Enter') {
      e.preventDefault()
      shown[selected]?.click()
    }
  }
  draw()
  search.focus()
  return (next) => {
    if (!win.active()) return
    const focused = list.contains(document.activeElement)
    const key = (focused ? document.activeElement : shown[selected])?.dataset.key
    const scroll = list.scrollTop
    items = next
    draw()
    list.scrollTop = scroll
    const at = shown.findIndex((item) => item.dataset.key === key)
    if (at >= 0) highlight(at)
    if (focused) (shown[selected] || search).focus({ preventScroll: true })
  }
}
