import { randomUUID } from 'node:crypto'
import { Vec3 } from 'vec3'
import { withTimeout } from '../scenario_context.mjs'

export default {
  name: 'native-26-4',
  description: 'Verify native 26.4 or 26.4.1 position, chat, block placement and digging, sign text, entity metadata and a barrel inventory transfer on an isolated server with an operator bot.',
  async run({ bot, expect, step, command, waitUntil, waitForEvent, options, report, signal }) {
    expect(['26.4', '26.4.1'].includes(bot.version) && bot.registry.version.minecraftVersion === bot.version,
      'This scenario requires a native 26.4 or 26.4.1 connection and registry')
    const token = randomUUID()
    const timeout = options.assertionTimeoutMs
    const wait = (label, predicate) => waitUntil(predicate, { label, timeoutMs: timeout })
    const confirmed = async (condition, marker) => {
      const text = `${marker}-${token}`
      await command(`/execute ${condition} run tellraw @s "${text}"`, text, timeout)
    }

    await step('Receive chat and server position correction', async () => {
      await command(token, token, timeout)
      const start = bot.entity.position.clone()
      const target = start.offset(0, 0.5, 0)
      const moved = waitForEvent('forcedMove', () => bot.entity.position.distanceTo(target) < 0.1, timeout)
      bot.chat(`/tp @s ${target.x} ${target.y} ${target.z}`)
      await moved
      await wait('player standing on the ground', () => bot.entity.onGround)
    })

    const origin = bot.entity.position.floored()
    await wait('spawn chunk', () => bot.blockAt(origin))
    const point = [[2, 0], [-2, 0], [0, 2], [0, -2]].map(([x, z]) => origin.offset(x, 0, z))
      .find(p => bot.blockAt(p)?.name === 'air' && bot.blockAt(p.offset(0, 1, 0))?.name === 'air' &&
        bot.blockAt(p.offset(0, -1, 0))?.shapes.some(shape => shape[4] === 1))
    expect(point, 'The fixture requires an empty block within reach above solid ground')
    const coords = `${point.x} ${point.y} ${point.z}`
    const standTag = `mx_${token}`
    const bounded = (label, promise) => withTimeout(promise, timeout, label, signal)
    const itemCount = name => bot.inventory.count(bot.registry.itemsByName[name].id, null)
    const inventoryBefore = new Map(['barrel', 'oak_sign', 'diamond'].map(name => [name, itemCount(name)]))
    const existingEntities = new Set(Object.keys(bot.entities))
    let fixtureBlock
    let summoned = false

    const place = async name => {
      const before = itemCount(name)
      bot.chat(`/give @s minecraft:${name} 1`)
      await wait(`received ${name}`, () => itemCount(name) > before)
      await bounded(`equip ${name}`, bot.equip(bot.inventory.items().find(item => item.name === name), 'hand'))
      await confirmed(`if items entity @s weapon.mainhand minecraft:${name}`, `holding-${name}`)
      fixtureBlock = name
      await bounded(`place ${name}`, bot.placeBlock(bot.blockAt(point.offset(0, -1, 0)), new Vec3(0, 1, 0)))
      await confirmed(`if block ${coords} minecraft:${name}`, `placed-${name}`)
      const block = bot.blockAt(point)
      expect(block?.type === bot.registry.blocksByName[name].id, `Expected a decoded ${name} at ${coords}`)
      return block
    }

    try {
      await step('Equip and place a barrel, then withdraw a diamond', async () => {
        const id = bot.registry.itemsByName.diamond.id
        const before = itemCount('diamond')
        const barrel = await place('barrel')
        bot.chat(`/item replace block ${coords} container.0 with minecraft:diamond`)
        await confirmed(`if items block ${coords} container.0 minecraft:diamond`, 'stocked')
        const window = await bounded('open barrel', bot.openContainer(barrel))
        try {
          expect(window.slots[0]?.type === id, 'The open barrel should contain a diamond')
          await bounded('withdraw diamond', window.withdraw(id, null, 1))
        } finally {
          window.close()
        }
        await wait('diamond in player inventory', () => bot.inventory.count(id, null) === before + 1)
        await confirmed(`unless items block ${coords} container.0 *`, 'emptied')
      })

      await step('Dig the barrel and verify the server removed it', async () => {
        try {
          await bounded('dig barrel', bot.dig(bot.blockAt(point)))
        } finally {
          bot.stopDigging()
        }
        await confirmed(`if block ${coords} minecraft:air`, 'dug-barrel')
        fixtureBlock = undefined
      })

      await step('Place a sign and edit the side opened by the server', async () => {
        let opened
        const onEditor = packet => { if (point.equals(packet.location)) opened = packet }
        bot._client.on('open_sign_entity', onEditor)
        try {
          const sign = await place('oak_sign')
          const packet = await wait('sign editor for the placed sign', () => opened)
          expect(typeof packet.isFrontText === 'boolean', 'The sign editor must identify its editable side')
          const back = !packet.isFrontText
          const side = back ? 'back_text' : 'front_text'
          const text = `mx-${token.slice(0, 8)}`
          bot.updateSign(sign, text, back)
          await wait('server sign text update', () => bot.blockAt(point)?.getSignText()[back ? 1 : 0]?.trimEnd() === text)
          await command(`/data get block ${coords} ${side}.messages[0]`, text, timeout)
        } finally {
          bot._client.removeListener('open_sign_entity', onEditor)
        }
      })

      await step('Decode glowing entity metadata', async () => {
        const pos = point.offset(0.5, 0, 0.5)
        const previous = new Set(Object.keys(bot.entities))
        summoned = true
        bot.chat(`/execute positioned ${pos.x} ${pos.y} ${pos.z} summon minecraft:armor_stand run tag @s add ${standTag}`)
        const stand = await wait('new armor stand', () => Object.values(bot.entities).find(entity =>
          entity.name === 'armor_stand' && !previous.has(String(entity.id)) && entity.position.distanceTo(pos) < 0.5))
        const index = bot.registry.entitiesByName.armor_stand.metadataKeys.indexOf('shared_flags')
        expect(index >= 0, 'Armor stand metadata must declare shared_flags')
        bot.chat(`/effect give @e[type=minecraft:armor_stand,tag=${standTag},limit=1] minecraft:glowing 10 0 true`)
        await wait('armor stand glowing flag', () => (stand.metadata[index] & 0x40) !== 0)
        report.observations ??= []
        report.observations.push({ protocol: bot.registry.version.version, barrel: coords, entityId: stand.id, flags: stand.metadata[index] })
      })
    } finally {
      if (summoned) bot.chat(`/kill @e[type=minecraft:armor_stand,tag=${standTag}]`)
      if (fixtureBlock) bot.chat(`/execute if block ${coords} minecraft:${fixtureBlock} run setblock ${coords} minecraft:air`)
      for (const entity of Object.values(bot.entities)) {
        if (!existingEntities.has(String(entity.id)) && entity.name === 'item' && entity.uuid &&
            entity.position.distanceTo(point.offset(0.5, 0.5, 0.5)) <= 1.5 && entity.getDroppedItem()?.name === 'barrel') {
          bot.chat(`/kill ${entity.uuid}`)
        }
      }
      for (const [name, before] of inventoryBefore) {
        if (itemCount(name) > before) bot.chat(`/clear @s minecraft:${name} 1`)
      }
      if (!signal.aborted) {
        await confirmed(`unless block ${coords} minecraft:barrel unless block ${coords} minecraft:oak_sign unless entity @e[tag=${standTag}]`, 'fixture-removed')
      }
    }
  }
}
