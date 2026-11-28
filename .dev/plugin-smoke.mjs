// Registration smoke test for the plugin entry point.
//
// Uses a fake Cordis-like ctx so no Harness restart is needed:
//   node .dev/plugin-smoke.mjs
//
// It checks the four tool definitions, config clamping, the serial-execution
// flag, and the two validation paths that must answer without spawning the
// PowerShell helper.

import assert from 'node:assert/strict'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))
const pluginPath = path.join(here, '..', 'index.js')

let failCount = 0
function check(name, fn) {
  try {
    fn()
    console.log(`ok   ${name}`)
  } catch (error) {
    failCount += 1
    console.error(`FAIL ${name}: ${error.message}`)
  }
}

const mod = await import(`${pathToFileURL(pluginPath).href}?smoke=${Date.now()}`)
assert.equal(mod.inject?.includes('tools'), true, 'index.js must export inject=["tools"]')
assert.equal(typeof mod.apply, 'function', 'index.js must export apply()')

function makeCtx() {
  const tools = new Map()
  const cleanups = []
  return {
    tools,
    cleanups,
    ctx: {
      logger: { info: () => {} },
      tools: {
        register(tool) {
          tools.set(tool.name, tool)
          return () => tools.delete(tool.name)
        },
      },
      effect(register) {
        cleanups.push(register())
      },
    },
  }
}

const first = makeCtx()
mod.apply(first.ctx, { enabled: true, timeoutMs: 1, radius: 999 })

check('registers exactly four tools', () => {
  assert.deepEqual([...first.tools.keys()].sort(), ['coop_clear', 'coop_guide', 'coop_point', 'coop_status'])
})

check('all tools are serial (isConcurrencySafe=false)', () => {
  for (const tool of first.tools.values()) {
    assert.equal(tool.isConcurrencySafe(), false)
    assert.equal(typeof tool.execute, 'function')
    assert.equal(tool.parameters.type, 'object')
  }
})

check('guide tool description carries the hand-off rule', () => {
  const description = first.tools.get('coop_guide').description
  assert.match(description, /先停止 computer_\*/)
  assert.match(description, /10 分钟/)
  assert.match(description, /UAC/)
})

check('point tool accepts physical pixels and normalized coordinates', () => {
  const properties = first.tools.get('coop_point').parameters.properties
  for (const key of ['x', 'y', 'nx', 'ny', 'label', 'radius']) assert.ok(properties[key], `missing ${key}`)
})

const run = async () => {
  const guide = first.tools.get('coop_guide')
  const invalidGuide = await guide.execute({ steps: [{ text: '' }] })
  check('coop_guide rejects empty steps without touching the helper', () => {
    assert.equal(invalidGuide.status, 'invalid-request')
  })

  const point = first.tools.get('coop_point')
  const invalidPoint = await point.execute({ label: 'nope' })
  check('coop_point rejects missing coordinates without touching the helper', () => {
    assert.equal(invalidPoint.shown, false)
    assert.equal(invalidPoint.reason, 'invalid-coordinates')
  })

  const status = await first.tools.get('coop_status').execute({})
  check('coop_status reports config and an idle helper', () => {
    assert.equal(status.enabled, true)
    assert.equal(status.running, false)
    assert.equal(status.config.timeoutMs, 5000, 'timeoutMs clamps up to 5000')
    assert.equal(status.config.radius, 160, 'radius clamps down to 160')
  })

  const second = makeCtx()
  mod.apply(second.ctx, { enabled: false })
  const disabled = await second.tools.get('coop_point').execute({ x: 10, y: 10 })
  check('enabled:false turns tools into no-ops', () => {
    assert.equal(disabled.disabled, true)
    assert.equal(disabled.shown, false)
  })

  for (const item of first.cleanups) item()
  for (const item of second.cleanups) item()

  if (failCount > 0) {
    console.error(`\n${failCount} check(s) failed`)
    process.exit(1)
  }
  console.log('\nplugin-smoke: all checks passed')
}

await run()
