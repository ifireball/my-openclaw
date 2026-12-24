#!/usr/bin/env python3
"""Smoke-test Forgejo MCP from the running OpenClaw Gateway container."""

from __future__ import annotations

import json
import os
import selectors
import subprocess
import sys

CONTAINER = os.environ.get("OPENCLAW_CONTAINER_NAME", "openclaw-plugin-dev")
SERVER_URL = "http://127.0.0.1:3000"
BINARY = "/work/.dev/bin/forgejo-mcp"


def main() -> int:
    process = subprocess.Popen(
        [
            "podman", "exec", "-i", "--env", f"FORGEJOMCP_SERVER={SERVER_URL}",
            CONTAINER, BINARY, "stdio",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)

    def send(message: dict) -> None:
        assert process.stdin is not None
        process.stdin.write(json.dumps(message) + "\n")
        process.stdin.flush()

    def receive() -> dict:
        if not selector.select(15):
            raise TimeoutError("Forgejo MCP did not respond within 15 seconds")
        assert process.stdout is not None
        line = process.stdout.readline()
        if not line:
            raise RuntimeError("Forgejo MCP closed its output before responding")
        return json.loads(line)

    try:
        send(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {},
                    "clientInfo": {"name": "local-smoke-test", "version": "1"},
                },
            }
        )
        initialize = receive()
        if "error" in initialize:
            raise RuntimeError("Forgejo MCP initialization failed")

        send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
        send(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "list_my_repositories", "arguments": {"limit": 5}},
            }
        )
        response = receive()
        result = response.get("result", {})
        if "error" in response or result.get("isError"):
            raise RuntimeError("Forgejo MCP authenticated repository-list request failed")

        print("Forgejo MCP initialized and authenticated repository-list request succeeded.")
        return 0
    finally:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)
        selector.close()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"Forgejo MCP probe failed: {error}", file=sys.stderr)
        raise SystemExit(1)
