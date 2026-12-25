# Display UI Flow Verification Playbook

Expected UI state: `{{expected_state}}`
Scheduled inputs: `{{inputs}}`

1. Call `ra8_capture_display` (or read `ra8://display/frame.png`) to inspect the initial LCD/e-ink framebuffer.
2. If `{{inputs}}` are provided, inject the touch/button events via `ra8_hardware_mutate` and advance bounded virtual time using `ra8_run`.
3. Capture the updated framebuffer with `ra8_capture_display` and compare visually against `{{expected_state}}`.
4. Report whether the rendered frame matches expectations and include any console or peripheral anomalies.
