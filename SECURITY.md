# Security

homerunner runs code from your workflows on your own PC. Read this before pointing it at a public repository.

## What a job can reach

- The network, like any program on your PC. Workers share one Docker bridge network, `homerunner`, with
  traffic between containers turned off.
- Other devices on your network, and services on this PC that listen beyond 127.0.0.1.
- Its own container, as root. The container is new for each job and removed after it, and is capped in CPUs,
  memory and processes.

## What a job cannot reach

- The Docker socket, your files (no host folders are mounted), or privileged mode.
- Raw sockets (crafted packets, packet capture). `ping` still works, through Docker's unprivileged
  ICMP sockets.
- The token. Only the manager container holds it. A worker gets a one-time registration for one job.

The manager and the dashboard do hold the Docker socket, which is root-equivalent on this PC. They run from
this checkout in the unpinned `python:3.13-alpine` image, so `homerunner update` runs new code from this
repository with that access. The dashboard listens on 127.0.0.1 only. On Docker before 28, a device on the same
network that can route to the dashboard container's bridge address could still read its read-only state (the
target, job names and usage).

## What the token can do

It is a fine-grained personal access token. For a repository it can administer that repository ("Administration:
read and write"), which also lets its holder change the repository's settings and delete it; for an organization
it can manage the organization's self-hosted runners. It is in `~/.config/homerunner/env` (mode 600) and in the
manager's environment, so anyone who can use Docker on this PC can read it. Use the narrowest token you can,
with a short expiry.

## Public repositories

A pull request from anyone can run code on this PC. In Settings, Actions, General, set "Approval for running
fork pull request workflows from contributors" to "Require approval for all external contributors". GitHub's
default (first-time contributors only) is not enough. Approving a run executes that pull request's code,
workflow files included, on this PC.

## Limits of the protection

- Disk space is not capped; a job can fill it.
- A job that never exits keeps its capped container until `homerunner down --force`.
- Root in the container is host root after a container escape: there is no user-namespace remapping.

## Not promised

This is a young tool and has had no outside audit. It does not protect you from a malicious job on your own
network, and it does not defend against a kernel or container-runtime escape.

## Reporting a problem

Use GitHub's private vulnerability reporting: on the repository, open the "Security" tab, then
"Report a vulnerability". Please do not open a public issue for it.
