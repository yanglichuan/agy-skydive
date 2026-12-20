#!/usr/bin/env node
/**
 * agy-skydive MCP Server (Zero-Dependency Node.js ESM)
 * Translates OpenAI Skydive's real-time streaming & high-speed batched desktop-control
 * architecture into native Antigravity MCP tools backed by the Swift `skydive-daemon`.
 */

import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const PLUGIN_ROOT = path.resolve(__dirname, '..');
const APP_BUNDLE = path.join(PLUGIN_ROOT, 'bin', 'AgySkydiveDaemon.app');
const DAEMON_BIN = path.join(APP_BUNDLE, 'Contents', 'MacOS', 'skydive-daemon');
const LIVE_BRIDGE_SCRIPT = path.join(__dirname, 'live-bridge.mjs');
const UID = typeof process.getuid === 'function' ? process.getuid() : 0;
const SOCKET_PATH = process.env.AGY_SKYDIVE_SOCKET || `/tmp/agy-skydive-${UID}.sock`;

const SERVER_INFO = {
  name: 'agy-skydive',
  version: '1.0.0',
};

let liveBridgeProc = null;
let liveBridgeState = { running: false, pid: null, startedAt: null, lastLog: '' };

// ─────────────────────────────────────────────────────────────────────────────
// Persistent Unix Domain Socket Client + Auto-Lifecycle Manager
// ─────────────────────────────────────────────────────────────────────────────

class DaemonClient {
  constructor(socketPath) {
    this.socketPath = socketPath;
    this.socket = null;
    this.buffer = '';
    this.pending = new Map();
    this.reqSeq = 1;
    this.connectingPromise = null;
  }

  async ensureConnected() {
    if (this.socket && !this.socket.destroyed) return;
    if (this.connectingPromise) return this.connectingPromise;

    this.connectingPromise = (async () => {
      try {
        await this.connectOnce(600);
        return;
      } catch {
        // Daemon not running yet -> spawn it cleanly
        await this.spawnDaemon();
        await this.connectOnce(3000);
      } finally {
        this.connectingPromise = null;
      }
    })();

    return this.connectingPromise;
  }

  connectOnce(timeoutMs) {
    return new Promise((resolve, reject) => {
      const sock = net.createConnection(this.socketPath);
      const timer = setTimeout(() => {
        sock.destroy();
        reject(new Error('Daemon socket connect timeout'));
      }, timeoutMs);

      sock.once('connect', () => {
        clearTimeout(timer);
        this.socket = sock;
        this.buffer = '';
        sock.setEncoding('utf8');
        sock.on('data', (chunk) => this.onData(chunk));
        sock.on('close', () => this.onDisconnect(new Error('Daemon connection closed')));
        sock.on('error', (err) => this.onDisconnect(err));
        resolve();
      });

      sock.once('error', (err) => {
        clearTimeout(timer);
        sock.destroy();
        reject(err);
      });
    });
  }

  async spawnDaemon() {
    if (!fs.existsSync(DAEMON_BIN)) {
      throw new Error(`Native daemon binary missing at ${DAEMON_BIN}. Run ${path.join(PLUGIN_ROOT, 'native', 'build.sh')}.`);
    }

    try {
      if (fs.existsSync(this.socketPath)) fs.unlinkSync(this.socketPath);
    } catch {
      // ignore stale socket cleanup errors
    }

    // Launch via macOS LaunchServices (`open -n -g`) so AgySkydiveDaemon.app owns its own
    // TCC identity (Screen Recording & Accessibility) instead of inheriting the parent process's TCC.
    await new Promise((resolve, reject) => {
      const launcher = spawn('/usr/bin/open', ['-n', '-g', '-a', APP_BUNDLE, '--args', '--socket', this.socketPath], {
        stdio: ['ignore', 'ignore', 'pipe'],
      });
      let errBuf = '';
      launcher.stderr.setEncoding('utf8');
      launcher.stderr.on('data', (c) => { errBuf += c; });
      launcher.once('exit', (code) => {
        if (code === 0) resolve();
        else reject(new Error(`open AgySkydiveDaemon.app failed (code=${code}): ${errBuf}`));
      });
    });

    // Wait for Unix domain socket to appear (typically 120–300ms)
    const deadline = Date.now() + 4500;
    while (Date.now() < deadline) {
      if (fs.existsSync(this.socketPath)) return;
      await new Promise((r) => setTimeout(r, 40));
    }
    throw new Error(`Timed out waiting for skydive-daemon socket at ${this.socketPath}`);
  }

  onData(chunk) {
    this.buffer += chunk;
    let idx;
    while ((idx = this.buffer.indexOf('\n')) !== -1) {
      const line = this.buffer.slice(0, idx).trim();
      this.buffer = this.buffer.slice(idx + 1);
      if (!line) continue;
      try {
        const msg = JSON.parse(line);
        const entry = this.pending.get(msg.id);
        if (entry) {
          clearTimeout(entry.timer);
          this.pending.delete(msg.id);
          if (msg.ok) entry.resolve(msg.result);
          else entry.reject(new Error(msg.error || 'Daemon returned error'));
        }
      } catch {
        // ignore malformed line
      }
    }
  }

  onDisconnect(err) {
    this.socket = null;
    for (const [, entry] of this.pending) {
      clearTimeout(entry.timer);
      entry.reject(err);
    }
    this.pending.clear();
  }

  async call(method, params = {}, timeoutMs = 20000) {
    await this.ensureConnected();
    const id = `r${this.reqSeq++}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Daemon RPC '${method}' timed out after ${timeoutMs}ms`));
      }, timeoutMs);

      this.pending.set(id, { resolve, reject, timer });
      const payload = JSON.stringify({ id, method, params }) + '\n';
      this.socket.write(payload, (err) => {
        if (err) {
          clearTimeout(timer);
          this.pending.delete(id);
          reject(err);
        }
      });
    });
  }
}

const daemon = new DaemonClient(SOCKET_PATH);

// ─────────────────────────────────────────────────────────────────────────────
// Token-Compact Formatters (5x-8x smaller than raw JSON)
// ─────────────────────────────────────────────────────────────────────────────

function formatElementLine(el) {
  const title = el.title ? `"${el.title}"` : '';
  const val = el.value ? ` val="${el.value}"` : '';
  const ph = !el.title && el.placeholder ? ` ph="${el.placeholder}"` : '';
  const flags = `${el.focused ? ' *FOCUSED*' : ''}${el.enabled === false ? ' [disabled]' : ''}`;
  const b = el.bounds || { x: 0, y: 0, w: 0, h: 0 };
  return `${el.id} [${el.role}] ${title}${val}${ph}${flags} @(${Math.round(b.x)},${Math.round(b.y)} ${Math.round(b.w)}x${Math.round(b.h)})`;
}

function formatUIDelta(ui, label = 'UI') {
  if (!ui) return '';
  const lines = [];
  lines.push(`${label}: ${ui.appName}${ui.windowTitle ? ` — "${ui.windowTitle}"` : ''} | ${ui.totalElements} els (${ui.isFullSnapshot ? 'full' : 'delta'}, ${ui.scanMs}ms)`);
  if (ui.added?.length) {
    lines.push(ui.isFullSnapshot ? 'Elements:' : `Added (${ui.added.length}):`);
    for (const el of ui.added.slice(0, 110)) lines.push('  ' + formatElementLine(el));
    if (ui.added.length > 110) lines.push(`  ... +${ui.added.length - 110} more`);
  }
  if (ui.changed?.length) {
    lines.push(`Changed (${ui.changed.length}):`);
    for (const el of ui.changed.slice(0, 40)) lines.push('  ~ ' + formatElementLine(el));
  }
  if (ui.removedIds?.length) {
    lines.push(`Removed (${ui.removedIds.length}): ${ui.removedIds.slice(0, 25).join(', ')}${ui.removedIds.length > 25 ? '...' : ''}`);
  }
  if (!ui.added?.length && !ui.changed?.length && !ui.removedIds?.length) {
    lines.push('  (no UI tree changes)');
  }
  return lines.join('\n');
}

function formatFrameDelta(fd) {
  if (!fd) return '';
  const bbox = fd.changedBBox
    ? ` changed_box=(${Math.round(fd.changedBBox.x)},${Math.round(fd.changedBBox.y)} ${Math.round(fd.changedBBox.w)}x${Math.round(fd.changedBBox.h)})`
    : '';
  return `Stream: ${fd.captureBackend} ${fd.streamActive ? `${fd.fps}fps` : 'idle'} | seq=${fd.frameSeq} age=${fd.frameAgeMs}ms | delta=${(fd.changedRatio * 100).toFixed(1)}%${bbox} | screen=${Math.round(fd.screenWidth)}x${Math.round(fd.screenHeight)}`;
}

function formatPermissionWarning(perms) {
  if (!perms) return '';
  const missing = [];
  if (!perms.screen_recording) missing.push('Screen Recording (屏幕录制)');
  if (!perms.accessibility) missing.push('Accessibility (辅助功能)');
  if (!missing.length) return '';
  return [
    `[Permission Notice] Missing macOS permission(s): ${missing.join(' & ')}.`,
    `Grant access to: ${APP_BUNDLE}`,
    `Tip: Call skydive_status(action="open_permissions") to open System Settings -> Privacy & Security directly.`,
  ].join('\n');
}

// ─────────────────────────────────────────────────────────────────────────────
// MCP Tool Definitions
// ─────────────────────────────────────────────────────────────────────────────

const TOOLS = [
  {
    name: 'skydive_status',
    description:
      'Check or control the native macOS Agy Skydive daemon: permissions (Screen Recording & Accessibility), live ScreenCaptureKit stream FPS, "Your Mouse Wins" / Double-Esc safety state, and cumulative 27x speedup metrics.',
    inputSchema: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ['check', 'start_stream', 'stop_stream', 'show_hud', 'hide_hud', 'resume', 'open_permissions', 'reset_metrics'],
          description: 'Optional control action. Default: "check". Use "resume" to clear Double-Esc emergency stop; "open_permissions" to open macOS Privacy settings.',
        },
      },
    },
  },
  {
    name: 'skydive_observe',
    description:
      'Ultra-fast zero-cold-start macOS desktop observation (<40ms). Uses continuous ScreenCaptureKit live frame ring buffer + real-time AXUIElement semantic diffing. Default mode="delta" returns a token-compact UI map (~1KB text, zero vision TTFT penalty). Use mode="vision" or "crop" to pull a hot downscaled JPEG frame with optional Set-of-Mark (som=true) overlays.',
    inputSchema: {
      type: 'object',
      properties: {
        mode: {
          type: 'string',
          enum: ['delta', 'full_ui', 'vision', 'crop'],
          description: '"delta" (default, fastest, lowest tokens), "full_ui" (full interactive AX map), "vision" (hot JPEG frame + UI map), "crop" (zoomed region around element_id or crop rect).',
        },
        som: {
          type: 'boolean',
          description: 'When mode is "vision" or "crop", draw Set-of-Mark numbered bounding boxes (e1, e2...) on the JPEG frame for exact visual grounding.',
        },
        ocr: {
          type: 'boolean',
          description: 'Run Apple Vision fast OCR (zh-Hans + en-US) for canvas/game/non-AX windows.',
        },
        element_id: {
          type: 'string',
          description: 'For mode="crop", center crop around this element ID (e.g. "e12").',
        },
        crop: {
          type: 'array',
          items: { type: 'number' },
          minItems: 4,
          maxItems: 4,
          description: 'For mode="crop", explicit logical screen rect [x, y, width, height].',
        },
        app_filter: {
          type: 'string',
          description: 'Optional target app name or bundle ID (defaults to frontmost app).',
        },
        max_width: {
          type: 'integer',
          description: 'JPEG downscale max width (default 1280).',
        },
        jpeg_quality: {
          type: 'number',
          description: 'JPEG quality 0.3..0.95 (default 0.72).',
        },
        save_path: {
          type: 'string',
          description: 'Optional absolute path to also save the JPEG frame on disk.',
        },
      },
    },
  },
  {
    name: 'skydive_act',
    description:
      'Skydive High-Speed Batched Action Pipeline (~17x–27x faster than legacy 1-action-per-turn CUA). Executes an ordered sequence of desktop actions in ONE native roundtrip with glowing AI cursor, event-driven ScreenCaptureKit settle wait (wait_change), speculative guards (assert_ui), continuous "Your Mouse Wins" physical takeover preemption, Double-Esc kill switch, and destructive action confirmation gating.',
    inputSchema: {
      type: 'object',
      required: ['steps'],
      properties: {
        steps: {
          type: 'array',
          minItems: 1,
          maxItems: 40,
          description: 'Ordered micro-steps executed natively at up to 300+ actions/min.',
          items: {
            type: 'object',
            required: ['op'],
            properties: {
              op: {
                type: 'string',
                enum: [
                  'click', 'double_click', 'right_click', 'hover', 'move',
                  'drag', 'scroll', 'type', 'key', 'hotkey',
                  'focus_app', 'open_url', 'wait_change', 'assert_ui', 'pause_ms',
                ],
              },
              element_id: { type: 'string', description: 'Stable UI element ID from skydive_observe (e.g. "e5").' },
              query: { type: 'string', description: 'Live fuzzy AX label match (e.g. "Search", "Send") if element_id is unknown.' },
              role: { type: 'string', description: 'Optional AX role filter for query (e.g. "Button", "TextField").' },
              x: { type: 'number', description: 'Logical screen X coordinate.' },
              y: { type: 'number', description: 'Logical screen Y coordinate.' },
              to_x: { type: 'number', description: 'Drag destination X.' },
              to_y: { type: 'number', description: 'Drag destination Y.' },
              to_element_id: { type: 'string', description: 'Drag destination element ID.' },
              text: { type: 'string', description: 'Text to type (auto clipboard-preserving paste for CJK/long text).' },
              clear_first: { type: 'boolean', description: 'Select-all + backspace before typing.' },
              paste: { type: 'boolean', description: 'Force instant clipboard-preserving Cmd+V paste.' },
              key: { type: 'string', description: 'Single key name (return, tab, escape, space, backspace, up/down/left/right, f1..f12).' },
              keys: { type: 'array', items: { type: 'string' }, description: 'Hotkey chord, e.g. ["cmd", "k"] or ["cmd", "shift", "p"].' },
              dx: { type: 'number', description: 'Horizontal scroll lines.' },
              dy: { type: 'number', description: 'Vertical scroll lines (negative = scroll down).' },
              app: { type: 'string', description: 'App name or bundle ID for focus_app.' },
              url: { type: 'string', description: 'URL or file path for open_url.' },
              timeout_ms: { type: 'integer', description: 'Max wait for wait_change (default 1400ms).' },
              settle_ms: { type: 'integer', description: 'Screen settle window after visual change (default 110ms).' },
              duration_ms: { type: 'integer', description: 'Duration for drag or pause_ms.' },
              expect_text: { type: 'string', description: 'Expected UI text/element for assert_ui guard.' },
              expect_absent: { type: 'boolean', description: 'Invert assert_ui to verify text/element disappeared.' },
              label: { type: 'string', description: 'Short badge shown next to the glowing AI cursor.' },
            },
          },
        },
        speed: {
          type: 'string',
          enum: ['fastest', 'default', 'careful'],
          description: '"fastest" (~27x, 22ms glide, default), "default" (~17x, 75ms glide), or "careful" (160ms glide).',
        },
        confirm_destructive: {
          type: 'boolean',
          description: 'Must be true only after user explicitly confirms a destructive action flagged by the safety gate.',
        },
        return_observe: {
          type: 'string',
          enum: ['delta', 'vision', 'none'],
          description: 'Post-batch observation included in the same response. Default: "delta".',
        },
      },
    },
  },
  {
    name: 'skydive_annotate',
    description:
      'Skydive "Teaching / Guide Mode": render live transparent click-through visual annotations directly on top of macOS (highlight boxes, pulsing circles, arrows, step callout pills, spotlight dimmer) without moving the user mouse or keyboard.',
    inputSchema: {
      type: 'object',
      properties: {
        clear: {
          type: 'boolean',
          description: 'Clear existing annotations (pass clear=true with no annotations to wipe overlay).',
        },
        annotations: {
          type: 'array',
          items: {
            type: 'object',
            required: ['kind'],
            properties: {
              kind: { type: 'string', enum: ['box', 'highlight', 'circle', 'arrow', 'label', 'spotlight'] },
              element_id: { type: 'string', description: 'Anchor overlay onto this element ID.' },
              x: { type: 'number' },
              y: { type: 'number' },
              w: { type: 'number' },
              h: { type: 'number' },
              from_x: { type: 'number' },
              from_y: { type: 'number' },
              to_x: { type: 'number' },
              to_y: { type: 'number' },
              text: { type: 'string', description: 'Floating instruction label.' },
              color: { type: 'string', enum: ['cyan', 'green', 'amber', 'red', 'purple'] },
              step_number: { type: 'integer', description: 'Optional step badge [1], [2]...' },
              ttl_ms: { type: 'integer', description: 'Auto-expire duration in ms (0 or omitted = persist until cleared).' },
            },
          },
        },
      },
    },
  },
  {
    name: 'skydive_stream_config',
    description:
      'Tune Agy Skydive live stream & safety parameters: ScreenCaptureKit FPS (5-30), JPEG resolution/quality, HUD pill & AI cursor visibility, "Your Mouse Wins" takeover threshold (px), and Double-Esc kill-switch window (ms).',
    inputSchema: {
      type: 'object',
      properties: {
        fps: { type: 'integer', minimum: 5, maximum: 30 },
        max_width: { type: 'integer', minimum: 640, maximum: 1920 },
        jpeg_quality: { type: 'number', minimum: 0.3, maximum: 0.95 },
        hud_visible: { type: 'boolean' },
        cursor_visible: { type: 'boolean' },
        mouse_takeover_px: { type: 'number', minimum: 6, maximum: 80 },
        double_esc_ms: { type: 'integer', minimum: 300, maximum: 2000 },
      },
    },
  },
  {
    name: 'skydive_voice',
    description:
      'Control Agy Skydive native zero-API-key macOS Speech voice input (zh-CN on-device Neural Engine). Users can also click the 🎤 button on the top HUD pill or press Option+Space globally to speak live captions straight into Antigravity.',
    inputSchema: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ['status', 'start', 'stop', 'cancel', 'toggle', 'request_permissions', 'history'],
          description: 'Voice control action (default "status").',
        },
        locale: {
          type: 'string',
          description: 'Speech locale (default "zh-CN", also supports "en-US", "zh-TW", "ja-JP").',
        },
        auto_send: {
          type: 'boolean',
          description: 'Auto-dispatch recognized speech directly into Antigravity chat (default true).',
        },
        silence_sec: {
          type: 'number',
          description: 'Silence duration in seconds before auto-sending (default 1.35, range 0.6..4.0).',
        },
      },
    },
  },
  {
    name: 'skydive_live_bridge',
    description:
      'Manage the optional Gemini Multimodal Live WebSocket streaming bridge that pipes ScreenCaptureKit live video frames directly into Gemini Live API for full-duplex real-time visual+voice computer control (requires GEMINI_API_KEY).',
    inputSchema: {
      type: 'object',
      properties: {
        action: { type: 'string', enum: ['status', 'start', 'stop'] },
        model: { type: 'string', description: 'Optional Gemini Live model ID (default gemini-2.5-flash-native-audio-preview).' },
        fps: { type: 'number', description: 'Frame upload rate to Gemini Live (default 2 FPS).' },
        goal: { type: 'string', description: 'Initial task prompt for the live session.' },
      },
    },
  },
];

// ─────────────────────────────────────────────────────────────────────────────
// Tool Execution Handlers
// ─────────────────────────────────────────────────────────────────────────────

async function handleToolCall(name, args = {}) {
  switch (name) {
    case 'skydive_status': {
      const res = await daemon.call('status', { action: args.action || 'check' });
      const lines = [
        `Agy Skydive v${res.version} (pid=${res.pid}, socket=${res.socket})`,
        res.action_note ? `Action: ${res.action_note}` : null,
        `Permissions: ScreenRecording=${res.permissions?.screen_recording ? 'OK' : 'MISSING'} | Accessibility=${res.permissions?.accessibility ? 'OK' : 'MISSING'}`,
        formatFrameDelta(res.stream),
        `Frontmost App: ${res.frontmost_app?.name || 'Unknown'} (${res.frontmost_app?.bundle_id || ''})`,
        `Safety: event_tap=${res.safety?.event_tap_active ? 'armed' : 'inactive'} | emergency_stopped=${res.safety?.emergency_stopped} | mouse_takeover=${res.safety?.mouse_takeover_px}px | 2xEsc=${res.safety?.double_esc_ms}ms`,
        res.voice ? `Voice (⌥Space / 🎤): listening=${res.voice.listening} | locale=${res.voice.locale} | mic=${res.voice.permissions?.microphone} | speech=${res.voice.permissions?.speech} | on_device=${res.voice.permissions?.on_device_supported}` : null,
        `Speed Telemetry: ${res.metrics?.total_actions || 0} actions in ${res.metrics?.total_batches || 0} batches | avg=${res.metrics?.avg_action_ms || 0}ms/action | effective_speedup=${res.metrics?.effective_speedup_x || 0}x vs legacy loop`,
        formatPermissionWarning(res.permissions),
      ].filter(Boolean);
      return { content: [{ type: 'text', text: lines.join('\n') }] };
    }

    case 'skydive_observe': {
      const res = await daemon.call('observe', args);
      const parts = [
        formatFrameDelta(res.frame_delta),
        formatUIDelta(res.ui, 'Active UI'),
      ];
      if (res.frame) {
        parts.push(
          `Frame: ${res.frame.width}x${res.frame.height} JPEG (${(res.frame.bytes / 1024).toFixed(1)}KB, encode=${res.frame.encodeMs}ms${res.frame.somCount ? `, SoM=${res.frame.somCount} tags` : ''}${res.frame.savedPath ? `, saved=${res.frame.savedPath}` : ''})`
        );
      }
      if (res.ocr?.length) {
        parts.push(`OCR (${res.ocr.length} lines):`);
        for (const item of res.ocr.slice(0, 50)) {
          const b = item.bounds;
          parts.push(`  "${item.text}" @(${b.x},${b.y} ${b.w}x${b.h})`);
        }
      }
      const permWarn = formatPermissionWarning(res.permissions);
      if (permWarn) parts.push(permWarn);

      const content = [{ type: 'text', text: parts.filter(Boolean).join('\n') }];
      if (res.frame?.jpegBase64) {
        content.push({ type: 'image', data: res.frame.jpegBase64, mimeType: 'image/jpeg' });
      }
      return { content };
    }

    case 'skydive_act': {
      const res = await daemon.call('act', args, 35000);
      const lines = [];
      if (res.needs_confirmation) {
        const g = res.needs_confirmation;
        lines.push(`[DESTRUCTIVE ACTION GATE] Paused before step #${g.stepIndex} (${g.op} "${g.targetLabel}").`);
        lines.push(`Reason: ${g.reason}`);
        lines.push(`Ask the user to confirm before re-calling skydive_act with confirm_destructive=true.`);
      } else if (res.interrupted_by_user) {
        lines.push(`[YOUR MOUSE WINS] Stopped after ${res.completed_steps}/${res.total_steps} steps (reason=${res.interrupt_reason}).`);
        lines.push(`Yield control to the user; if Double-Esc was pressed, call skydive_status(action="resume") after user approval.`);
      } else {
        lines.push(`Batch ${res.ok ? 'OK' : 'PARTIAL'}: ${res.completed_steps}/${res.total_steps} steps in ${res.telemetry?.batch_ms}ms (~${res.telemetry?.actions_per_min} actions/min, ${res.telemetry?.batch_speedup_x}x vs legacy loop)`);
      }

      if (res.steps?.length) {
        for (const st of res.steps) {
          const xy = st.x != null ? ` @(${Math.round(st.x)},${Math.round(st.y)})` : '';
          lines.push(`  #${st.index} ${st.ok ? 'OK' : 'FAIL'} ${st.op} ${st.target || ''}${xy} [${st.elapsedMs}ms]${st.note ? ` — ${st.note}` : ''}`);
        }
      }
      if (res.frame_delta) lines.push(formatFrameDelta(res.frame_delta));
      if (res.post_ui_delta) lines.push(formatUIDelta(res.post_ui_delta, 'Post-Action Delta'));

      const content = [{ type: 'text', text: lines.join('\n') }];
      if (res.post_frame?.jpegBase64) {
        content.push({ type: 'image', data: res.post_frame.jpegBase64, mimeType: 'image/jpeg' });
      }
      return { content };
    }

    case 'skydive_annotate': {
      const res = await daemon.call('annotate', args);
      const text = res.cleared
        ? 'Cleared all Skydive screen annotations.'
        : `Rendered ${res.rendered} live overlay annotation(s) (cleared_previous=${res.cleared_previous}).`;
      return { content: [{ type: 'text', text }] };
    }

    case 'skydive_stream_config': {
      const res = await daemon.call('config', args);
      return { content: [{ type: 'text', text: `Updated Agy Skydive config:\n${JSON.stringify(res.config, null, 2)}` }] };
    }

    case 'skydive_voice': {
      const res = await daemon.call('voice', args);
      const v = res.voice || {};
      const p = v.permissions || {};
      const lines = [
        `Agy Skydive Native Voice (${res.action_note || 'ok'})`,
        `Hotkey: Option+Space (⌥Space) globally or click 🎤 on the top HUD pill | Esc cancels`,
        `State: listening=${v.listening} | locale=${v.locale} | on_device=${p.on_device_supported} | auto_send=${v.auto_send_to_antigravity} | silence=${v.silence_timeout_sec}s`,
        `Permissions: Microphone=${p.microphone} | SpeechRecognition=${p.speech}`,
        v.last_error ? `Last Error: ${v.last_error}` : null,
        v.last_transcript ? `Last Transcript: "${v.last_transcript}"` : null,
      ].filter(Boolean);
      if (res.history?.length) {
        lines.push(`Recent Voice History (${res.history.length}):`);
        for (const h of res.history) lines.push(`  - "${h.text}" (sent=${h.auto_sent})`);
      }
      return { content: [{ type: 'text', text: lines.join('\n') }] };
    }

    case 'skydive_live_bridge': {
      const action = args.action || 'status';
      if (action === 'stop') {
        if (liveBridgeProc) {
          liveBridgeProc.kill('SIGTERM');
          liveBridgeProc = null;
        }
        liveBridgeState = { running: false, pid: null, startedAt: null, lastLog: 'Stopped by user' };
        return { content: [{ type: 'text', text: 'Gemini Live bridge stopped.' }] };
      }
      if (action === 'start') {
        if (!process.env.GEMINI_API_KEY) {
          return {
            content: [{
              type: 'text',
              text: 'GEMINI_API_KEY is not set in the MCP environment. Set GEMINI_API_KEY to use Gemini Multimodal Live streaming, or keep using Antigravity natively via skydive_observe / skydive_act (no extra API key needed!).',
            }],
          };
        }
        if (liveBridgeProc) {
          return { content: [{ type: 'text', text: `Gemini Live bridge already running (pid=${liveBridgeState.pid}).` }] };
        }
        const bridgeArgs = [LIVE_BRIDGE_SCRIPT, '--socket', SOCKET_PATH];
        if (args.model) bridgeArgs.push('--model', args.model);
        if (args.fps) bridgeArgs.push('--fps', String(args.fps));
        if (args.goal) bridgeArgs.push('--goal', args.goal);

        const proc = spawn(process.execPath, bridgeArgs, { env: process.env, stdio: ['ignore', 'pipe', 'pipe'] });
        liveBridgeProc = proc;
        liveBridgeState = { running: true, pid: proc.pid, startedAt: new Date().toISOString(), lastLog: 'Starting...' };
        proc.stdout.on('data', (d) => { liveBridgeState.lastLog = String(d).trim().slice(-300); });
        proc.stderr.on('data', (d) => { liveBridgeState.lastLog = String(d).trim().slice(-300); });
        proc.on('exit', (code) => {
          liveBridgeProc = null;
          liveBridgeState.running = false;
          liveBridgeState.lastLog = `Exited with code ${code}`;
        });
        return { content: [{ type: 'text', text: `Started Gemini Live bridge (pid=${proc.pid}).` }] };
      }
      return { content: [{ type: 'text', text: `Gemini Live Bridge status:\n${JSON.stringify(liveBridgeState, null, 2)}` }] };
    }

    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// MCP JSON-RPC 2.0 Stdio Transport (Newline-Delimited Spec)
// ─────────────────────────────────────────────────────────────────────────────

function sendMessage(msg) {
  process.stdout.write(JSON.stringify(msg) + '\n');
}

async function handleRpc(req) {
  const { id, method, params } = req;
  if (method === 'notifications/initialized' || method === 'notifications/cancelled') {
    return;
  }

  try {
    if (method === 'initialize') {
      const protocolVersion = params?.protocolVersion || '2024-11-05';
      sendMessage({
        jsonrpc: '2.0',
        id,
        result: {
          protocolVersion,
          capabilities: { tools: {} },
          serverInfo: SERVER_INFO,
        },
      });
      return;
    }

    if (method === 'ping') {
      sendMessage({ jsonrpc: '2.0', id, result: {} });
      return;
    }

    if (method === 'tools/list') {
      sendMessage({ jsonrpc: '2.0', id, result: { tools: TOOLS } });
      return;
    }

    if (method === 'tools/call') {
      const result = await handleToolCall(params?.name, params?.arguments || {});
      sendMessage({ jsonrpc: '2.0', id, result });
      return;
    }

    if (id !== undefined) {
      sendMessage({
        jsonrpc: '2.0',
        id,
        error: { code: -32601, message: `Method not found: ${method}` },
      });
    }
  } catch (err) {
    if (id !== undefined) {
      if (method === 'tools/call') {
        sendMessage({
          jsonrpc: '2.0',
          id,
          result: {
            isError: true,
            content: [{ type: 'text', text: `agy-skydive error: ${err?.message || String(err)}` }],
          },
        });
      } else {
        sendMessage({
          jsonrpc: '2.0',
          id,
          error: { code: -32000, message: err?.message || String(err) },
        });
      }
    }
  }
}

let stdinBuf = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => {
  stdinBuf += chunk;
  let nl;
  while ((nl = stdinBuf.indexOf('\n')) !== -1) {
    const line = stdinBuf.slice(0, nl).trim();
    stdinBuf = stdinBuf.slice(nl + 1);
    if (!line || line.startsWith('Content-Length:')) continue;
    try {
      const parsed = JSON.parse(line);
      handleRpc(parsed);
    } catch {
      // ignore partial/non-JSON framing headers
    }
  }
});

process.on('SIGTERM', () => {
  if (liveBridgeProc) liveBridgeProc.kill('SIGTERM');
  process.exit(0);
});
process.on('SIGINT', () => {
  if (liveBridgeProc) liveBridgeProc.kill('SIGTERM');
  process.exit(0);
});
