// dsh-coop-guide — hand off to the human with a visible pointer + guide card.
//
// Four tools: coop_point / coop_guide / coop_status / coop_clear. The pointer
// overlay and the non-activating card live in helper/guide.ps1 (one STA
// PowerShell process); this module only speaks NDJSON to it.
//
// Coordination rule: a call to coop_guide blocks until the user answers, so the
// agent cannot drive computer_* tools while the human is working. Callers must
// stop computer_* first and may resume only after coop_guide returns.

import { appendFileSync, mkdirSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { createGuideBridge } from './lib/bridge.js'

const here = path.dirname(fileURLToPath(import.meta.url))
const HELPER_PATH = path.join(here, 'helper', 'guide.ps1')
const STATE_DIR = path.join(process.env.LOCALAPPDATA || os.tmpdir(), 'dsh-coop-guide')
const AUDIT_FILE = path.join(STATE_DIR, 'audit.log')

const MAX_STEPS = 12
const MAX_TEXT = 500
const MAX_LABEL = 60

export const inject = ['tools']

function clampNumber(value, fallback, min, max) {
  const number = Number(value)
  if (!Number.isFinite(number)) return fallback
  return Math.min(max, Math.max(min, number))
}

function normalizeConfig(raw) {
  const config = raw && typeof raw === 'object' ? raw : {}
  return {
    enabled: config.enabled !== false,
    timeoutMs: clampNumber(config.timeoutMs, 600000, 5000, 1800000),
    radius: clampNumber(config.radius, 34, 12, 160),
    audit: config.audit !== false,
  }
}

function textBlock(text) {
  return [{ type: 'text', text }]
}

function renderValue(value) {
  if (typeof value === 'string') return value
  try {
    return JSON.stringify(value, null, 2)
  } catch {
    return String(value)
  }
}

function defineTool(spec) {
  return {
    name: spec.name,
    description: spec.description,
    parameters: spec.parameters,
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (args, value) => textBlock(renderValue(value)),
    },
    execute: spec.execute,
    isConcurrencySafe: () => false,
  }
}

function clipText(value, max = MAX_TEXT) {
  const text = String(value ?? '').trim()
  return text.length > max ? `${text.slice(0, max)}…` : text
}

function stamp() {
  return new Date().toISOString()
}

function normalizeSteps(raw) {
  if (!Array.isArray(raw) || raw.length === 0) return null
  const steps = []
  for (const item of raw.slice(0, MAX_STEPS)) {
    if (!item || typeof item !== 'object') return null
    const text = clipText(item.text)
    if (!text) return null
    const step = { text }
    const x = Number(item.x)
    const y = Number(item.y)
    if (Number.isFinite(x) && Number.isFinite(y)) {
      step.x = x
      step.y = y
    }
    const label = clipText(item.label, MAX_LABEL)
    if (label) step.label = label
    steps.push(step)
  }
  return steps.length > 0 ? steps : null
}

function normalizePoint(args) {
  const x = Number(args?.x)
  const y = Number(args?.y)
  if (Number.isFinite(x) && Number.isFinite(y)) {
    return { x: Math.round(x), y: Math.round(y) }
  }
  const nx = Number(args?.nx)
  const ny = Number(args?.ny)
  if (Number.isFinite(nx) && Number.isFinite(ny) && nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1) {
    return { nx, ny }
  }
  return null
}

export function apply(ctx, rawConfig) {
  const config = normalizeConfig(rawConfig)
  const log = (message) => {
    try {
      ctx.logger?.info?.(`[dsh-coop-guide] ${message}`)
    } catch {
      /* logging is best effort */
    }
  }

  try {
    mkdirSync(STATE_DIR, { recursive: true })
  } catch (error) {
    log(`cannot create state directory ${STATE_DIR}: ${error.message}`)
  }

  const recent = []

  function audit(event) {
    if (!config.audit) return
    const record = { at: stamp(), ...event }
    recent.unshift(record)
    if (recent.length > 20) recent.length = 20
    try {
      appendFileSync(AUDIT_FILE, `${JSON.stringify(record)}\n`, 'utf8')
    } catch {
      /* audit is best effort */
    }
  }

  const bridge = createGuideBridge({
    helperPath: HELPER_PATH,
    log,
    onEvent: (event) => {
      if (event.event === 'error') log(`helper: ${event.message}`)
    },
  })

  async function ensureReady() {
    await bridge.configure({ timeoutMs: config.timeoutMs, radius: config.radius })
  }

  function disabledResult(action) {
    return { shown: false, disabled: true, action, hint: 'dsh-coop-guide 已在配置里关闭（enabled: false）' }
  }

  const tools = []

  tools.push(
    defineTool({
      name: 'coop_point',
      description:
        '在屏幕上显示一个不抢焦点的虚拟指针（大箭头 + 目标红圈），指向一个位置让用户一眼看到该点哪里。' +
        '只做指示：不移动真实鼠标、不点击、不抢焦点。坐标用物理像素（与 computer_screenshot 截图坐标一致，屏幕左上角为 0,0）；' +
        '也可以给 nx/ny（0–1，相对主屏幕）。非阻塞，指针会一直显示到下一次 coop_point / coop_clear。' +
        '需要用户亲手操作并等结果时改用 coop_guide。',
      parameters: {
        type: 'object',
        properties: {
          x: { type: 'number', description: '目标 X（物理像素）' },
          y: { type: 'number', description: '目标 Y（物理像素）' },
          nx: { type: 'number', description: '归一化 X（0–1，相对主屏宽），与 x/y 二选一' },
          ny: { type: 'number', description: '归一化 Y（0–1，相对主屏高），与 x/y 二选一' },
          label: { type: 'string', description: '指针旁的小标签，例如「点这里」，最多 60 字' },
          radius: { type: 'number', description: '目标红圈半径（物理像素），默认用配置值' },
        },
      },
      execute: async (args) => {
        if (!config.enabled) return disabledResult('coop_point')
        const point = normalizePoint(args)
        if (!point) {
          return { shown: false, reason: 'invalid-coordinates', error: '请提供 x+y（物理像素）或 nx+ny（0–1 归一化）' }
        }
        const label = clipText(args?.label, MAX_LABEL)
        const radius = clampNumber(args?.radius, config.radius, 12, 160)
        try {
          await ensureReady()
          const result = await bridge.point({ ...point, label, radius })
          audit({ event: 'point', x: result?.x ?? point.x ?? null, y: result?.y ?? point.y ?? null, label })
          return { shown: true, x: result?.x ?? null, y: result?.y ?? null, radius, label, at: stamp() }
        } catch (error) {
          audit({ event: 'point-failed', error: error.message })
          return { shown: false, reason: error.reason || 'guide-failed', error: error.message }
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'coop_guide',
      description:
        '把一件需要用户亲手做的事分步交给他：右上角弹出不抢焦点的引导卡，逐条显示步骤；' +
        '某一步给了 x/y 时，虚拟箭头和红圈会指到目标位置。用户点「我做好了」进入下一步（最后一步后返回），' +
        '点「做不了」立即结束。调用后会一直等待（默认 10 分钟），期间本会话不会执行其他工具——' +
        '所以先停止 computer_*，交接完成后再继续。返回 status=done/skipped/timeout/cancelled、完成的步数和耗时。' +
        'UAC 安全桌面、锁屏时卡片和指针不可见，只能先提示用户点完再确认。',
      parameters: {
        type: 'object',
        properties: {
          title: { type: 'string', description: '卡片标题，建议 16 字以内' },
          steps: {
            type: 'array',
            description: '步骤列表，按顺序执行，最多 12 步',
            items: {
              type: 'object',
              properties: {
                text: { type: 'string', description: '这一步要用户做什么，最多 500 字' },
                x: { type: 'number', description: '该步目标的 X（物理像素，可选）' },
                y: { type: 'number', description: '该步目标的 Y（物理像素，可选）' },
                label: { type: 'string', description: '指针旁的小标签（可选）' },
              },
              required: ['text'],
            },
          },
          timeoutMs: { type: 'number', description: '等待上限（毫秒），默认用配置里的 timeoutMs（10 分钟）' },
        },
        required: ['steps'],
      },
      execute: async (args) => {
        if (!config.enabled) return disabledResult('coop_guide')
        const steps = normalizeSteps(args?.steps)
        if (!steps) {
          return { status: 'invalid-request', error: 'steps 至少要有一步有效文字，最多 12 步' }
        }
        const timeoutMs = clampNumber(args?.timeoutMs, config.timeoutMs, 5000, 1800000)
        const title = clipText(args?.title, 60) || '需要你操作一下'
        try {
          await ensureReady()
          audit({ event: 'guide-start', title, steps: steps.length, timeoutMs })
          const result = await bridge.guide({ title, steps, timeoutMs }, timeoutMs)
          audit({
            event: 'guide-end',
            title,
            status: result.status,
            step: result.step ?? null,
            total: steps.length,
            elapsedMs: result.elapsedMs ?? null,
          })
          return { ...result, title, total: result.total ?? steps.length }
        } catch (error) {
          audit({ event: 'guide-failed', title, error: error.message })
          return { status: 'error', title, total: steps.length, error: error.message, reason: error.reason || 'guide-failed' }
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'coop_status',
      description:
        '查看协作引导状态：助手进程、指针是否在显示、当前引导卡停在第几步、帮助窗口的屏幕尺寸与配置、最近的指示/引导记录。',
      parameters: { type: 'object', properties: {} },
      execute: async () => {
        let helper = bridge.state()
        let status = null
        if (config.enabled && helper.running) {
          try {
            status = await bridge.status()
            helper = { ...bridge.state(), dpi: status?.dpi ?? helper.dpi, screen: status?.screen ?? helper.screen }
          } catch (error) {
            helper = { ...helper, error: error.message }
          }
        }
        return {
          enabled: config.enabled,
          config,
          running: helper.running,
          helper,
          guide: status?.guide ?? null,
          pointer: status?.pointer ?? null,
          screen: status?.screen ?? helper.screen ?? null,
          auditFile: config.audit ? AUDIT_FILE : null,
          recent: recent.slice(0, 10),
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'coop_clear',
      description: '收起引导卡、隐藏虚拟指针（兜底用）。正在进行中的 coop_guide 会以 cancelled 结束。',
      parameters: { type: 'object', properties: {} },
      execute: async () => {
        if (!config.enabled) return disabledResult('coop_clear')
        try {
          if (!bridge.state().running) return { cleared: true, running: false }
          const result = await bridge.clear()
          audit({ event: 'clear', guideWasActive: Boolean(result?.guideWasActive) })
          return { cleared: true, ...result }
        } catch (error) {
          audit({ event: 'clear-failed', error: error.message })
          return { cleared: false, reason: error.reason || 'guide-failed', error: error.message }
        }
      },
    }),
  )

  function registerAll() {
    const offTools = tools.map((tool) => ctx.tools.register(tool))
    log(`registered ${tools.length} cooperative guidance tools (timeout=${config.timeoutMs}ms, radius=${config.radius}px)`)
    return () => {
      for (const off of offTools) {
        try {
          off()
        } catch {}
      }
      bridge.dispose()
    }
  }

  if (typeof ctx.effect === 'function') {
    ctx.effect(registerAll)
  } else {
    registerAll()
  }
}
