# Security backports

Applied to the pinned upstream sources when `ZIOS_BACKPORTS=1` (always on for CI push builds).

| File | Change |
|---|---|
| `zephyr/v2.3.0-sec.2.patch` | zephyr v2.3.0 (`67c5f53b`) to zephyr-backports v2.3.0-sec.2 (`8c6a1202`). SB-001..010, SB-015..034. |
| `zephyr-cpp/v2.3.0-sec.1.patch` | zephyr-cpp `4a99272f` to zephyr-backports v2.3.0-sec.1 (`3a2ee602`). SB-011..014. |

The RandomX submodule bump in sec.2 is not included. The wallet never computes RandomX hashes.
