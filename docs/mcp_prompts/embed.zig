//! Embedded MCP debugging playbook markdown templates (`docs/mcp_prompts/*.md`).
pub const triage_hardfault = @embedFile("triage_hardfault.md");
pub const debug_dual_core_deadlock = @embedFile("debug_dual_core_deadlock.md");
pub const investigate_mpu_module_fault = @embedFile("investigate_mpu_module_fault.md");
pub const bisect_firmware_regression = @embedFile("bisect_firmware_regression.md");
pub const verify_display_ui_flow = @embedFile("verify_display_ui_flow.md");
pub const fault_injection_resilience_test = @embedFile("fault_injection_resilience_test.md");
