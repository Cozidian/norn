// One production escript. The service, web client, PTY and command-line
// processes all use a throwaway home and a scripted Codex executable.
import { spawn, execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, writeFileSync, readFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { setTimeout as wait } from 'node:timers/promises'
import assert from 'node:assert/strict'

export function sharedFixture(root) {
  const exe = resolve('norn'),
    project = join(root, 'project'),
    home = join(root, 'runtime')
  const other = join(root, 'other'),
    skills = join(root, 'skills')
  const otp = execFileSync(
    'erl',
    [
      '+S',
      '2:2',
      '-noshell',
      '-eval',
      'io:put_chars(filename:join(code:root_dir(), "bin")), halt().',
    ],
    { encoding: 'utf8' },
  )
  const env = {
    PATH: [root, otp, process.env.PATH].join(':'),
    HOME: root,
    NORN_HOME: home,
    CODEX_HOME: join(root, 'account'),
    TMPDIR: root,
    XDG_DATA_HOME: join(root, 'data'),
    MISE_DATA_DIR:
      process.env.MISE_DATA_DIR ||
      join(process.env.XDG_DATA_HOME || join(process.env.HOME, '.local', 'share'), 'mise'),
    NORN_FIXTURE: resolve('test/fixtures/codex_helper.exs'),
    NORN_EXE: exe,
    ERL_FLAGS: '+S 4:4',
    TERM: 'xterm-256color',
    NO_COLOR: '1',
    LANG: 'C.UTF-8',
  }
  for (const dir of [project, other, home, join(skills, 'fixture')])
    mkdirSync(dir, { recursive: true, mode: 0o700 })
  writeFileSync(join(root, 'codex'), '#!/bin/sh\nexec elixir "$NORN_FIXTURE" smoke\n', {
    mode: 0o700,
  })
  writeFileSync(
    join(root, 'xdg-open'),
    '#!/bin/sh\ntest -f "$1" && grep -q "127.0.0.1" "$1" && echo opened > "$NORN_HOME/launched"\n',
    { mode: 0o700 },
  )
  writeFileSync(
    join(home, 'config.json'),
    JSON.stringify({ defaults: { skill_dirs: [skills], container_engine: 'docker' } }),
  )
  writeFileSync(
    join(skills, 'fixture', 'SKILL.md'),
    '---\nname: fixture\ndescription: A sample workflow\n---\nUse the fixture instructions.\n[Layout guide](layout.md)\n',
  )
  writeFileSync(join(skills, 'fixture', 'layout.md'), 'A verified layout guide.')
  writeFileSync(join(project, 'a.md'), 'Norn')
  const cli = (...args) =>
    execFileSync(exe, args, { env, cwd: other, encoding: 'utf8', timeout: 15000 }).trim()
  const json = (...args) => JSON.parse(cli(...args))
  let terminal,
    output = ''
  function launch() {
    return spawn(exe, ['yggdrasil'], { cwd: project, env, stdio: ['ignore', 'pipe', 'inherit'] })
  }
  function cleanup() {
    if (terminal?.exitCode === null) terminal.kill()
    if (existsSync(join(home, 'norn.sock'))) cli('stop')
  }
  function attach(args = '') {
    output = ''
    terminal = spawn(
      'script',
      ['-qefc', 'stty rows 32 cols 110; exec "$NORN_EXE" ' + args, '/dev/null'],
      { cwd: other, env },
    )
    terminal.stdout.setEncoding('utf8')
    terminal.stdout.on('data', (chunk) => {
      output += chunk
    })
    terminal.stderr.pipe(process.stderr)
  }
  async function expect(text) {
    for (let i = 0; i < 180; i++) {
      const at = output.indexOf(text)
      if (at !== -1) {
        output = output.slice(at + text.length)
        return
      }
      if (terminal.exitCode !== null) break
      await wait(60)
    }
    throw new Error('Missing ' + text + ' in terminal ' + JSON.stringify(output.slice(-1600)))
  }
  function type(text) {
    terminal.stdin.write(text)
  }
  async function leave() {
    type('\x04')
    await expect('\x1b[?1049l')
    for (let i = 0; i < 100 && terminal.exitCode === null; i++) await wait(40)
    assert.equal(terminal.exitCode, 0)
  }

  async function exercise({ click, js, resize, press, has, insert, until }) {
    const value = async (selector, text) => {
      await until('!!document.querySelector(' + JSON.stringify(selector) + ')')
      await js(
        '(()=>{const n=document.querySelector(' +
          JSON.stringify(selector) +
          '); n.value=' +
          JSON.stringify(text) +
          '; n.dispatchEvent(new Event("input",{bubbles:true})); n.dispatchEvent(new Event("change",{bubbles:true}))})()',
      )
    }
    const action = async (key) => {
      await click('#actionsMenu')
      await click('.choice[data-key="/' + key + '"]')
    }
    const info = (id) => json('session', 'info', id, '--recent')
    const graph = () => json('graph')
    const modalClosed = () => until("!document.querySelector('#modal').open")
    await has('#emptyTitle', 'Start a conversation')
    assert.ok(existsSync(join(home, 'launched')))
    assert.deepEqual(graph(), [])
    const pid = json('status').pid
    await click('#flat')
    await click('#create')
    await until("document.querySelector('#catalogue')?.options.length===2")
    assert.equal(await js("document.querySelector('#workspace').value"), project)
    assert.equal(await js("document.querySelector('#engine').value"), 'docker')
    await value('#catalogue', 'model-b')
    await value('#permissionMode', 'read')
    await click('#modalBody summary')
    await insert('#sessionName', 'Browser notes')
    // An unrelated first session must not dismiss a half-completed form.
    const warm = cli(
      'session',
      'new',
      '--name',
      'Arrived during setup',
      '--mode',
      'read',
      '--workspace',
      project,
      '--provider',
      'codex',
      '--model',
      'model-a',
    )
    await has('#groups', 'Arrived during setup')
    assert.equal(await js("document.querySelector('#sessionName').value"), 'Browser notes')
    await click('#actions .primary')
    await has('#title', 'Browser notes')
    cli('session', 'close', warm)
    const [browser] = graph()
    assert.equal(info(browser.id).environment.root, project)
    assert.equal(info(browser.id).mode, 'read')
    console.log(
      'Single command started the service and opened the browser with the right workspace',
    )

    // A background prompt appears while the live chooser is open.
    await click('#sessions')
    await insert('#modalBody input', 'Background note')
    await has('#modalBody', 'No live conversations')
    const bg = json(
      'submit',
      '--name',
      'Background note',
      '--provider',
      'codex',
      '--model',
      'model-b',
      '--mode',
      'read',
      '--workspace',
      project,
      'fixture layout read a.md',
    )
    await has('#modalBody', 'Background note')
    await press('Enter', 13)
    await has('#title', 'Background note')
    assert.equal(cli('watch', bg.session), 'Norn')
    await has('#history', 'fixture layout read a.md')
    await insert('#prompt', 'kept in this chat')
    await click('[data-item="' + browser.id + '"]')
    await has('#title', 'Browser notes')
    assert.equal(await js("document.querySelector('#prompt').value"), '')
    await click('[data-item="' + bg.session + '"]')
    assert.equal(await js("document.querySelector('#prompt').value"), 'kept in this chat')
    cli('session', 'close', bg.session)
    await has('#title', 'Browser notes')
    await has('#notice', 'recover your draft')
    assert.equal(await js("document.querySelector('#prompt').value"), '')
    await click('#sessions')
    await click('#actions .link')
    await click('.choice[data-key="' + bg.session + '"]')
    await has('#title', 'Background note')
    assert.equal(await js("document.querySelector('#prompt').value"), 'kept in this chat')
    await value('#prompt', '')
    cli('session', 'close', bg.session)
    await has('#title', 'Browser notes')
    console.log('Open session search followed a background task and kept drafts separate')

    attach()
    await expect('Choose a provider')
    type('/tree\r')
    await expect('Live conversations')
    assert.equal(graph().length, 1)
    type('\x1b')
    await expect('Choose a provider')
    type('\x13')
    await expect('Live conversations')
    await expect('Browser notes')
    type('Browser notes\r')
    await expect('codex  /  model-b')
    assert.equal(graph().length, 1)
    type('/rename From TUI\r')
    await expect('Conversation renamed')
    await has('#title', 'From TUI')
    await click('#addSkill')
    await click('.choice[data-key="fixture"]')
    await click('#addFile')
    await click('.choice[data-key="a.md"]')
    await has('#attached', 'fixture')
    await insert('#prompt', 'review this')
    await click('.send')
    await expect('review this')
    await expect('30 tokens')
    await has('#history', 'review this')
    await has('#activity summary', 'Live tool activity')
    const first = info(browser.id)
    assert.equal(first.history.at(-1).content, 'Norn')
    assert.equal(first.usage.totals.total_tokens, 30)
    assert.equal(await js("document.querySelectorAll('#attached button').length"), 0)
    type('/new\r')
    await expect('Message Norn')
    type('/rename Second terminal chat\r')
    await expect('Conversation renamed')
    await has('#groups', 'Second terminal chat')
    const second = graph().find((row) => row.name === 'Second terminal chat')
    assert.equal(second.workspace, browser.workspace)
    await click('[data-item="' + second.id + '"]')
    await action('rename')
    await value('#sessionName', 'Changed from web')
    await click('#actions .primary')
    await expect('Changed from web')
    await leave()
    assert.equal(json('status').pid, pid)
    assert.equal(graph().length, 2)
    console.log('Browser and real TUI shared live turns, files, skills, renames and fresh chats')

    await action('permissions')
    await value('#permissionMode', 'agent')
    await click('#actions .primary')
    await has('#mode', 'Agent')
    await action('run')
    await insert('#jobCommand', 'printf "from offline job"; sleep 60')
    await click('#actions .primary')
    await click('#review')
    await has('#modalBody', 'from offline job')
    await click('#actions .primary')
    await has('#status', 'Job running')
    await action('jobs')
    await click('.choice')
    await has('.jobOutput', 'from offline job')
    const job = json('jobs', second.id)[0]
    assert.equal(json('job', 'show', second.id, job.id).output, 'from offline job')
    await click('#actions button.warn')
    await click('#actions .primary')
    await has('#status', 'Ready')
    cli(
      'tool',
      second.id,
      'replace_text',
      JSON.stringify({ path: 'a.md', old: 'Norn', new: 'Draft' }),
    )
    await click('#review')
    await has('#modalBody', '+ Draft')
    await value('#scope', 'always')
    await click('#actions .primary')
    await has('#status', 'Ready')
    assert.equal(readFileSync(join(project, 'a.md'), 'utf8'), 'Draft')
    await action('changes')
    await click('.choice')
    await has('#modalBody', '+ Draft')
    await click('#actions .primary')
    await click('#actions .primary')
    await modalClosed()
    assert.equal(readFileSync(join(project, 'a.md'), 'utf8'), 'Norn')
    console.log('Job request, output, stop, review and undo reached the same workspace')

    // A host edit to a distinct fork is visible in its parent's comparison.
    await click('#branch')
    await insert('#modalBody input[type=text]', 'Working copy')
    await click('input[value=fork]')
    await click('#actions .primary')
    await has('#title', 'Working copy')
    const copy = graph().find((row) => row.name === 'Working copy')
    assert.equal(copy.parent, second.id)
    assert.notEqual(copy.workspace, second.workspace)
    writeFileSync(join(info(copy.id).environment.root, 'revision.md'), 'Changes in copy')
    await click('[data-item="' + second.id + '"]')
    await action('environments')
    await has('#modalBody', 'Working copy')
    await click('#modalBody section .link:nth-of-type(2)')
    await has('#modalBody', 'Changes in copy')
    await click('#modalBody section button')
    await click('#actions .primary')
    await modalClosed()
    assert.equal(readFileSync(join(project, 'revision.md'), 'utf8'), 'Changes in copy')
    cli('session', 'close', copy.id)
    console.log('Previewed a workspace fork from its parent and merged one selected file')

    await action('memory')
    await click('#actions .primary')
    await has('#notice', 'Memory enabled')
    await until(
      "(async()=>{const {request}=await import('/ui.js');return (await request('details',{id:" +
        JSON.stringify(second.id) +
        '})).memory})()',
    )
    await action('memory')
    await has('#actions', 'New note')
    await click('#actions .primary')
    await insert('#modalBody input', 'tone')
    await insert('#modalBody textarea', 'Use short sentences.')
    await click('#actions .primary')
    await modalClosed()
    assert.equal(json('memory', 'list', '--workspace', project)[0].text, 'Use short sentences.')
    await action('memory')
    await has('#modalBody', 'Use short sentences.')
    await click('#modalBody section .link:last-child')
    await click('#actions .primary')
    await modalClosed()
    assert.deepEqual(json('memory', 'list', '--workspace', project), [])
    await action('context')
    await has('#modalBody', 'Session limits')
    await click('.close')
    attach('resume ' + second.id)
    await expect('Changed from web')
    type('/tree\r')
    await expect('Live control')
    type('/tree stop\r')
    await expect('Yggdrasil stopped')
    await action('archive')
    await click('#actions .primary')
    await has('#title', 'From TUI')
    await expect('Session disconnected')
    type('/rename Should stay closed\r')
    await expect('not_found')
    await leave()
    assert.equal(graph().length, 1)
    await click('#sessions')
    await click('#actions .link')
    await click('.choice[data-key="' + second.id + '"]')
    await has('#title', 'Changed from web')
    assert.equal(info(second.id).environment, null)
    assert.deepEqual(info(second.id).tools, [])
    await click('[data-item="' + browser.id + '"]')
    await action('handoff')
    await until("document.querySelector('#catalogue')?.options.length===2")
    await value('#catalogue', 'model-a')
    await click('#actions .primary')
    await has('#model', 'model-a')
    const transfer = graph().find((row) => row.relation === 'handoff')
    assert.equal(transfer.parent, browser.id)
    const copyInfo = info(transfer.id)
    assert.equal(copyInfo.environment, null)
    assert.deepEqual(copyInfo.tools, [])
    assert.equal(copyInfo.history.at(-1).content, 'Norn')
    await resize(375, 770)
    await click('#actionsMenu')
    assert.equal(await js('document.body.scrollWidth<=innerWidth'), true)
    await press('Escape', 27)
    await modalClosed()
    await click('#new')
    await until("document.querySelector('#catalogue')?.options.length===2")
    await value('#permissionMode', 'read')
    const fresh = join(root, 'New workspace')
    await value('#workspace', fresh)
    await click('#actions .primary')
    await has('#modalNotice', 'does not exist')
    assert.equal(existsSync(fresh), false)
    await click('#createFolder')
    await click('#actions .primary')
    await modalClosed()
    assert.ok(existsSync(fresh))
    assert.equal(info(graph().at(-1).id).environment.root, fresh)
    assert.equal(json('status').pid, pid)
    console.log('Project memory, usage, safe archive, resume and small screens passed')
  }
  return { launch, exercise, cleanup }
}
