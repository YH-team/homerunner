# Security

homerunner runs code from your workflows on your own PC. Read this before pointing it at a public repository.

## What a job can reach

- The network, like any program on your PC. Workers share one Docker bridge network, `homerunner`, with
  traffic between containers turned off.
- Its own container, as root. The container is new for each job and removed after it, and is capped in CPUs,
  memory and processes.

## What a job cannot reach

- The Docker socket, your files (no host folders are mounted), or privileged mode.
- The token. Only the manager container holds it. A worker gets a one-time registration for one job.

The manager and the dashboard do hold the Docker socket, which is root-equivalent on this PC. They are
this tool's own code, run from this checkout; the dashboard listens on 127.0.0.1 only.

## What the token can do

It is a fine-grained personal access token. For a repository it can administer that repository ("Administration:
read and write"); for an organization it can manage the organization's self-hosted runners. It is in
`~/.config/homerunner/env` (mode 600) and in the manager's environment. Use the narrowest token you can,
with a short expiry.

## Public repositories

A pull request from anyone can run code on this PC unless you require approval for outside contributors'
workflows. Turn that on in the repository's (or organization's) Actions settings.

## Not promised

This is a young tool and has had no outside audit. It does not protect you from a malicious job on your own
network, and it does not defend against a kernel or container-runtime escape.

## Reporting a problem

Use GitHub's private vulnerability reporting: on the repository, open the "Security" tab, then
"Report a vulnerability". Please do not open a public issue for it.
