import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import path from 'node:path'
import test from 'node:test'
import { runInNewContext } from 'node:vm'
import { Vec3 } from 'vec3'

const require = createRequire(import.meta.url)
const directory = path.join(path.dirname(require.resolve('prismarine-viewer/package.json')), 'public')
const read = (file) => readFileSync(path.join(directory, file), 'utf8')

test('all shipped atlases, block state models and item textures pass the viewer asset checks', () => {
  execFileSync(process.execPath, [require.resolve('prismarine-viewer/viewer/verifyAssets.js')], { stdio: 'inherit' })
})

test('the installed viewer renders the historical 26.4 coverage fixtures', () => {
  const coverage = JSON.parse(read('textures/26.4/coverage.json'))
  const ids = require('prismarine-viewer/test/fixtures/missingEntities264.json')
  assert.equal(new Set(ids.visible).size, 32)
  assert.equal(new Set(ids.effects).size, 2)
  assert.deepEqual([...coverage.specialEntityRenderers].sort(), [...ids.visible].sort())
  assert.deepEqual([...coverage.renderedEntityEffects].sort(), [...ids.effects].sort())
  assert.deepEqual(coverage.visibleEntitiesWithoutGeometry, [])
  assert.deepEqual(coverage.effectsWithoutRenderer, [])
  assert.equal(new Set(coverage.blocksWithSpecialRenderer).size, 59)
  for (const fixture of ['specialBlocks.js', 'dynamicItems264.js', 'entityEvents264.js']) {
    execFileSync(process.execPath, [require.resolve('prismarine-viewer/test/' + fixture)], { stdio: 'inherit' })
  }
})

test('the shipped 26.4 viewer bundle and worker render a new block below Y zero', () => {
  assert.match(read('index.html'), /src=["'](?:\.\/)?index\.js["']/)
  const browser = read('index.js')
  for (const asset of ['worker.js', 'worldBounds.json', 'textures/26.4/biomeColors.json', 'blocksStates/', 'textures/']) {
    assert.ok(browser.includes(asset), `Viewer browser bundle does not reference ${asset}`)
  }
  assert.deepEqual(JSON.parse(read('worldBounds.json'))['26.4'], { minY: -64, worldHeight: 384 })
  const models = JSON.parse(read('blocksStates/26.4.json'))
  const chunk = new (require('prismarine-chunk')('26.4'))()
  const data = require('minecraft-data')('26.4')
  const position = new Vec3(8, -56, 8)
  chunk.setBlockStateId(position, data.blocksByName.poplar_planks.defaultState)
  const worker = { AbortController, AbortSignal }
  let render
  const messages = []
  runInNewContext(read('worker.js'), {
    self: worker, performance, console, TextEncoder, TextDecoder,
    setInterval: (fn) => { render = fn },
    postMessage: (message) => messages.push(message)
  }, { filename: 'worker.js' })
  for (const message of [
    { type: 'version', version: '26.4' },
    { type: 'blockStates', json: models, biomeColors: JSON.parse(read('textures/26.4/biomeColors.json')) },
    { type: 'chunk', x: 0, z: 0, chunk: chunk.toJson() },
    { type: 'dirty', x: 0, y: -64, z: 0, value: true }
  ]) worker.onmessage({ data: message })
  render()
  const { geometry } = messages.find(message => message.type === 'geometry' && message.key === '0,-64,0') ?? {}
  assert.ok(geometry?.positions.length > 0, 'expected visible 26.4 geometry')
  assert.ok(geometry.uvs.length > 0)
})
