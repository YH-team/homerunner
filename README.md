# homerunner

Your PC has cores. GitHub's runners have a queue. Introduce them.

homerunner runs GitHub Actions jobs on your own Linux PC. Each job gets a fresh container that is thrown
away afterwards, capped at the CPUs and memory you choose, so your desktop stays usable while it works.

## Install

You need Linux, Docker Engine 26 or newer with the Compose plugin, and a GitHub token
([which one](docs/usage.md#the-token)).

```bash
git clone https://github.com/YH-team/homerunner.git
cd homerunner
./install        # asks for the repository or organization, the token and the limits
homerunner up
```

Then point a workflow at it:

```yaml
jobs:
  build:
    runs-on: [self-hosted, homerunner]
```

## Commands

| Command | What it does |
|---|---|
| `homerunner up` | Start the runners and the dashboard (http://127.0.0.1:4780) |
| `homerunner down` | Let running jobs finish, then stop |
| `homerunner down --force` | Stop after about 90 seconds, running jobs included |
| `homerunner status` | Show the runners and their jobs |
| `homerunner logs` | Follow the manager's log |
| `homerunner update` | Get the latest version and restart |
| `homerunner uninstall` | Stop and remove it |

## Good to know

- **Public repositories:** a stranger's pull request can run code on your PC. Set the repository to
  require approval for all external contributors first; [SECURITY.md](SECURITY.md) says how and why.
- **No Docker inside jobs:** no `docker build`, `services:` or container actions. `sudo apt-get install`
  works, so install what you need in a step.
- **While the runners are up, the PC does not go to sleep.** `homerunner down` lets it sleep again.

## More

Details: [`docs/usage.md`](docs/usage.md) (requirements, the token, labels, a custom image, limits).
Security: [`SECURITY.md`](SECURITY.md). Agents: read [`AGENTS.md`](AGENTS.md). Tests: `tests/run.sh`.
License: [MIT](LICENSE).
