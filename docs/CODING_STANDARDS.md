# Coding standards for the co-op mod

The long form, with examples. Short versions of these rules (Lua, Python tools, netcode) load automatically with the files they cover; keep them in step when you change this file. Game-specific patterns and traps live in the `lua-mod` skill.

## How we work

- **Smallest change that meets the task.** Every changed line traces to the task. Mention unrelated problems in the task Log; don't fix them on the side. Clean up only what your own change made unused.
- **Read before you hook.** Grep `decompiled/kr1` for every game field and function before using it.
- **Done means checked.** A change isn't done until its check has run: `rig.py check` for Lua, the unit tests for tools, a rig run for behavior (a full test run's job).

## Lua (mod/)

### Style

- 2-space indent, `snake_case` for variables and functions, `UPPER_SNAKE_CASE` for module constants, `PascalCase` for class-like tables with metatables. No semicolons. Lines under 100 characters.
- Named constants for every tunable value, declared at the top of the module with a comment on why that value:

```lua
M.NET_TICK_INTERVAL = 6      -- game ticks per net tick (about 200 ms at 30 fps)
M.CLIENT_ID_OFFSET = 100000  -- client-local entity ids start here
```

### Module shape

```lua
local M = {}

local log = require("mod.logger").get("MY_TAG")

local function helper(x)   -- defined above every caller
  return x
end

function M.update(dt)
  helper(dt)
end

return M
```

No globals and no global functions. Shared flags live in `mod/shared_state.lua`. Modules that need each other get references through `init()` instead of circular `require`s.

### Monkey-patching game functions

Store the original on the game module so `reset_hooks()` doesn't lose it, guard against wrapping twice, and call the original unless you mean to block the call:

```lua
if not screen_map._mp_original_start_level then
  screen_map._mp_original_start_level = screen_map.start_level
  screen_map.start_level = function(self, ...)
    -- our logic
    return screen_map._mp_original_start_level(self, ...)
  end
end
```

### Errors and logging

- `pcall` / `xpcall` around network, file and FFI work. Log the error with context and carry on; a network error must never stop the game loop. No `error()` in the game loop.
- Log through `require("mod.logger").get(TAG)`: `info`, `error`, `debug` (there is no `warn`). Never `print()` or a hand-rolled `io.open` log.
- `info` lines are also sent to the peer (`debug_logs`), so per-packet and per-frame lines use `debug`.

```lua
local ok, err = xpcall(function()
  transport.send(packet)
end, function(e) return debug.traceback(e, 2) end)
if not ok then
  log.error("send failed: %s", err)
end
```

### Game state

- Don't change `store.entities` in the middle of a tick; queue changes and apply them at the boundary.
- Iterate with `util.sorted_entity_pairs(store.entities)` wherever order can change game state.
- Identify things across machines by `tower.holder_id`, hero `template_name`, or a host-assigned id, never a local `entity.id`.

### Love 0.10.2

Colors are 0 to 255. Love 11 APIs (`love.filesystem.getInfo`) don't exist and fail silently inside `pcall`. Keep `love.graphics.push()` / `pop()` outside any `pcall` that draws.

### Randomness

Don't seed or replace `math.random` to sync an action: game scripts run as coroutines and draw their random numbers later, after any temporary replacement is gone. The host generates the actual values (positions, batches) and sends them; both sides use those values directly. Details and the fireball example: `lua-mod` skill, `reference/commands-and-sync.md`.

## Python (tools/)

### Structure

- OOP where there's state to manage; `@dataclass` for config and grouped parameters, with a `from_env()` or `load()` classmethod when it reads settings.
- One function, one job. Type hints on every signature, inputs and return. Google-style docstrings on public functions and classes.
- `if __name__ == "__main__":` on every script, and no side effects at import time (reviews import tools to test them).
- Split scripts that grow past a few hundred lines into modules.
- `pathlib` for paths. Prefer the standard library.

### Errors and output

- Specific exceptions only, never a bare `except:`. Validate inputs first and fail early with a message the user can act on.
- `logging` for diagnostics (DEBUG detail, INFO progress, WARNING recoverable, ERROR failures). `print` only for a CLI's intended output.
- Piped stdout on this PC is cp1252; encode non-ASCII output explicitly or replace it.

### Safety in tools that touch the game or the VM

- Treat paths and values from game-written files as untrusted: check types, and check a path is inside the expected folder before deleting or copying it.
- Kill game processes before collecting their output. No `taskkill /T`.
- Never print or log the VM password, including inside subprocess argument lists in error messages.
- Exe patching keeps the injector's assumptions: no `<exe>.exe.backup`, never overwrite `Kingdom Rush.vanilla.exe`, no `.tmp` left behind on failure.

```python
from dataclasses import dataclass
from pathlib import Path


@dataclass
class RigPaths:
    """Paths a rig command needs, read from the rig's local config file."""

    game_exe: Path
    report_dir: Path

    @classmethod
    def load(cls, config: dict[str, str], task: str) -> "RigPaths":
        """Build and validate paths. Raises ValueError with a fix-it message."""
        if not task.replace("-", "").isalnum():
            raise ValueError(f"bad task id {task!r}: use letters, digits and dashes")
        exe = Path(config["game_exe"])
        if not exe.is_file():
            raise ValueError(f"game_exe {exe} not found; fix the rig's local config file")
        return cls(game_exe=exe, report_dir=Path("test-reports") / task)
```

## Testing

| Level | Command | What it proves |
|---|---|---|
| Parse | hook on every Lua edit, `python tools/test/rig.py check` | every `mod/**/*.lua` loads in the game's LuaJIT |
| Logic | offline harness that loads the module through the game's own x64 `lua51.dll` (there is no luajit or luac on PATH) | a module's logic with stubbed game tables; include a negative control that must fail |
| Tools | `python -B -m unittest` in `tools/test` | rig and tool behavior |
| Solo | `rig.py solo` | the mod loads and plays a level alone |
| Local | `rig.py local` | host and client on one PC over loopback, 3000 ticks |
| VM | `rig.py vm` | host here and client in the VM over real Steam P2P |

Netcode timing changes need a `vm` run: over loopback the host leads by about one tick, so early-apply races rarely show.

## What to avoid

- Lua: globals, `print()`, `error()` in the game loop, `store` changes outside the apply phase, magic numbers, guessed game field names.
- Python: globals, bare `except:`, `print()` for diagnostics, hardcoded paths that belong in the rig's local config file, import-time side effects.
- Both: weakening a check or detector so a run passes.
