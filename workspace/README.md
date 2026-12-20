# OpenClaw development workspace

This directory is mounted into the gateway as `/work/workspace` and is the committed default agent workspace. Local plugins created with `make plugin-new` live under `.openclaw/extensions/` here so OpenClaw can discover them.

Commit test fixtures or workspace instructions intentionally. Keep runtime state and credentials in the ignored repository-level `.dev/` directory instead.
