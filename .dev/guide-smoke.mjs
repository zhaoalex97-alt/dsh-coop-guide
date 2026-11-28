// Live smoke test for the dsh-coop-guide helper.
//
// Run directly with the bundled node (Windows PowerShell 5.1 helper):
//   node .dev/guide-smoke.mjs status
//   node .dev/guide-smoke.mjs point 1440 960 "点这里" 8000
//   node .dev/guide-smoke.mjs guide 120000
//   node .dev/guide-smoke.mjs timeout 15000
//
// `point` shows the pointer for holdMs so a screenshot can verify its
// position; `guide` opens the card and waits for the user (or an automated
// click) to finish; `timeout` lets the helper close the card by itself.
// The bridge is imported through the same module the plugin uses.

import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { createGuideBridge } from '../lib/bridge.js'

const here = path.dirname(fileURLToPath(import.meta.url))
const helperPath = path.join(here, '..', 'helper', 'guide.ps1')

const mode = process.argv[2] || 'status'
const log = (message) => console.error(`[helper] ${message}`)

const bridge = createGuideBridge({
  helperPath,
  log,
  onEvent: (event) => console.log(`EVENT ${JSON.stringify(event)}`),
})

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

async function main() {
  await bridge.start()

  if (mode === 'status') {
    console.log(JSON.stringify(await bridge.status(), null, 2))
    console.log(JSON.stringify(await bridge.point({ x: 1440, y: 960, label: '状态探针' }), null, 2))
    console.log(JSON.stringify(await bridge.status(), null, 2))
    await bridge.clear()
    return
  }

  if (mode === 'point') {
    const x = Number(process.argv[3] ?? 1440)
    const y = Number(process.argv[4] ?? 960)
    const label = process.argv[5] ?? '点这里'
    const holdMs = Number(process.argv[6] ?? 8000)
    console.log(JSON.stringify(await bridge.point({ x, y, label }), null, 2))
    console.log(`pointer shown at ${x},${y}; holding ${holdMs}ms`)
    await sleep(holdMs)
    console.log(JSON.stringify(await bridge.clear(), null, 2))
    return
  }

  if (mode === 'guide') {
    const timeoutMs = Number(process.argv[3] ?? 120000)
    const count = Math.max(1, Math.min(5, Number(process.argv[4] ?? 2)))
    const steps = Array.from({ length: count }, (_, index) => ({
      text: `第 ${index + 1} 步：点「我做好了」继续（不用真的做事）`,
      x: 900 + index * 360,
      y: 420 + index * 180,
      label: `目标 ${index + 1}`,
    }))
    const result = await bridge.guide({ title: `冒烟测试：${count} 步交接`, steps }, timeoutMs)
    console.log(`GUIDE ${JSON.stringify(result)}`)
    return
  }

  if (mode === 'timeout') {
    const timeoutMs = Number(process.argv[3] ?? 15000)
    const started = Date.now()
    const result = await bridge.guide(
      {
        title: '超时测试',
        steps: [{ text: '不要点按钮，等卡片自己收起来（短超时）' }],
      },
      timeoutMs,
    )
    console.log(`GUIDE ${JSON.stringify({ ...result, wallMs: Date.now() - started })}`)
    return
  }

  throw new Error(`unknown mode: ${mode}`)
}

main()
  .catch((error) => {
    console.error(`SMOKE-FAILED ${error.stack || error.message}`)
    process.exitCode = 1
  })
  .finally(() => {
    bridge.dispose()
  })
