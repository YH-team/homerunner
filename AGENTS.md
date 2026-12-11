# AGENTS.md

Rules for agents working in this repository.

## Secrets

- The token is never exported to a child process, never on a command line, never printed or logged.
  `HOMERUNNER_TOKEN` stays a plain shell variable; compose reads it from `--env-file`.
- Never run `docker inspect` on a worker, `docker ps --no-trunc`, a `.Command` format, or read
  `/containers/<id>/json` outside the manager. The `safe` helper in `tests/helpers.sh` checks this on every
  call; keep it.
- Do not read `~/.config/homerunner` or `~/.local/share/homerunner`, and do not run `install` or
  `bin/homerunner` for real. Tests use stubs in `tests/stubs`.
- Python is standard library only (3.13). Shell must pass shellcheck 0.11.0.
- Do not commit anything under `docs/superpowers/` or `.superpowers/`; both are git-ignored.
- `tests/test_names.sh` keeps private names out of every tracked or new file. Do not weaken it.

## Tests

```bash
tests/run.sh   # shell tests, manager and dashboard unit tests, names test; ends with OK
shellcheck install bin/homerunner lib/*.sh tests/*.sh tests/stubs/*
```

## Layout

- `install`: interactive setup. `bin/homerunner`: the command. `lib/*.sh`: shared shell code.
- `manager/manager.py`: starts one-job worker containers, holds the token. `compose.yml`: manager and dashboard.
- `dashboard/`: local status page and server (127.0.0.1:4780).
- `tests/`: shell tests, `tests/stubs` fake `docker`, `curl`, `git`, `sudo`, `systemctl`, `systemd-run`.
