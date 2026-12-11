# homerunner

Your PC has cores. GitHub's runners have a queue. Introduce them.

homerunner runs GitHub Actions jobs on your own Linux PC. Each job gets a fresh, capped container that
is thrown away when the job ends. You pick how many CPUs and how much memory it may use, and your desktop
keeps the rest.

## Requirements

- Linux with Docker and the Compose plugin, cgroup v2, `git`, `curl`, `jq`, `bash`, `flock`.
- systemd is optional. It gives the runners a low priority and keeps the PC awake during jobs. Without it
  they still run, without those two.
- A fine-grained personal access token. For one repository: "Administration: read and write" on it. For an
  organization: "Self-hosted runners: read and write" on the organization.

## Install

```bash
git clone https://github.com/YH-team/homerunner.git
cd homerunner
./install   # asks for the target (owner or owner/repo), the token and the limits
homerunner up
```

One target per install. The dashboard is at http://127.0.0.1:4780 (this machine only).

## Commands

| Command | What it does |
|---|---|
| `homerunner up` | Start the runners and the dashboard |
| `homerunner down [--force]` | Let running jobs finish, then stop everything |
| `homerunner status` | Show the runners and their jobs |
| `homerunner logs` | Follow the manager's log |
| `homerunner update` | Pull the latest version and restart |
| `homerunner uninstall` | Stop and remove what install set up |

## In a workflow

```yaml
jobs:
  build:
    runs-on: [self-hosted, homerunner]
```

To change the labels or the runner image, edit `~/.config/homerunner/env`, then run `homerunner down` and
`homerunner up`. The file holds the token: keep it mode 600.

## Limits

- Jobs run as root in a fresh container with no Docker socket, no host folders and no privileged mode.
  `sudo apt-get install` works. Docker inside a job does not: no `docker build`, no `services:`, no
  container actions. Install the service in a step instead.
- Linux only. Not supported yet: macOS, Windows, WSL, GitHub Enterprise Server, GitHub App login, starting
  at boot.

## Public repositories

A pull request from a stranger can run code on your PC. Require approval for outside contributors' workflows:
[fork pull request approval](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository#controlling-changes-from-forks-to-workflows-in-public-repositories).
Read [SECURITY.md](SECURITY.md) first.

## More

Agents: read [`AGENTS.md`](AGENTS.md). Tests: `tests/run.sh`. License: [MIT](LICENSE).
