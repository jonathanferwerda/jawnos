# Agent-write MCP server

Zed's native `edit_file` and `write_file` tools resolve through the project
snapshot, which excludes gitignored trees, and Zed has no pre-write hook that
could reroute them through `scripts/agent_write.pl`. The closest deterministic
setup is a small stdio MCP server that exposes the same worktree-aware write
path as MCP tools, plus an agent profile that disables the native file tools
and enables only those MCP tools.

## What the server offers

`scripts/agent_write_mcp.pl` is a standalone, line-delimited JSON-RPC 2.0
server over stdin/stdout (UTF-8). It needs only core Perl modules and runs
`scripts/agent_write.pl` next to itself with `IPC::Open3` (list form, no
shell), always passing `--json` and cwd = the repo root above `scripts/`.

Tools:

- `jawnos_write` — arguments `path` (required), `content` (required), `test`,
  `dry_run`, `expect_sha256`. Writes a whole file exactly like
  `agent_write.pl PATH` with content on stdin.
- `jawnos_patch` — arguments `path` (required), plus exactly one of `edits`
  (non-empty array of `{old, new, all?}`) or `diff` (non-empty unified diff
  string), plus optional `test`, `dry_run`, `expect_sha256`. Patches an existing
  file like `--patch` / `--diff`.

Each tool result's text is the tool's JSON object (or stderr on a crash):
`ok`, `files` (with `path`, `display`, `rel`, `sha256`, `hunks`), `tests`,
`help`, `hints`, `test`, `diff`. A refusal or non-zero exit from
`agent_write.pl` is returned as a tool result with `isError: true` and JSON
`{"ok":false,"error":"..."}` on stdout; it is not a JSON-RPC error. Bad
arguments and an unknown tool are JSON-RPC `-32602`. There is no
authentication: the server is local stdio only, never executes a
model-supplied command, and treats path and content as data.

## Zed configuration

Point the context server at the absolute path of this repo's script (replace
the placeholder; it must be the real checkout path, not a template). Add to
`~/.config/zed/settings.json`:

```json
{
  "context_servers": {
    "jawnos-write": {
      "command": "perl",
      "args": ["/absolute/path/to/jawnos/scripts/agent_write_mcp.pl"]
    }
  }
}
```

Then define a profile that disables the native file editors and enables only
the MCP tools (name the built-in tools exactly as your Zed version lists them;
`edit_file` and `write_file` are the ones to turn off):

```json
{
  "agent": {
    "profiles": {
      "jawnos-write": {
        "name": "JawnOS Write",
        "tools": {
          "edit_file": false,
          "write_file": false,
          "read_file": true,
          "grep": true,
          "find_path": true,
          "list_directory": true,
          "diagnostics": true,
          "terminal": true
        },
        "enable_all_context_servers": false,
        "context_servers": {
          "jawnos-write": {
            "tools": {
              "jawnos_write": true,
              "jawnos_patch": true
            }
          }
        }
      }
    },
    "default_profile": "jawnos-write"
  }
}
```

Optionally allow the MCP tools explicitly through tool permissions:

```json
{
  "agent": {
    "tool_permissions": {
      "tools": {
        "mcp:jawnos-write:jawnos_write": { "default": "allow" },
        "mcp:jawnos-write:jawnos_patch": { "default": "allow" }
      }
    }
  }
}
```

## Caveats

- **Where the server runs matters.** The script resolves its repo root from
  its own location (`scripts/..`). For an SSH remote project, confirm whether
  Zed launches context servers locally or on the remote host, and point
  `args` at the checkout path on the machine where the server actually runs
  (or copy/checkout the repo there).
- **Profile gating is policy, not interception.** A profile that leaves
  `terminal` enabled can still bypass the write tool with shell redirection.
  Disable `terminal` as well if you want a strict write path.
- **No pre-write interception exists** in Zed for the native file tools. The
  `agent-write` skill and `scripts/agent_write.pl` remain the fallback when
  MCP tools are unavailable.
