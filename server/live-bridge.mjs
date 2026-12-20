#!/usr/bin/env node
/**
 * Optional Gemini Multimodal Live Streaming Bridge for agy-skydive.
 * Connects the native `skydive-daemon` continuous ScreenCaptureKit stream directly to
 * Gemini Multimodal Live WebSocket API (Node 22 native global WebSocket) with tool calling
 * into `skydive_act` and `skydive_annotate` for continuous real-time video-driven control.
 */

import net from 'node:net';

function parseArgs(argv) {
  const out = {
    socket: `/tmp/agy-skydive-${process.getuid?.() ?? 0}.sock`,
    model: 'models/gemini-2.5-flash-native-audio-preview',
    fps: 2,
    goal: '',
  };
  for (let i = 2; i < argv.length; i++) {
    if (argv[i] === '--socket' && argv[i + 1]) out.socket = argv[++i];
    else if (argv[i] === '--model' && argv[i + 1]) out.model = argv[++i];
    else if (argv[i] === '--fps' && argv[i + 1]) out.fps = Math.max(0.5, Math.min(5, Number(argv[++i]) || 2));
    else if (argv[i] === '--goal' && argv[i + 1]) out.goal = argv[++i];
  }
  return out;
}

function rpcDaemon(socketPath, method, params = {}) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection(socketPath);
    let buf = '';
    const id = `lb_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
    sock.setEncoding('utf8');
    sock.once('connect', () => {
      sock.write(JSON.stringify({ id, method, params }) + '\n');
    });
    sock.on('data', (chunk) => {
      buf += chunk;
      const nl = buf.indexOf('\n');
      if (nl !== -1) {
        const line = buf.slice(0, nl).trim();
        sock.end();
        try {
          const msg = JSON.parse(line);
          if (msg.ok) resolve(msg.result);
          else reject(new Error(msg.error || 'daemon error'));
        } catch (e) {
          reject(e);
        }
      }
    });
    sock.once('error', reject);
  });
}

async function main() {
  const cfg = parseArgs(process.argv);
  const apiKey = process.env.GEMINI_API_KEY;
  if (!apiKey) {
    console.error('[skydive-live] GEMINI_API_KEY is required.');
    process.exit(1);
  }

  const endpoint =
    `wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=${encodeURIComponent(apiKey)}`;

  console.log(`[skydive-live] Connecting to Gemini Live (${cfg.model}) at ${cfg.fps} FPS...`);
  const ws = new WebSocket(endpoint);
  let frameTimer = null;

  ws.addEventListener('open', () => {
    console.log('[skydive-live] WebSocket connected. Sending session setup...');
    ws.send(JSON.stringify({
      setup: {
        model: cfg.model.startsWith('models/') ? cfg.model : `models/${cfg.model}`,
        generationConfig: { responseModalities: ['TEXT'] },
        systemInstruction: {
          parts: [{
            text: 'You are Agy Skydive, a real-time macOS computer-use agent receiving a continuous live desktop video stream. Batch related actions into skydive_act calls for maximum speed, use skydive_annotate for visual guidance, and immediately stop if the user takes over the mouse.',
          }],
        },
        tools: [{
          functionDeclarations: [
            {
              name: 'skydive_act',
              description: 'Execute a high-speed batch of macOS desktop actions.',
              parameters: {
                type: 'OBJECT',
                properties: {
                  steps: { type: 'ARRAY', items: { type: 'OBJECT' } },
                  speed: { type: 'STRING' },
                },
                required: ['steps'],
              },
            },
            {
              name: 'skydive_annotate',
              description: 'Draw non-intrusive visual teaching annotations on screen.',
              parameters: {
                type: 'OBJECT',
                properties: {
                  clear: { type: 'BOOLEAN' },
                  annotations: { type: 'ARRAY', items: { type: 'OBJECT' } },
                },
              },
            },
          ],
        }],
      },
    }));

    if (cfg.goal) {
      setTimeout(() => {
        ws.send(JSON.stringify({
          clientContent: {
            turns: [{ role: 'user', parts: [{ text: cfg.goal }] }],
            turnComplete: true,
          },
        }));
      }, 300);
    }

    // Stream downscaled hot JPEG frames from ScreenCaptureKit ring buffer
    const intervalMs = Math.round(1000 / cfg.fps);
    frameTimer = setInterval(async () => {
      if (ws.readyState !== WebSocket.OPEN) return;
      try {
        const obs = await rpcDaemon(cfg.socket, 'observe', {
          mode: 'vision',
          max_width: 1024,
          jpeg_quality: 0.62,
          include_base64: true,
        });
        if (obs?.frame?.jpegBase64) {
          ws.send(JSON.stringify({
            realtimeInput: {
              mediaChunks: [{ mimeType: 'image/jpeg', data: obs.frame.jpegBase64 }],
            },
          }));
        }
      } catch (err) {
        console.error('[skydive-live] Frame pump error:', err.message);
      }
    }, intervalMs);
  });

  ws.addEventListener('message', async (event) => {
    try {
      const raw = typeof event.data === 'string' ? event.data : Buffer.from(await event.data.arrayBuffer()).toString('utf8');
      const msg = JSON.parse(raw);

      if (msg.toolCall?.functionCalls?.length) {
        const functionResponses = [];
        for (const fc of msg.toolCall.functionCalls) {
          const method = fc.name === 'skydive_annotate' ? 'annotate' : 'act';
          try {
            const res = await rpcDaemon(cfg.socket, method, fc.args || {});
            functionResponses.push({ id: fc.id, name: fc.name, response: { result: res } });
          } catch (e) {
            functionResponses.push({ id: fc.id, name: fc.name, response: { error: e.message } });
          }
        }
        ws.send(JSON.stringify({ toolResponse: { functionResponses } }));
      }

      const textParts = msg.serverContent?.modelTurn?.parts?.map((p) => p.text).filter(Boolean);
      if (textParts?.length) {
        console.log('[skydive-live] Model:', textParts.join(''));
      }
    } catch (err) {
      console.error('[skydive-live] Parse error:', err.message);
    }
  });

  ws.addEventListener('close', (ev) => {
    if (frameTimer) clearInterval(frameTimer);
    console.log(`[skydive-live] Closed (${ev.code} ${ev.reason || ''})`);
    process.exit(0);
  });

  ws.addEventListener('error', (err) => {
    console.error('[skydive-live] Error:', err?.message || err);
  });
}

main().catch((err) => {
  console.error('[skydive-live] Fatal:', err);
  process.exit(1);
});
