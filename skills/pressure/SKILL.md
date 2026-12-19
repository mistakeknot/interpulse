---
name: pressure
description: Deprecated compatibility shim redirecting to interstat:aleph-cost (pressure mode) — session context pressure dashboard.
---

# Interpulse Pressure (Compatibility Shim)

> **Deprecated:** `interpulse:pressure` has been consolidated into **`interstat:aleph-cost`** (`pressure` mode). Load and follow `interstat:aleph-cost` instead. Interpulse hooks remain active in this plugin.

## Minimal Inline Fallback

Read `/tmp/interpulse-${SESSION_ID}.json` (if absent, report no interpulse data), render pressure & estimated token thresholds (Yellow ≥60 / ≥150k, Orange ≥90 / ≥180k, Red ≥120 / ≥200k), and surface the higher severity warning.
