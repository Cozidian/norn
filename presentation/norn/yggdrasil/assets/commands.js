import { page, choices, confirmAction, help, close } from './dialogs.js'
import {
  sessions,
  newSession,
  changeModel,
  rename,
  permissions,
  checkpoint,
  contextPicker,
  promptHistory,
} from './sessions.js'
import {
  jobs,
  startJob,
  memory,
  edits,
  approvals,
  tools,
  usage,
  doctor,
  compare,
  environments,
} from './work.js'

// Keyboard and pointer entry points share the exact same set of actions.
// Search uses the familiar TUI slash names as well as plain language.
export function commands(ctx) {
  const { row, details, demo } = ctx
  const win = page(row, 'Session actions')
  const items = []
  let group
  const aliases = {
    model: '/provider',
    permissions: '/workspace',
    branch: '/fork',
    environments: '/diff /merge',
    memory: '/remember /forget',
    context: '/usage',
    sessions: '/switch',
    help: '/?',
  }
  function add(key, title, run, detail = '') {
    items.push({ title, detail, run, key: '/' + key, group, search: aliases[key] })
  }
  group = 'Conversation'
  add('rename', 'Rename session', () => rename(ctx))
  if (!demo) {
    add(
      'model',
      'Choose provider and model',
      () => changeModel(ctx),
      'Start fresh in this workspace · Ctrl P',
    )
    add(
      'permissions',
      'Workspace and access',
      () => permissions(ctx),
      'Change folder, Chat, Read, Agent or Isolated',
    )
    add('auto', 'Approvals', () => approvals(ctx), 'Change Auto or Ask and clear saved approvals')
  }
  add(
    'history',
    'Prompt history',
    () => promptHistory(ctx),
    'Find, revise or branch from a prompt · Ctrl R',
  )
  add('branch', 'Branch or fork', () => ctx.branch(), 'Share the workspace or copy its files')
  if (!demo && row.turns)
    add(
      'handoff',
      'Hand off dialogue',
      () => changeModel(ctx, row.turns),
      'Copy messages to another model',
    )
  group = 'Work'
  if (details.active) {
    if (!details.active.tool)
      add('steer', 'Steer this turn', () => {
        if (ctx.attachments.files.length || ctx.attachments.skills.length)
          throw new Error('steer_text_only')
        close()
        ctx.steer()
      })
    add('cancel', 'Stop this turn', () =>
      confirmAction(
        row,
        'Stop this turn?',
        'Work already sent to a tool may still finish.',
        'Stop turn',
        () => ctx.act('cancel', { run: details.active.id }, 'Turn stopped.'),
        () => commands(ctx),
      ),
    )
  }
  if (!demo) {
    add('jobs', 'Background jobs', () => jobs(ctx), 'Follow output or stop a job')
    if (
      [details.grants.start_job, details.grants.start_container_job].some((grant) =>
        ['ask', 'allow', 'auto'].includes(grant),
      )
    )
      add('run', 'Request a background command', () => startJob(ctx))
  }
  if (row.workspace)
    add(
      'environments',
      'Workspaces',
      () => environments(ctx),
      'Open related sessions, compare copies or merge files',
    )
  if (row.workspace)
    add('changes', 'Review changes', () => edits(ctx), 'Inspect or undo recorded text edits')
  if (row.origin || row.relation === 'fork')
    add('diff', 'Compare with parent', () => compare(ctx), 'Review a workspace copy before merging')
  add(
    'queue',
    'Message queue',
    () => {
      close()
      ctx.pane('saga')
    },
    'Review, edit or pause follow-ups',
  )
  if (!demo && details.persistent && row.mode !== 'chat')
    add('memory', 'Memory', () => memory(ctx), 'Manage global and project notes')
  if (!demo && row.mode !== 'chat') {
    add('skills', 'Choose a skill', () => contextPicker(ctx, 'skills'), 'Use $ in a message')
    if (row.workspace)
      add('files', 'Attach files', () => contextPicker(ctx, 'files'), 'Use @ in a message')
  }
  if (ctx.attachments.files.length || ctx.attachments.skills.length)
    add('clear', 'Remove all attachments', () => {
      close()
      ctx.clear()
    })
  group = 'Inspect'
  if (ctx.activity)
    add(
      'details',
      'Toggle live tool activity',
      () => {
        close()
        ctx.toggleActivity()
      },
      'Ctrl O',
    )
  if (ctx.earlier)
    add('earlier', 'Load earlier messages', () => {
      close()
      ctx.loadEarlier()
    })
  add('tools', 'Session tools', () => tools(ctx), 'See which actions are available')
  add('decisions', 'Recent decisions', () => tools(ctx, true), 'Review permission checks')
  add('context', 'Context and usage', () => usage(ctx), 'Token reports, costs and limits')
  if (!demo)
    add('doctor', 'Runtime check', () => doctor(ctx), 'Check configuration and programs offline')
  group = 'Sessions'
  add('new', 'New session', () => newSession(ctx))
  add('sessions', 'Switch sessions', () => sessions(ctx), 'All workspaces · Ctrl S')
  if (!ctx.private) add('resume', 'Resume a saved chat', () => sessions(ctx, true))
  if (!demo)
    add('save', 'Save a checkpoint', () => checkpoint(ctx), 'Write a private copy on this computer')
  if (!ctx.private)
    add('archive', 'Archive session', () => {
      if (ctx.hasDraft()) throw new Error('Clear your draft before archiving this conversation.')
      confirmAction(
        row,
        'Archive this session?',
        'Close this conversation for all clients. History is saved. Permissions, live undo records and links back to the parent are released.',
        'Archive',
        () => ctx.act('archive'),
        () => commands(ctx),
      )
    })
  add('help', 'Help and shortcuts', () => help(demo ? 'demo' : 'control'))
  choices(win, 'Search actions or type a TUI command', items)
}
