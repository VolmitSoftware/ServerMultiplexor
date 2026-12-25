import assert from 'node:assert/strict'
import { mkdtemp, open, readFile, rm, writeFile } from 'node:fs/promises'
import os from 'node:os'
import path from 'node:path'
import test from 'node:test'
import { replaceFile } from '../src/replace_file.mjs'

const refused = (code) => Object.assign(new Error(code), { code })

test('a file is replaced while another program reads it', async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'multiplexor-replace-'))
  t.after(() => rm(directory, { recursive: true, force: true }))
  const file = path.join(directory, 'report.json')
  await writeFile(file, 'old')
  await writeFile(`${file}.tmp`, 'new')
  const reader = await open(file)
  const closed = new Promise((resolve) => setTimeout(resolve, 60)).then(() => reader.close())
  await replaceFile(`${file}.tmp`, file)
  await closed
  assert.equal(await readFile(file, 'utf8'), 'new')
})

test('a busy file is tried again', async () => {
  for (const code of ['EPERM', 'EACCES', 'EBUSY']) {
    let calls = 0
    await replaceFile('from', 'to', { waitMs: 1, move: async () => { if (++calls < 3) throw refused(code) } })
    assert.equal(calls, 3)
  }
})

test('a file that stays busy is reported', async () => {
  let calls = 0
  const move = async () => { calls++; throw refused('EPERM') }
  await assert.rejects(replaceFile('from', 'to', { attempts: 4, waitMs: 1, move }), { code: 'EPERM' })
  assert.equal(calls, 4)
})

test('other errors are not retried', async () => {
  let calls = 0
  const move = async () => { calls++; throw refused('ENOENT') }
  await assert.rejects(replaceFile('from', 'to', { move }), { code: 'ENOENT' })
  assert.equal(calls, 1)
})
