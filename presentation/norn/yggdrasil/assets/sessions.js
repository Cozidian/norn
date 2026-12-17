import { el, button, request, pretty, many } from './ui.js'
import { page, close, field, input, selectBox, choices, visible } from './dialogs.js'

const norn = { label: 'Norn' }

function liveChoices(ctx, rows) {
  const live = rows.slice().sort((a, b) => {
    if (a.root !== b.root) return (a.root || '').localeCompare(b.root || '')
    return b.updated_at - a.updated_at
  })
  return live.map((row) => ({
    title: row.label,
    group: row.root || row.realm,
    key: row.id,
    active: row.id === ctx.row?.id,
    detail: [row.state, row.model, many(row.turns, 'turn'), row.id].filter(Boolean).join(' · '),
    run: () => {
      close()
      ctx.pick(row.id)
    },
  }))
}
export function sessions(ctx, saved = false) {
  const win = page(norn, saved ? 'Resume a conversation' : 'Switch sessions')
  if (!saved) {
    const update = choices(
      win,
      'Find by workspace, title or ID',
      liveChoices(ctx, ctx.rows),
      'No live conversations found.',
    )
    win.onDirectory((rows) => update(liveChoices(ctx, rows)))
    if (!ctx.private)
      win.actions.append(button('Saved conversations', () => sessions(ctx, true), 'link'))
    win.actions.append(button('New session', () => newSession(ctx), 'primary'))
    return
  }
  win.body.append(el('p', 'Looking for saved conversations…'))
  win.step(async () => {
    const earlier = await request('saved')
    if (!win.active()) return
    win.body.replaceChildren(
      el(
        'p',
        'Earlier chats reopen without workspace access. A local history entry opens as a new copy.',
      ),
    )
    const savedItems = earlier.map((s) => ({
      title: s.name || s.title || 'Untitled',
      key: s.id,
      detail: [
        s.source === 'history' ? 'Local history' : s.status,
        s.model,
        many(s.turns, 'turn'),
        s.updated_at && new Date(s.updated_at).toLocaleDateString(),
        s.id,
      ]
        .filter(Boolean)
        .join(' · '),
      run: () => ctx.act('resume', { target: s.id }, 'Conversation resumed.'),
    }))
    choices(win, 'Search earlier conversations', savedItems, 'No saved conversations found.')
  })
  win.actions.append(button('Live sessions', () => sessions(ctx), 'secondary'))
}

// Model discovery happens on demand. When a provider is offline, a known
// model ID is still usable. Ignore late catalogues after switching providers.
function modelPicker(win, prefs, row) {
  const names = prefs.providers
    .slice()
    .sort((a, b) => Number(b === 'codex') - Number(a === 'codex'))
  const preferred = names.includes(row?.provider) ? row.provider : prefs.provider
  const provider = selectBox(names, preferred)
  provider.id = 'provider'
  const model = input('Model ID')
  model.id = 'modelId'
  const catalogue = selectBox([])
  catalogue.id = 'catalogue'
  const manual = button('Enter model ID', () => manualMode(true), 'link')
  const status = el('small')
  let revision = 0
  const group = el('div', '', 'pair')
  const wrap = field('Model', catalogue)
  wrap.append(model)
  group.append(field('Provider', provider), wrap)
  const bar = el('div', '', 'modelHelp')
  bar.append(status, manual)
  win.body.append(group, bar)

  function manualMode(on) {
    catalogue.hidden = on
    model.hidden = !on
    manual.textContent = on ? 'Choose from list' : 'Enter model ID'
    manual.hidden = on && !catalogue.options.length
    manual.onclick = () => {
      manualMode(!on)
      ;(on ? catalogue : model).focus()
    }
  }
  function load() {
    const ticket = ++revision
    const chosen = provider.value
    model.value =
      (row?.provider === chosen && row.model) || (prefs.provider === chosen && prefs.model) || ''
    catalogue.replaceChildren()
    catalogue.add(new Option('Loading models…', ''))
    catalogue.disabled = true
    status.textContent = ''
    manualMode(false)
    request('models', { provider: chosen })
      .then((ids) => {
        if (!win.active() || ticket !== revision) return
        if (!ids.length) throw new Error('No models listed.')
        catalogue.replaceChildren(...ids.map((id) => new Option(id, id)))
        catalogue.disabled = false
        if (ids.includes(model.value)) catalogue.value = model.value
        if (!model.hidden) manualMode(true)
      })
      .catch((error) => {
        if (!win.active() || ticket !== revision) return
        catalogue.replaceChildren()
        status.textContent =
          pretty(error.message) + ' Enter a known model ID or choose another provider.'
        manualMode(true)
      })
  }
  provider.onchange = load
  load()
  return () => {
    const id = model.hidden ? catalogue.value : model.value.trim()
    if (!id) throw new Error('missing_model')
    return { provider: provider.value, model: id }
  }
}

function accessPicker(win, ctx, prefs, edit = false) {
  const row = ctx.row
  const activePath = row?.root || ctx.details?.workspace
  const selected = (edit ? row.mode : prefs.mode || row?.mode) || 'agent'
  const mode = selectBox(
    [
      ['agent', 'Agent'],
      ['read', 'Read files'],
      ['isolated', 'Isolated'],
      ['chat', 'Chat only'],
    ],
    selected,
  )
  mode.id = 'permissionMode'
  const engine = selectBox(
    [
      ['docker', 'Docker'],
      ['podman', 'Podman'],
    ],
    row?.backend && row.backend !== 'local' ? row.backend : prefs.container_engine,
  )
  engine.id = 'engine'
  const path = input('Absolute path or ~/…', activePath || prefs.workspace)
  path.id = 'workspace'
  const paths = el('datalist')
  paths.id = 'knownFolders'
  path.setAttribute('list', paths.id)
  const known = new Set([prefs.workspace, ...ctx.rows.map((row) => row.root)])
  for (const dir of known) if (dir) paths.append(new Option(dir, dir))
  const folder = field('Workspace on this computer', path)
  folder.append(paths)
  const create = el('input')
  create.id = 'createFolder'
  create.type = 'checkbox'
  const createLabel = el('label', 'Create the last folder if missing')
  createLabel.prepend(create)
  const group = el('div', '', 'pair')
  const runtime = field('Container', engine)
  const access = field('Access', mode)
  const note = el('small', '', 'explanation')
  group.append(access, runtime)
  let auto
  if (!edit) {
    auto = selectBox(
      [
        ['auto', 'Auto'],
        ['ask', 'Ask every time'],
      ],
      (row?.auto ?? prefs.auto) ? 'auto' : 'ask',
    )
    auto.id = 'approvalMode'
    group.append(field('Approvals', auto))
  }
  win.body.append(group, folder, createLabel, note)
  function update() {
    runtime.hidden = mode.value !== 'isolated'
    folder.hidden = mode.value === 'chat'
    createLabel.hidden = edit || folder.hidden || !path.value.trim() || known.has(path.value.trim())
    if (createLabel.hidden) create.checked = false
    const different = edit && activePath && path.value.trim() !== activePath
    const copying = edit && activePath && !different && row.backend === 'local'
    const explanation = {
      agent:
        'Can edit workspace files and run Bash as your user. Host commands can reach outside this folder.',
      chat: 'Conversation only. Workspace tools and memory are off.',
      read: 'Can read and search this folder without editing files.',
      isolated: copying
        ? 'Makes an isolated copy in a new session. Review changes before merging.'
        : 'Commands run in a container. Files in this folder can change.',
    }[mode.value]
    note.textContent =
      explanation +
      (different && mode.value !== 'chat' ? ' Changing folders starts a new conversation.' : '') +
      (edit && !folder.hidden && !known.has(path.value.trim())
        ? ' Norn creates the last folder if missing.'
        : '') +
      (auto?.value === 'auto' && mode.value === 'agent'
        ? ' Auto may use your model to review commands.'
        : '')
  }
  mode.onchange = update
  path.oninput = () => {
    create.checked = false
    update()
  }
  if (auto) auto.onchange = update
  update()
  return () => {
    const fields = { mode: mode.value }
    if (mode.value !== 'chat') {
      if (!path.value.trim()) throw new Error('workspace_required')
      fields.workspace = path.value.trim()
      if (create.checked) fields.create_workspace = true
      if (mode.value === 'isolated') fields.container_engine = engine.value
    }
    if (auto) fields.auto = auto.value === 'auto'
    return fields
  }
}

function nameBox(value = '') {
  const name = input('Optional', value)
  name.maxLength = 80
  name.id = 'sessionName'
  return name
}

export function newSession(ctx) {
  const win = page(norn, 'New session')
  const name = nameBox()
  if (ctx.demo) {
    win.body.append(
      el('p', 'Start with the offline guide in Hearth. Files disappear when you stop the demo.'),
      field('Name', name),
    )
    win.submit('Start session', () => ctx.act('new', { name: name.value.trim() || null }))
    name.focus()
    return
  }
  win.step(async () => {
    const prefs = await request('preferences')
    if (!win.active()) return
    const model = modelPicker(win, prefs, ctx.row)
    const access = accessPicker(win, ctx, prefs)
    const extra = el('details', '', 'more')
    extra.append(el('summary', 'Name and memory'), field('Name', name))
    const memory = el('input')
    memory.type = 'checkbox'
    memory.checked = prefs.memory
    const memo = el('label', 'Use global and project memory')
    memo.prepend(memory)
    if (!ctx.private) extra.append(memo)
    win.body.append(extra)
    const mode = win.body.querySelector('#permissionMode')
    const reflect = () => {
      memo.hidden = mode.value === 'chat'
      if (memory.checked && !memo.hidden && !ctx.private) extra.open = true
    }
    mode.addEventListener('change', reflect)
    reflect()
    win.submit('Start session', async () => {
      const fields = { ...model(), ...access(), name: name.value.trim() || null }
      fields.memory = !ctx.private && fields.mode !== 'chat' && memory.checked
      await ctx.act('new', fields)
    })
  })
}

export function permissions(ctx) {
  const win = page(ctx.row, 'Workspace and access')
  win.step(async () => {
    const prefs = await request('preferences')
    if (!win.active()) return
    const access = accessPicker(win, ctx, prefs, true)
    win.submit('Apply access', () => ctx.act('permissions', access(), 'Workspace access updated.'))
  })
}

export function changeModel(ctx, turn) {
  const copying = turn !== undefined
  const win = page(ctx.row, copying ? 'Hand off the conversation' : 'Choose a model')
  win.step(async () => {
    const prefs = await request('preferences')
    if (!win.active()) return
    const model = modelPicker(win, prefs, ctx.row)
    win.body.append(
      el(
        'p',
        copying
          ? 'Copy the dialogue through turn ' +
              turn +
              ' into a chat without workspace grants. Your next message shares that dialogue with the chosen provider. It may contain private text.'
          : 'Start a fresh conversation in this workspace with the same access. The original chat stays in Sessions.',
        copying ? 'warn' : '',
      ),
    )
    win.submit(copying ? 'Copy dialogue' : 'Start session', () =>
      ctx.act(copying ? 'handoff' : 'new_session', { ...model(), turn }),
    )
  })
}

export function rename(ctx) {
  const win = page(ctx.row, 'Rename session')
  const name = nameBox(ctx.row.name || '')
  win.body.append(field('Session name', name))
  win.submit('Save name', () => ctx.act('rename', { name: name.value.trim() }, 'Session renamed.'))
  name.focus()
  name.select()
}

export function checkpoint(ctx) {
  const win = page(ctx.row, 'Save a checkpoint')
  const file = input('~/Documents/session.norn.json')
  win.body.append(
    field('New file outside the workspace', file),
    el(
      'p',
      'This private file includes conversation history, instructions and tool results. Existing files are never overwritten.',
      'warn',
    ),
  )
  win.submit('Save checkpoint', () =>
    ctx.act('checkpoint', { path: file.value.trim() }, 'Checkpoint saved.'),
  )
  file.focus()
}

export function contextPicker(ctx, kind) {
  const skill = kind === 'skills'
  const win = page(ctx.row, skill ? 'Choose a skill' : 'Attach a file')
  win.body.append(el('p', skill ? 'Finding skills…' : 'Finding workspace files…'))
  win.step(async () => {
    const data = await request(kind, { id: ctx.row.id })
    if (!win.active()) return
    const list = skill ? data.entries : data.map((name) => ({ name }))
    win.body.replaceChildren()
    const items = list.map((item) => ({
      key: item.name,
      title: visible(item.name),
      active: ctx.attachments[kind].includes(item.name),
      detail: skill
        ? (item.scope === 'project' ? 'Project · ' : '') + (item.description || '')
        : '',
      run: () => ctx.toggle(kind, item.name),
    }))
    choices(
      win,
      skill ? 'Search skills' : 'Search workspace files',
      items,
      skill ? 'No matching skills in this session.' : 'No matching files in this workspace.',
    )
    win.actions.append(
      button(
        'Done',
        () => {
          close()
          ctx.focus()
        },
        'secondary',
      ),
    )
  })
}

export function promptHistory(ctx) {
  const win = page(ctx.row, 'Prompt history')
  async function load(before) {
    const data = await request('dialogue', { id: ctx.row.id, scope: 'prompts', before })
    if (!win.active()) return
    win.body.replaceChildren()
    win.actions.replaceChildren()
    choices(
      win,
      'Search prompts',
      data.messages.reverse().map((m) => ({
        title: m.content.slice(0, 160),
        detail: 'Turn ' + m.turn,
        key: String(m.turn),
        search: m.content,
        run: () => usePrompt(ctx, m),
      })),
      'No matching prompts in this page.',
    )
    if (data.before != null)
      win.actions.append(
        button('Earlier prompts', () => win.step(() => load(data.before)), 'secondary'),
      )
  }
  win.step(() => load())
}

export function usePrompt(ctx, prompt) {
  const win = page(ctx.row, 'Turn ' + prompt.turn)
  win.body.append(el('pre', prompt.content))
  if (!prompt.clipped) {
    win.actions.append(
      button(
        'Insert in draft',
        () => {
          close()
          ctx.insert(prompt.content)
        },
        'secondary',
      ),
    )
    win.actions.append(
      button(
        'Revise',
        () =>
          win.step(async () => {
            const id = await ctx.act('branch', { turn: prompt.turn - 1 })
            if (id) ctx.insert(prompt.content, id)
          }),
        'primary',
      ),
    )
  }
  win.body.append(button('Branch here', () => ctx.branch(prompt.turn), 'link'))
  if (!ctx.demo)
    win.body.append(
      button('Hand off through this turn', () => changeModel(ctx, prompt.turn), 'link'),
    )
}
