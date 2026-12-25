# Firmware Regression Bisect Playbook

Candidate ELF: `{{candidate_elf}}`

1. Call `ra8_session_info` to verify the recorded baseline timeline, branch DAG, and checkpoint span.
2. Call `ra8_regression_compare` against `{{candidate_elf}}` in isolated RAM to locate the exact first diverging checkpoint, PC, and `state_digest`.
3. Call `ra8_history_diff` at the diverging checkpoint to inspect changed registers, memory ranges, and peripheral state.
4. Call `ra8_disasm_or_decomp` at the diverging PC and report the exact behavioral regression.
