import { el, button, request, many, pretty } from './ui.js'
import {
  page,
  close,
  choices,
  input,
  field,
  selectBox,
  visible,
  confirmAction,
  diffBlock,
} from './dialogs.js'

function inspect(ctx, label, op, render, args = {}) {
  const win = page(ctx.row, label)
  win.body.append(el('p', 'Loading…'))
  win.step(async () => {
    const data = await request(op, { id: ctx.row.id, ...args })
    if (!win.active()) return
    win.body.replaceChildren()
    render(win, data)
  })
}

const can = (ctx, key) => ['auto', 'allow', 'ask'].includes(ctx.details.grants[key])
const back = (win, label, action) => win.actions.append(button(label, action, 'secondary'))
const add = (win, label, action) => win.actions.append(button(label, action, 'primary'))
const readable = (s) => String(s).replaceAll('_', ' ')
const running = (job) => ['running', 'stopping'].includes(job.status)

export function jobs(ctx) {
  inspect(ctx, 'Background jobs', 'jobs', (win, items) => {
    if (items.length)
      choices(
        win,
        'Find a command',
        items.map((job) => ({
          title: visible(job.command),
          detail: [job.status, job.backend, job.exit_code == null ? '' : 'exit ' + job.exit_code]
            .filter(Boolean)
            .join(' · '),
          key: job.id,
          run: () => follow(ctx, job),
        })),
      )
    else win.body.append(el('p', 'There are no background jobs in this conversation.'))
    if (can(ctx, 'start_job') || can(ctx, 'start_container_job'))
      add(win, 'New job', () => startJob(ctx))
    else win.body.append(el('small', 'Use Agent or Isolated access to start a job.'))
  })
}

export function startJob(ctx) {
  const win = page(ctx.row, 'Request a background job')
  const cmd = el('textarea')
  cmd.rows = 4
  cmd.placeholder = 'Command to run'
  cmd.id = 'jobCommand'
  cmd.spellcheck = false
  const host = can(ctx, 'start_job')
  win.body.append(
    el(
      'p',
      host
        ? 'Bash runs as you and can access files outside this workspace.'
        : 'This command runs in the session container.',
      'warn',
    ),
    field('Command', cmd, ctx.details.workspace),
    el('p', 'You can review this request here or in the terminal before it runs.'),
  )
  win.submit(
    'Request review',
    () => {
      if (!cmd.value.trim()) throw new Error('Enter a command.')
      return ctx.act('start_job', { command: cmd.value }, 'Job awaiting approval.')
    },
    () => jobs(ctx),
  )
  cmd.focus()
}

function follow(ctx, entry) {
  const win = page(ctx.row, 'Job output')
  const status = el('p'),
    output = el('pre', '', 'jobOutput')
  win.body.append(el('strong', visible(entry.command)), status, output)
  back(win, 'All jobs', () => jobs(ctx))
  const stop = button(
    'Stop job',
    () =>
      confirmAction(
        ctx.row,
        'Stop this job?',
        visible(entry.command),
        'Stop job',
        () => ctx.act('stop_job', { job: entry.id }, 'Stop requested.'),
        () => follow(ctx, entry),
      ),
    'secondary warn',
  )
  stop.hidden = true
  win.actions.append(stop)
  const poll = async () => {
    if (!win.active()) return
    try {
      const job = await request('job', { id: ctx.row.id, job: entry.id })
      if (!win.active()) return
      const atEnd = output.scrollTop + output.clientHeight >= output.scrollHeight - 24
      output.textContent = visible(job.output || 'Waiting for output…')
      if (atEnd) output.scrollTop = output.scrollHeight
      status.textContent = [
        job.status,
        job.backend,
        job.exit_code == null ? '' : 'exit ' + job.exit_code,
        job.clipped ? 'Showing recent output' : '',
      ]
        .filter(Boolean)
        .join(' · ')
      stop.hidden = job.status !== 'running'
      if (!running(job)) return
    } catch (e) {
      if (e.message !== 'job_finishing') {
        win.fail(e)
        return
      }
    }
    setTimeout(poll, 800)
  }
  poll()
}

export function edits(ctx) {
  inspect(ctx, 'Session changes', 'edits', (win, list) => {
    if (!list.length) win.body.append(el('p', 'No recorded text edits are available for review.'))
    else
      choices(
        win,
        'Find an edited file',
        list.map((edit) => ({
          key: edit.id,
          title: visible(edit.path),
          detail: (edit.created ? 'Created' : 'Updated') + ' · ' + readable(edit.tool),
          run: () => editDetail(ctx, edit.id),
        })),
      )
    if (ctx.row.origin || ctx.row.relation === 'fork')
      back(win, 'Compare with parent', () => compare(ctx))
  })
}

function editDetail(ctx, key) {
  inspect(
    ctx,
    'Review change',
    'edit',
    (win, edit) => {
      win.body.append(el('strong', visible(edit.path)), diffBlock(edit.preview))
      back(win, 'All changes', () => edits(ctx))
      if (edit.writable)
        add(win, 'Undo…', () =>
          confirmAction(
            ctx.row,
            edit.created ? 'Remove the created file?' : 'Restore the previous text?',
            visible(edit.path) + ' · Norn checks that the file still matches this edit.',
            'Undo change',
            () => ctx.act('undo', { edit: key }, 'Change undone.'),
            () => editDetail(ctx, key),
          ),
        )
    },
    { edit: key },
  )
}

export function environments(ctx) {
  const win = page(ctx.row, 'Workspaces')
  function draw(rows) {
    const here = ctx.row
    const peer = (s) => s.workspace && s.workspace === here.workspace && s.id !== here.id
    const parent = here.origin || (here.relation === 'fork' && here.parent)
    const groups = [
      ['Parent workspace', rows.filter((s) => s.id === parent)],
      [
        'Workspace copies',
        rows.filter((s) => s.origin === here.id || (s.relation === 'fork' && s.parent === here.id)),
      ],
      ['Sharing these files', rows.filter(peer)],
    ]
    win.body.replaceChildren()
    for (const [label, entries] of groups) {
      if (!entries.length) continue
      win.body.append(el('p', label, 'micro'))
      for (const s of entries) {
        const section = el('section')
        section.append(
          el('strong', s.label),
          el('small', [s.state, s.backend, s.root || s.realm].join(' · ')),
        )
        section.append(
          button(
            'Open session',
            () => {
              close()
              ctx.pick(s.id)
            },
            'link',
          ),
        )
        if (!peer(s)) {
          const copy = s.id === parent ? undefined : s
          section.append(button('Compare files', () => compare(ctx, copy), 'link'))
        }
        win.body.append(section)
      }
    }
    if (!win.body.childElementCount)
      win.body.append(el('p', 'There are no other live sessions connected to this workspace.'))
  }
  draw(ctx.rows)
  win.onDirectory(draw)
  if (!ctx.details.active) add(win, 'Branch or fork', () => ctx.branch())
}

export function compare(ctx, copy) {
  const relation = copy ? { child: copy.id } : {}
  inspect(
    ctx,
    copy ? 'Changes in ' + copy.label : 'Compare with parent',
    'diff',
    (win, list) => {
      if (!list.length) win.body.append(el('p', 'No changed files in this copy.'))
      for (const item of list) {
        const section = el('section')
        section.append(
          el('strong', visible(item.path)),
          el('small', item.state),
          diffBlock(item.preview),
        )
        if (!ctx.demo && ['created', 'modified'].includes(item.state)) {
          section.append(
            button(
              'Merge this file…',
              () =>
                confirmAction(
                  ctx.row,
                  'Merge into the parent?',
                  visible(item.path) +
                    ' · This copies the current file from this workspace to the parent. A conflict blocks the import.',
                  'Merge file',
                  () => ctx.act('merge', { ...relation, path: item.path }, 'File merged.'),
                  () => compare(ctx, copy),
                ),
              'link',
            ),
          )
        }
        win.body.append(section)
      }
      if (copy) back(win, 'Workspaces', () => environments(ctx))
    },
    relation,
  )
}

export function memory(ctx) {
  const { details } = ctx
  if (!details.memory_enabled) {
    confirmAction(
      ctx.row,
      'Enable memory?',
      'Norn can recall global and project notes in future prompts. Your provider may receive these notes.',
      'Enable memory',
      () => ctx.act('memory', { enabled: true }, 'Memory enabled.'),
    )
    return
  }
  const win = page(ctx.row, 'Memory · Well of Urd')
  back(win, 'Disable memory', () =>
    confirmAction(
      ctx.row,
      'Disable memory?',
      'Saved notes stay on this computer. This session will stop recalling them.',
      'Disable',
      () => ctx.act('memory', { enabled: false }, 'Memory disabled.'),
      () => memory(ctx),
    ),
  )
  if (!details.memory) {
    win.body.append(el('p', 'Your session policy does not allow reading memory.'))
    return
  }
  win.step(async () => {
    const data = await request('notes', { id: ctx.row.id })
    if (!win.active()) return
    if (!data.length) win.body.append(el('p', 'No notes for this workspace or user yet.'))
    for (const item of data) {
      const section = el('section')
      section.append(
        el('strong', item.key),
        el('small', item.scope === 'global' ? 'All workspaces' : details.workspace),
        el('p', item.text),
      )
      if (can(ctx, 'memory_write'))
        section.append(button('Edit', () => note(ctx, item, data), 'link'))
      if (can(ctx, 'memory_forget'))
        section.append(
          button(
            'Forget…',
            () =>
              confirmAction(
                ctx.row,
                'Forget this note?',
                item.scope + ' · ' + item.key + ' will be removed for all sessions using it.',
                'Forget note',
                () => ctx.act('forget', { scope: item.scope, key: item.key }, 'Note removed.'),
                () => memory(ctx),
              ),
            'link',
          ),
        )
      win.body.append(section)
    }
    if (can(ctx, 'memory_write')) add(win, 'New note', () => note(ctx, null, data))
  })
}
function note(ctx, item, all) {
  const win = page(ctx.row, item ? 'Edit note' : 'New note')
  const scope = selectBox(
    ctx.details.workspace
      ? [
          ['project', 'This project'],
          ['global', 'All workspaces'],
        ]
      : [['global', 'All workspaces']],
    item?.scope,
  )
  const key = input('e.g. writing-style', item?.key)
  key.maxLength = 64
  if (item) {
    scope.disabled = true
    key.readOnly = true
  }
  const text = el('textarea')
  text.value = item?.text || ''
  text.rows = 5
  win.body.append(
    field('Remember in', scope),
    field('Name', key),
    field('Note', text, 'Up to 2,048 bytes. Keep secrets out of memory.'),
  )
  win.submit(
    'Save note',
    () => {
      const name = key.value.trim()
      if (!item && all.some((n) => n.scope === scope.value && n.key === name))
        throw new Error('That note exists. Choose Edit to change it.')
      if (!text.value.trim() || new TextEncoder().encode(text.value).length > 2048)
        throw new Error('Enter a note of up to 2,048 bytes.')
      return ctx.act('remember', { key: name, scope: scope.value, text: text.value }, 'Note saved.')
    },
    () => memory(ctx),
  )
}

export function approvals(ctx) {
  inspect(ctx, 'Approvals', 'tools', (win, tools) => {
    const mode = selectBox(
      [
        ['auto', 'Auto'],
        ['ask', 'Ask every time'],
      ],
      tools.auto ? 'auto' : 'ask',
    )
    win.body.append(
      field(
        'Review mode',
        mode,
        'Auto permits routine actions and can use your model for bounded reviews. Changing mode clears saved approvals.',
      ),
    )
    for (const [name, n] of Object.entries(tools.remembered))
      win.body.append(el('p', name + ' · ' + many(n, 'saved approval')))
    for (const grant of tools.folder_grants)
      win.body.append(
        el(
          'small',
          visible([grant.kind, grant.source, grant.directory].filter(Boolean).join(' · ')),
        ),
      )
    if (Object.keys(tools.remembered).length)
      back(win, 'Clear approvals', () =>
        win.step(async () => {
          await ctx.act('approvals', { mode: 'reset' }, 'Saved approvals cleared.')
          if (win.active()) approvals(ctx)
        }),
      )
    const apply = button(
      'Apply',
      () =>
        win.step(async () => {
          if (mode.value !== (tools.auto ? 'auto' : 'ask'))
            await ctx.act('approvals', { mode: mode.value }, 'Approval mode updated.')
          if (win.active()) approvals(ctx)
        }),
      'primary',
    )
    apply.disabled = true
    mode.onchange = () => {
      apply.disabled = mode.value === (tools.auto ? 'auto' : 'ask')
    }
    win.actions.append(apply)
  })
}

function pair(win, key, value) {
  if (value == null) return
  const line = el('div', '', 'metric')
  line.append(el('span', key), el('span', String(value)))
  win.body.append(line)
}
function raw(win, title, data) {
  const details = el('details', '', 'more')
  details.append(el('summary', title), el('pre', visible(JSON.stringify(data, null, 2))))
  win.body.append(details)
}
export function tools(ctx, decisions = false) {
  inspect(ctx, decisions ? 'Permission decisions' : 'Session tools', 'tools', (win, data) => {
    if (data.reviewer)
      pair(
        win,
        'Review model',
        [data.reviewer.provider, data.reviewer.model, data.reviewer.mode].join(' · '),
      )
    if (decisions) {
      if (!data.decisions.length) win.body.append(el('p', 'No decisions yet.'))
      for (const d of data.decisions) {
        const line = el('section')
        line.append(
          el('strong', d.name + ' · ' + d.action),
          el(
            'small',
            [d.source, d.scope, d.reason, d.recommendation && 'reviewer ' + d.recommendation]
              .filter(Boolean)
              .map(readable)
              .join(' · '),
          ),
        )
        win.body.append(line)
      }
    } else {
      const permissions = Object.entries(data.permissions)
      if (!permissions.length) win.body.append(el('p', 'This session has no tools enabled.'))
      for (const [name, rule] of permissions.sort()) pair(win, name, rule)
    }
    back(win, decisions ? 'Tools' : 'Recent decisions', () => tools(ctx, !decisions))
    if (!ctx.demo) back(win, 'Approvals', () => approvals(ctx))
  })
}
export function usage(ctx) {
  inspect(ctx, 'Context and usage', 'context', (win, data) => {
    const { usage, context, limits } = data
    pair(win, 'Model', [data.selection.provider, data.selection.model].join(' / '))
    if (context) {
      pair(
        win,
        'Last model input',
        context.bytes.toLocaleString() + ' / ' + context.limit.toLocaleString() + ' bytes',
      )
      pair(win, 'Messages omitted', context.omitted)
      pair(win, 'Clipped results', context.clipped)
    }
    if (!usage.reports) win.body.append(el('p', 'No provider usage reports yet.'))
    for (const [key, n] of Object.entries(usage.totals)) {
      if (n == null) continue
      const value = key === 'cost_usd' ? '$' + n.toFixed(4) : n.toLocaleString()
      pair(win, readable(key), value + (usage.coverage[key] < usage.reports ? ' (partial)' : ''))
    }
    raw(win, 'Session limits', limits)
    if (usage.limits?.length || Object.keys(usage.limits || {}).length)
      raw(win, 'Provider limits', usage.limits)
  })
}
export function doctor(ctx) {
  inspect(ctx, 'Runtime check', 'doctor', (win, data) => {
    pair(win, 'Norn', data.norn)
    pair(win, 'Elixir / OTP', data.elixir + ' / ' + data.otp)
    pair(win, 'Configuration', data.config)
    pair(win, 'Container engine', data.container_engine)
    if (data.session?.container) pair(win, 'Worker', data.session.container)
    for (const [name, ok] of Object.entries(data.programs))
      pair(win, name, ok ? 'Available' : 'Missing')
    raw(win, 'Storage and session details', { storage: data.storage, session: data.session })
  })
}
