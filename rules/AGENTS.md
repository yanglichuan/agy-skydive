# Agy Skydive — Real-Time macOS Computer-Use Rules (27× Speedup Discipline)

When controlling or guiding native macOS desktop applications with `agy-skydive_skydive`:

1. **Never fall back to 1-action-per-turn screenshot loops.** Always batch contiguous deterministic micro-steps (e.g., `focus_app -> hotkey -> type -> key(return) -> wait_change -> click`) into ONE `skydive_act` call with `speed: "fastest"` (default). Each `skydive_act` call automatically detects UI settlement via the live ScreenCaptureKit ring buffer and returns the post-action AXUI delta in the same response.
2. **Prefer `skydive_observe(mode="delta")` over blind full screenshots.** Semantic AXUI deltas cost ~1 KB of text (~30ms, zero vision TTFT cliff). Request `mode: "vision"` (with `som: true`) or `mode: "crop"` only on initial spatial orientation, canvas/media/non-AX windows, or when visual verification is needed.
3. **Use event-driven `wait_change` and speculative `assert_ui` instead of fixed sleeps.** Never chain long `pause_ms` waits when `wait_change` wakes the millisecond ScreenCaptureKit detects the screen has settled.
4. **Respect Skydive safety invariants unconditionally:**
   - **Your Mouse Wins:** If `skydive_act` reports `interrupted_by_user: true`, immediately stop acting and ask the user how to proceed.
   - **Double-Esc Kill Switch:** Never call `skydive_status(action="resume")` unless the user explicitly tells you to resume.
   - **Destructive Action Gate:** When `needs_confirmation` is returned, clearly explain the flagged action to the user and only pass `confirm_destructive: true` after explicit confirmation.
5. **Offer Teaching / Guide Mode when helpful:** When the user asks "how do I..." or wants guidance without handing over cursor control, use `skydive_annotate` (`spotlight`, `circle`, `arrow`, `label`) to highlight steps directly on their macOS screen.
