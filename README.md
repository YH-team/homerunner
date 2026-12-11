# homerunner

Your PC has cores. GitHub's runners have a queue. Introduce them.

homerunner runs GitHub Actions jobs on your own Linux PC. Each job gets a fresh, capped container that
is thrown away when the job ends. You choose the CPUs and memory it may use; your desktop keeps the rest.

## Requirements

- Linux, Docker Engine 26 or newer with the Compose plugin, cgroup v2, `git`, `curl`, `jq`, `bash`, `flock`.
  Your user must use Docker without sudo. Rootless Docker and Docker Desktop are not supported.
- systemd is optional: it gives low priority and keeps the PC from sleeping while the runners are up.
- A fine-grained personal access token: "Administration: read and write" on the repository, or
  "Self-hosted runners: read and write" on the organization.

## Install

```bash
git clone https://github.com/YH-team/homerunner.git
cd homerunner
./install   # asks for the target (an organization, or owner/repo), the token and the limits
homerunner up
```

One target per install, and one install per machine: the container names, the Compose project and port 4780
are shared by everything on this PC's Docker. `~/.local/bin` must be on your PATH. Dashboard:
http://127.0.0.1:4780 (this machine only).

## Commands

| Command | What it does |
|---|---|
| `homerunner up` | Pull the runner image, then start the runners and the dashboard |
| `homerunner down` | Let running jobs finish, then stop; releases the sleep block |
| `homerunner down --force` | Wait about 90 seconds, then stop running jobs |
| `homerunner status` | Show the runners and their jobs |
| `homerunner logs` | Follow the manager's log |
| `homerunner update` | Pull the latest version and restart |
| `homerunner uninstall` | Stop, then ask before removing the low-priority group and the configuration; keeps the Docker images and this folder |

Old runner images are kept after the runner image is updated; `docker image prune` frees them.

## In a workflow

```yaml
jobs:
  build:
    runs-on: [self-hosted, homerunner]
```

To change the labels or the image: run `homerunner down`, edit `~/.config/homerunner/env` (it holds the
token; keep it mode 600), then `homerunner up`. If `down` hangs because you edited first, undo the edit and
run `down` again. A custom image must be built on `ghcr.io/actions/actions-runner`; run `docker pull <image>` first.

## Limits

- Jobs run as root in a fresh container: no Docker socket, no host folders, no privileged mode.
  `sudo apt-get install` works. Docker inside a job does not (no `docker build`, no `services:`, no
  container actions); install the service in a step instead.
- Linux only. Not supported yet: macOS, Windows, WSL, GitHub Enterprise Server, GitHub App login, starting at boot.

## Public repositories

A pull request from a stranger can run code on your PC. In Settings, Actions, General, set "Approval for
running fork pull request workflows from contributors" to "Require approval for all external contributors"
([GitHub's docs](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository#controlling-changes-from-forks-to-workflows-in-public-repositories)).
The default (first-time contributors only) is not enough, and approving a run executes that pull request's
code, workflow files included, on this PC. Read [SECURITY.md](SECURITY.md).

## More

Agents: read [`AGENTS.md`](AGENTS.md). Tests: `tests/run.sh`. License: [MIT](LICENSE).
