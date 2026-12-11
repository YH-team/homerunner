# Using homerunner

## Requirements

- Linux with Docker Engine 26 or newer and the Compose plugin, cgroup v2, `git`, `curl`, `jq`, `bash` and
  `flock`.
- Your user must be able to use Docker without sudo. Rootless Docker and Docker Desktop are not supported.
- `~/.local/bin` on your PATH (the installer says so if it is not).
- systemd is optional. With it, the runners get low priority and the PC does not sleep while they are up.
  Without it, homerunner still runs, without those two protections.

## The token

A fine-grained personal access token, with one permission:

| Target | Permission |
|---|---|
| One repository (`owner/repo`) | "Administration: read and write" on that repository |
| An organization | "Self-hosted runners: read and write" on the organization |

The installer checks the token before it saves anything. It is stored in `~/.config/homerunner/env`, readable
by you only.

## One target, one install

An install serves one repository or one organization. A personal account has no account-wide runners, so
for several of your own repositories, install for the one you need or use an organization.

One install per machine: the container names and port 4780 are shared by everything on this PC's Docker.

## Labels and a custom image

Runners carry the labels `self-hosted`, `Linux`, `X64` or `ARM64`, and `homerunner`. To change the last one,
or the runner image:

1. Run `homerunner down`.
2. Edit `HOMERUNNER_LABELS` or `HOMERUNNER_IMAGE` in `~/.config/homerunner/env`. The file holds the token;
   keep it readable by you only.
3. Run `homerunner up`.

If `down` hangs because you edited the file first, undo the edit and run `down` again.

A custom image must be built on `ghcr.io/actions/actions-runner`. Run `docker pull <image>` before `up`.

## Changing the limits

Run `./install` again while the runners are down. Press Enter to keep an answer.

## Updating and removing

- `homerunner update` gets the latest version and the latest runner image, then restarts the runners if
  they were up. Old runner images stay on disk; `docker image prune` frees them.
- `homerunner uninstall` stops the runners, then asks before it removes the low-priority group and the
  configuration. It keeps the Docker images and this folder.

## Limits

- Jobs run as root in a fresh container, with no Docker socket, no folders from your PC and no privileged
  mode. Docker inside a job does not work.
- A job sees all of the PC's cores (`nproc`), but only gets the CPU time you allowed.
- GitHub can take up to a minute to hand a job to a runner that has just started.
- Not supported yet: macOS, Windows, WSL, GitHub Enterprise Server, GitHub App login, starting at boot.

## Public repositories

A pull request from anyone can run code on your PC. In the repository's Settings, Actions, General, set
"Approval for running fork pull request workflows from contributors" to "Require approval for all external
contributors"
([GitHub's docs](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository#controlling-changes-from-forks-to-workflows-in-public-repositories)).
GitHub's default, first-time contributors only, is not enough. Approving a run executes that pull request's
code, workflow files included, on your PC. Read [SECURITY.md](../SECURITY.md).
