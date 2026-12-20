---
name: skydive
description: Real-time macOS computer-use & visual teaching workflow powered by Agy Skydive (27x faster than screenshot-loop agents via continuous ScreenCaptureKit streaming, AXUI semantic delta maps, batched action pipelines, live screen overlays, and Your-Mouse-Wins safety).
---

# Agy Skydive Operating Workflow

Agy Skydive implements OpenAI Skydive's real-time desktop-control principles natively on macOS inside Antigravity (`agy`):

- **Continuous Hot Frame Stream (`ScreenCaptureKit` `SCStream` at 20 FPS):** Frames stay hot in RAM (0ms cold-start capture) with `<0.4ms` 16×16 tile perceptual delta tracking.
- **Hybrid Grounding (AXUI Semantic Delta + On-Demand SoM Vision):** Compact text UI maps (`e1..eN`) eliminate vision-token bloat and TTFT spikes; pull hot JPEG frames (`mode: "vision"` / `"crop"`, optional `som: true` or Apple Vision `ocr: true`) only when visual context matters.
- **27× Batched Action Pipeline (`skydive_act`):** Executes entire deterministic chains in ONE native call with event-driven `wait_change` settle detection and `assert_ui` speculative guards.
- **Native Overlay & Teaching Mode (`skydive_annotate`):** Glowing AI cursor, click ripples, floating Stop pill, and click-through screen annotations (`spotlight`, `box`, `circle`, `arrow`, `label`) excluded from capture (`sharingType = .none`).
- **Safety First:** Global `CGEventTap` enforces **"Your Mouse Wins"** (moving mouse or typing interrupts in `<2ms`), **Double-Esc** emergency stop, and a **Destructive Action Gate**.

## Step 1: Preflight Check

Call `skydive_status()` once at the start of a desktop task.
- If `ScreenRecording` or `Accessibility` is `MISSING`, tell the user clearly and offer to call `skydive_status(action="open_permissions")` so they can grant access to `AgySkydiveDaemon.app` in **System Settings → Privacy & Security**.
- Never try to bypass macOS TCC permissions.

## Step 2: Observe Fast (`skydive_observe`)

1. Start with `skydive_observe(mode="delta")` (or `mode="full_ui"` on first look at a new window).
2. If the app is canvas/media/game-heavy or has few AX elements, call `skydive_observe(mode="vision", som=true)` or add `ocr=true`.
3. For tiny icons or dense toolbars, zoom in with `skydive_observe(mode="crop", element_id="e12")` or `crop: [x, y, w, h]`.

## Step 3: Batch for 17×–27× Speed (`skydive_act`)

Combine consecutive deterministic actions into a single `steps` array:

```json
{
  "speed": "fastest",
  "return_observe": "delta",
  "steps": [
    { "op": "focus_app", "app": "Notes" },
    { "op": "wait_change", "timeout_ms": 800, "settle_ms": 90 },
    { "op": "hotkey", "keys": ["cmd", "n"], "label": "New Note" },
    { "op": "wait_change", "timeout_ms": 600, "settle_ms": 80 },
    { "op": "type", "text": "Skydive Meeting Summary\n", "label": "Title" },
    { "op": "assert_ui", "expect_text": "Skydive Meeting Summary" }
  ]
}
```

### Best Practices
- Target elements by `element_id` (`"e5"`) or live fuzzy `query` (`"Send"`, optional `role: "Button"`) rather than fragile raw coordinates whenever possible.
- Insert `wait_change` after actions that trigger window transitions, dialogs, or page loads — it returns the moment the live ScreenCaptureKit stream settles.
- Insert `assert_ui` before irreversible or branch-dependent steps inside a long batch so unexpected UI states abort cleanly without clicking the wrong button.

## Step 4: Teaching / Guide Mode (`skydive_annotate`)

When the user wants instructions instead of autonomous clicking:
1. Call `skydive_observe(mode="full_ui")` to locate target controls.
2. Call `skydive_annotate(clear=true, annotations=[...])` using `spotlight`, `circle`, `arrow`, and `label` with `step_number` and `ttl_ms`.
3. Clean up overlays with `skydive_annotate(clear=true)` when done.

## Step 5: Safety & Interrupts

- **`interrupted_by_user: true`:** The user moved the physical mouse, typed, clicked Stop, or pressed `Esc` twice. Stop immediately and ask how they want to proceed.
- **`needs_confirmation`:** A high-risk target (Delete, Pay, Send, `rm -rf`, etc.) tripped the destructive gate. Explain what will happen and only re-run with `confirm_destructive: true` after explicit user confirmation.
- **Double-Esc lock:** After user confirms resuming, call `skydive_status(action="resume")`.

## Optional: Gemini Multimodal Live Streaming Bridge

If the user has `GEMINI_API_KEY` set and wants continuous real-time video streaming directly to Gemini Live API, use `skydive_live_bridge(action="start", fps=2, goal="...")`.
