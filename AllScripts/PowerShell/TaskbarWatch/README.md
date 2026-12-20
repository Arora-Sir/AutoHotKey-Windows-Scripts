# TaskbarWatch and ShareX self-heal

Two small Task Scheduler jobs, both launched through `..\run_silent.exe` so no console window appears.

| Task | Script | Privileges | Every | What it does |
|------|--------|------------|-------|--------------|
| `TaskbarWatch` | `watch.ps1` | normal user | 15 min | Appends one row to `..\..\Logs\TaskbarWatch\watch.csv`: Logi agent CPU, Explorer PID, new Explorer crashes and hangs, top CPU process, free RAM, worst disk latency, commit memory used and free. Read-only, never stops anything. |
| `ShareXHeal` | `sharex_heal.ps1` | highest | 15 min | Restarts ShareX only if it stays above 80% CPU on 2 runs in a row, the PC has been idle 10 minutes or more, and no `ffmpeg` runs. Max 3 restarts per day. Works around ShareX/ShareX#9202. |

## Install or update

- `TaskbarWatch`: registered once with a normal PowerShell, pointing at `watch.ps1` in this folder.
- `ShareXHeal`: run `install_sharex_heal.ps1` from an admin PowerShell. It copies `sharex_heal.ps1` and `run_silent.exe` into `C:\ProgramData\ShareXHeal` (admin-only) and registers the task. Re-run it after editing `sharex_heal.ps1`.

## Files written at runtime

- `..\..\Logs\TaskbarWatch\watch.csv`, `state.txt`, `error.log` (the Logs folder is gitignored).
- `C:\ProgramData\ShareXHeal\heal.log` and `hot_count.txt`.

## Why not run the elevated task from this folder

The elevated task would execute code from a user-writable folder, which lets any program running as the user gain admin rights by editing the script. The installer copies it to an admin-only folder instead.
