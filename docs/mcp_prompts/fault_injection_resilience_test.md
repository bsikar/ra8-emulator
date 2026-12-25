# Fault Injection Resilience Test Playbook

Target peripheral: `{{peripheral}}`
Fault mode: `{{fault_mode}}`

1. Capture baseline health with `ra8_session_info` and `ra8_inspect_system` (`kind: "periph"`, `block: "{{peripheral}}"`).
2. Run a non-destructive speculative fault probe using `ra8_speculate_probe` with peripheral `{{peripheral}}` fault mode `{{fault_mode}}` inside an isolated CoW shadow.
3. Inspect the returned stop reason, fault report, UART delta, and state diff to verify whether firmware recovered cleanly without corrupting live state.
4. Report recovery latency, error handling gaps, and recommended hardening.
