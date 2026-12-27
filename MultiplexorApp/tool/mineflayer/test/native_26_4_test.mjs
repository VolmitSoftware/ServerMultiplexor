import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import test from 'node:test'
import { Vec3 } from 'vec3'
import scenario from '../src/scenarios/native-26-4.mjs'

function fixture({ version = '26.4', front = true, acceptDig = true, acceptEdit = true } = {}) {
  const point = new Vec3(2, 64, 0)
  const counts = { barrel: 0, oak_sign: 0, diamond: 0 }
  const names = Object.keys(counts)
  const ids = Object.fromEntries(names.map((name, id) => [name, { id }]))
  const commands = []
  let held
  let name = 'air'
  let serverBlock = 'air'
  let signText = ''
  const bot = {
    version,
    registry: { version: { minecraftVersion: version }, itemsByName: ids, blocksByName: ids,
      entitiesByName: { armor_stand: { metadataKeys: ['shared_flags'] } } },
    _client: new EventEmitter(),
    entity: { position: new Vec3(0, 64, 0), onGround: true },
    entities: {},
    inventory: { count: id => counts[names[id]], items: () => names.filter(n => counts[n]).map(name => ({ name })) },
    chat(line) {
      commands.push(line)
      if (line.startsWith('/give')) counts[line.split('minecraft:')[1].split(' ')[0]]++
      if (line.includes(' summon minecraft:armor_stand ')) {
        bot.entities[1] = { id: 1, name: 'armor_stand', position: point.offset(0.5, 0, 0.5), metadata: [0] }
      }
      if (line.startsWith('/effect give')) bot.entities[1].metadata[0] = 0x40
    },
    blockAt(p) {
      if (p.y < point.y) return { name: 'stone', position: p, shapes: [[0, 0, 0, 1, 1, 1]] }
      return { name, type: ids[name]?.id, position: p, getSignText: () => front ? [signText, ''] : ['', signText] }
    },
    async equip(item, slot) { assert.equal(slot, 'hand'); held = item.name },
    async placeBlock(support, face) {
      assert.ok(support.position.plus(face).equals(point))
      assert.equal(serverBlock, 'air')
      counts[held]--
      name = serverBlock = held
      if (held === 'oak_sign') bot._client.emit('open_sign_entity', { location: point, isFrontText: front })
    },
    async openContainer() {
      assert.equal(serverBlock, 'barrel')
      return { slots: [{ type: ids.diamond.id }], async withdraw() { counts.diamond++ }, close() {} }
    },
    async dig(block) {
      assert.equal(block.name, 'barrel')
      name = 'air'
      if (acceptDig) serverBlock = 'air'
    },
    stopDigging() {},
    updateSign(block, text, back) {
      assert.equal(block.name, 'oak_sign')
      assert.equal(back, !front)
      signText = text
    }
  }
  const context = {
    bot, signal: new AbortController().signal, options: { assertionTimeoutMs: 1000 }, report: {},
    expect: assert.ok, step: (_, fn) => fn(), waitForEvent: async () => {},
    waitUntil: async (fn, { label }) => { const value = fn(); assert.ok(value, label); return value },
    command: async (line, expected) => {
      commands.push(line)
      if (line.includes('if block ')) assert.equal(serverBlock, /if block [^:]+:(\w+)/.exec(line)[1], 'server block')
      if (line.startsWith('/data get block')) {
        assert.ok(line.endsWith(`${front ? 'front' : 'back'}_text.messages[0]`))
        assert.equal(acceptEdit ? signText : '', expected, 'server sign text')
      }
    }
  }
  return { context, commands }
}

for (const [version, front] of [['26.4', true], ['26.4', false], ['26.4.1', true]]) {
  test(`native scenario on ${version} edits and queries the ${front ? 'front' : 'back'} side opened during placement`, async () => {
    const { context, commands } = fixture({ version, front })
    await scenario.run(context)
    assert.ok(commands.some(line => line.startsWith('/data get block')))
    assert.ok(commands.some(line => line.startsWith('/kill @e[type=minecraft:armor_stand,tag=mx_')))
    assert.equal(context.bot._client.listenerCount('open_sign_entity'), 0)
  })
}

for (const [version, minecraftVersion] of [['26.3', '26.3'], ['26.4.1', '26.4']]) {
  test(`native scenario rejects a ${version} connection with a ${minecraftVersion} registry`, async () => {
    const { context } = fixture({ version })
    context.bot.registry.version.minecraftVersion = minecraftVersion
    await assert.rejects(scenario.run(context), /requires a native 26\.4 or 26\.4\.1 connection/)
  })
}

for (const [options, error, fixtureBlock] of [
  [{ acceptDig: false }, /server block/, 'barrel'],
  [{ acceptEdit: false }, /server sign text/, 'oak_sign']
]) {
  test(`native scenario rejects a client-only change to the ${fixtureBlock}`, async () => {
    const { context, commands } = fixture(options)
    await assert.rejects(scenario.run(context), error)
    assert.ok(commands.includes(`/execute if block 2 64 0 minecraft:${fixtureBlock} run setblock 2 64 0 minecraft:air`))
    assert.equal(context.bot._client.listenerCount('open_sign_entity'), 0)
  })
}
