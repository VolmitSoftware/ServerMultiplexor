import { execFileSync } from 'node:child_process'
import { createRequire } from 'node:module'
import { existsSync, readFileSync, readdirSync, realpathSync, statSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { patchInventorySource } from './patch-mineflayer-inventory.mjs'

const root = fileURLToPath(new URL('../', import.meta.url))
const require = createRequire(import.meta.url)
const dependencies = JSON.parse(readFileSync(path.join(root, 'package.json'))).dependencies
const vendors = Object.entries(dependencies).filter(([, spec]) => spec.startsWith('file:vendor/'))

function prepare() {
  for (const [name, spec] of vendors) {
    const directory = spec.slice(5)
    if (existsSync(path.join(root, directory, 'package.json'))) continue
    try {
      execFileSync('git', ['submodule', 'update', '--init', '--recursive', '--', directory], { cwd: root, stdio: 'inherit' })
    } catch {
      throw new Error(`Missing ${directory}. Initialize the checkout's submodules or extract the gameplay release archive.`)
    }
    if (!existsSync(path.join(root, directory, 'package.json'))) throw new Error(`Missing vendored ${name} package in ${directory}`)
  }
}

function runtimeFiles(directory) {
  const files = ['package.json']
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    if (entry.isFile() && ['index.js', 'data.js'].includes(entry.name)) files.push(entry.name)
    if (entry.isDirectory() && ['lib', 'src'].includes(entry.name)) {
      for (const file of readdirSync(path.join(directory, entry.name), { recursive: true })) {
        if (/\.(js|json|cjs|mjs)$/.test(file)) files.push(path.join(entry.name, file))
      }
    }
  }
  return files.sort()
}

function verifyCopy(name, spec) {
  const source = path.join(root, spec.slice(5))
  const copy = path.join(root, 'node_modules', name)
  if (realpathSync(copy) !== realpathSync(path.dirname(require.resolve(`${name}/package.json`))) ||
      realpathSync(copy) === realpathSync(source)) {
    throw new Error(`Expected an installed copy of ${spec} in node_modules/${name}. Run gameplay setup.`)
  }
  const files = runtimeFiles(source)
  if (files.join('\n') !== runtimeFiles(copy).join('\n')) {
    throw new Error(`Installed ${name} and ${spec} have different runtime files. Run gameplay setup.`)
  }
  for (const file of files) {
    let expected = readFileSync(path.join(source, file), 'utf8')
    if (name === 'mineflayer' && file === path.join('lib', 'plugins', 'inventory.js')) {
      expected = patchInventorySource(expected, require('mineflayer/package.json').version)
    }
    const actual = readFileSync(path.join(copy, file), 'utf8')
    if (actual !== expected && actual.replaceAll('\r\n', '\n') !== expected.replaceAll('\r\n', '\n')) {
      throw new Error(`Installed ${name} differs from ${spec} in ${file}. Run gameplay setup.`)
    }
  }
}

export function checkViewerAssets(lock = 'node_modules/.package-lock.json') {
  const name = 'prismarine-viewer'
  const installed = JSON.parse(readFileSync(path.join(root, lock))).packages[`node_modules/${name}`]
  if (installed?.resolved !== dependencies[name]) {
    throw new Error('Installed prismarine-viewer differs from the pinned viewer. Run gameplay setup.')
  }
  const directory = path.join(path.dirname(require.resolve(`${name}/package.json`)), 'public')
  const { getVersion, supportedVersions } = require('prismarine-viewer/viewer/lib/version')
  if (getVersion('26.4') !== '26.4') throw new Error('The viewer is missing Minecraft 26.4 support.')
  const sizes = JSON.parse(readFileSync(path.join(directory, '26.4-files.json'), 'utf8'))
  for (const file of ['index.html', 'index.js', 'worker.js', 'worldBounds.json', 'textures/26.4.png',
    'blocksStates/26.4.json', 'textures/26.4/items_textures.json', 'textures/26.4/biomeColors.json',
    'textures/26.4/coverage.json', 'textures/26.4/specialBlockModels.json', 'textures/26.4/portalShader.json',
    'textures/26.4/entity_layers.json', 'textures/26.4/particles.json', 'textures/26.4/item_definitions.json',
    'textures/26.4/models.json']) {
    if (!Object.hasOwn(sizes, file)) throw new Error(`Viewer inventory omits public/${file}. Run gameplay setup.`)
  }
  for (const [file, size] of Object.entries(sizes)) {
    if (path.isAbsolute(file) || /[\\:]|(?:^|\/)\.\.(?:\/|$)/.test(file) || !Number.isSafeInteger(size) || size <= 0) {
      throw new Error(`Invalid viewer asset inventory entry: ${file}. Run gameplay setup.`)
    }
    const stat = statSync(path.join(directory, file), { throwIfNoEntry: false })
    if (!stat?.isFile() || stat.size !== size) throw new Error(`Missing or incomplete viewer asset public/${file}. Run gameplay setup.`)
  }
  for (const version of supportedVersions) {
    for (const file of [`blocksStates/${version}.json`, `textures/${version}.png`]) {
      if (!statSync(path.join(directory, file), { throwIfNoEntry: false })?.size) {
        throw new Error(`Missing viewer asset public/${file}. Run gameplay setup.`)
      }
    }
  }
  return { version: installed.version, source: installed.resolved, assetFilesVerified: Object.keys(sizes).length }
}

export function checkVendorStack(lock = 'node_modules/.package-lock.json') {
  const installed = JSON.parse(readFileSync(path.join(root, lock)))
  const data = installed.packages['node_modules/minecraft-data']
  if (data?.resolved !== dependencies['minecraft-data'] || data.version !== require('minecraft-data/package.json').version) {
    throw new Error('Installed minecraft-data differs from the pinned data package. Run gameplay setup.')
  }
  const registry = require('prismarine-registry/package.json')
  const shared = new Set(['prismarine-registry', 'protodef', ...Object.keys(registry.dependencies)])
  for (const [name, spec] of vendors) {
    if (installed.packages[`node_modules/${name}`]?.resolved !== spec) {
      throw new Error(`Installed ${name} does not come from ${spec}. Run gameplay setup.`)
    }
    verifyCopy(name, spec)
    shared.add(name)
  }
  for (const [directory, pkg] of Object.entries(installed.packages)) {
    const fromConsumer = createRequire(path.join(root, directory, 'package.json'))
    for (const name of Object.keys({ ...pkg.dependencies, ...pkg.peerDependencies, ...pkg.optionalDependencies })) {
      if (shared.has(name) && realpathSync(fromConsumer.resolve(name)) !== realpathSync(require.resolve(name))) {
        throw new Error(`${directory} resolves a different copy of ${name}. Run gameplay setup.`)
      }
    }
  }
  return Object.fromEntries([...shared].map(name => {
    const pkg = installed.packages[`node_modules/${name}`]
    return [name, { version: pkg.version, source: pkg.resolved }]
  }))
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    if (process.argv[2] === 'prepare') prepare()
    else {
      const lock = process.argv[2] === 'postinstall' ? 'package-lock.json' : undefined
      checkVendorStack(lock)
      checkViewerAssets(lock)
    }
  } catch (error) {
    process.stderr.write(`${error.message}\n`)
    process.exitCode = 1
  }
}
