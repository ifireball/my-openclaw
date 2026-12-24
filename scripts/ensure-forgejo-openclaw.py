#!/usr/bin/env python3
"""Ensure the local Forgejo OpenClaw service account and MCP PAT exist.

The PAT is written only to ignored .dev/forgejo-mcp.env. Its value is never
printed. stdout is reserved for a single status word consumed by Makefile.
"""

from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEV = ROOT / ".dev"
ADMIN_ENV = DEV / "forgejo.env"
MCP_ENV = DEV / "forgejo-mcp.env"
FORGEJO_URL = "http://127.0.0.1:3000"
FORGEJO_CONTAINER = os.environ.get("FORGEJO_CONTAINER_NAME", "forgejo-plugin-dev")
OPENCLAW_CONTAINER = os.environ.get("CONTAINER_NAME", "openclaw-plugin-dev")
SERVICE_USER = "openclaw"
SERVICE_EMAIL = "openclaw@localhost"
TOKEN_NAME = "openclaw-mcp"
TOKEN_SCOPES = ["all"]


def read_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.exists():
        return values
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key] = value
    return values


def admin_headers() -> dict[str, str]:
    values = read_env(ADMIN_ENV)
    password = values.get("FORGEJO_ADMIN_PASSWORD")
    if not password:
        raise RuntimeError(f"{ADMIN_ENV} has no FORGEJO_ADMIN_PASSWORD")
    encoded = base64.b64encode(f"forgejo-admin:{password}".encode()).decode()
    return {"Authorization": f"Basic {encoded}"}


def api_request(
    method: str,
    path: str,
    *,
    headers: dict[str, str] | None = None,
    body: dict | None = None,
) -> object:
    request_headers = {"Accept": "application/json", **(headers or {})}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        request_headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        FORGEJO_URL + "/api/v1" + path,
        data=data,
        headers=request_headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            payload = response.read()
            if not payload:
                return None
            return json.loads(payload)
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")
        raise RuntimeError(f"Forgejo API {method} {path} failed ({exc.code}): {detail}") from exc


def list_users() -> list[dict]:
    users = api_request("GET", "/admin/users?limit=50", headers=admin_headers())
    if not isinstance(users, list):
        raise RuntimeError("Forgejo returned an unexpected admin user list")
    return users


def ensure_service_user() -> bool:
    changed = False
    user = next((u for u in list_users() if u.get("login") == SERVICE_USER), None)
    if user is None:
        command = [
            "podman", "exec", FORGEJO_CONTAINER, "forgejo", "admin", "user", "create",
            "--username", SERVICE_USER,
            "--email", SERVICE_EMAIL,
            "--random-password",
            "--must-change-password=false",
            "--admin",
        ]
        result = subprocess.run(command, text=True, capture_output=True)
        if result.returncode != 0:
            raise RuntimeError("Could not create the Forgejo openclaw account: " + result.stderr.strip())
        changed = True
        user = next((u for u in list_users() if u.get("login") == SERVICE_USER), None)
        if user is None:
            raise RuntimeError("Forgejo reported creating openclaw, but the account is not visible")

    updates: dict[str, bool] = {}
    if not user.get("is_admin"):
        updates["admin"] = True
    if not user.get("active", True):
        updates["active"] = True
    if updates:
        api_request(
            "PATCH",
            "/admin/users/" + urllib.parse.quote(SERVICE_USER, safe=""),
            headers=admin_headers(),
            body=updates,
        )
        changed = True
    return changed


def list_service_tokens() -> list[dict]:
    tokens = api_request(
        "GET",
        f"/admin/users/{urllib.parse.quote(SERVICE_USER, safe='')}/tokens?limit=50",
        headers=admin_headers(),
    )
    if not isinstance(tokens, list):
        raise RuntimeError("Forgejo returned an unexpected access-token list")
    return tokens


def delete_managed_tokens(tokens: list[dict]) -> None:
    for token in tokens:
        if token.get("name") == TOKEN_NAME and token.get("id") is not None:
            api_request(
                "DELETE",
                f"/admin/users/{urllib.parse.quote(SERVICE_USER, safe='')}/tokens/{token['id']}",
                headers=admin_headers(),
            )


def token_identity(token: str) -> tuple[bool, bool]:
    """Return (valid for service user, has the stable all-scopes token record)."""
    try:
        user = api_request(
            "GET", "/user", headers={"Authorization": f"token {token}"}
        )
    except RuntimeError:
        return False, False
    if not isinstance(user, dict) or user.get("login") != SERVICE_USER:
        return False, False
    records = list_service_tokens()
    managed = [item for item in records if item.get("name") == TOKEN_NAME]
    return True, len(managed) == 1 and "all" in managed[0].get("scopes", [])


def create_token() -> str:
    result = subprocess.run(
        [
            "podman", "exec", FORGEJO_CONTAINER, "forgejo", "admin", "user",
            "generate-access-token",
            "--username", SERVICE_USER,
            "--token-name", TOKEN_NAME,
            "--scopes", "all",
            "--raw",
        ],
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        raise RuntimeError("Could not create the Forgejo MCP PAT: " + result.stderr.strip())
    token = result.stdout.strip()
    if not token or "\n" in token:
        raise RuntimeError("Forgejo returned an invalid access token")
    return token


def write_token_file(token: str) -> None:
    DEV.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(DEV, 0o700)
    fd, temp_name = tempfile.mkstemp(prefix=".forgejo-mcp.", dir=DEV, text=True)
    try:
        with os.fdopen(fd, "w") as temp_file:
            os.fchmod(temp_file.fileno(), 0o600)
            temp_file.write(f"FORGEJOMCP_TOKEN={token}\n")
            temp_file.flush()
            os.fsync(temp_file.fileno())
        os.replace(temp_name, MCP_ENV)
        os.chmod(MCP_ENV, 0o600)
    finally:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass


def gateway_has_token(token: str) -> bool:
    result = subprocess.run(
        ["podman", "inspect", OPENCLAW_CONTAINER],
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        return True  # No container to refresh.
    try:
        details = json.loads(result.stdout)[0]
        environment = details.get("Config", {}).get("Env", [])
    except (json.JSONDecodeError, IndexError, TypeError):
        return False
    current = next(
        (entry.split("=", 1)[1] for entry in environment if entry.startswith("FORGEJOMCP_TOKEN=")),
        None,
    )
    return current == token


def main() -> int:
    account_changed = ensure_service_user()
    old_token = read_env(MCP_ENV).get("FORGEJOMCP_TOKEN", "")
    records = list_service_tokens()
    valid = False
    if old_token:
        valid, full_scopes = token_identity(old_token)
        valid = valid and full_scopes

    token_changed = False
    if valid:
        token = old_token
    else:
        delete_managed_tokens(records)
        token = create_token()
        valid, full_scopes = token_identity(token)
        if not valid or not full_scopes:
            delete_managed_tokens(list_service_tokens())
            raise RuntimeError("The generated PAT did not validate as the expected all-scopes openclaw token")
        write_token_file(token)
        token_changed = token != old_token

    # A running Gateway retains the environment from container creation. Ask
    # Make to recreate it if the token changed or its environment is stale.
    changed = token_changed or account_changed or not gateway_has_token(token)
    print("changed" if changed else "unchanged")
    print(
        "Forgejo openclaw account and all-scopes MCP PAT are ready.",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"Forgejo OpenClaw bootstrap failed: {error}", file=sys.stderr)
        raise SystemExit(1)
