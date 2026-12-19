# CLAUDE.md

Guidance for Claude Code when working in this repository.

## Purpose

Scripts that we write, maintain, and run on our Linux servers (Ubuntu, Debian,
Proxmox). Servers clone this repo to `/opt/server-scripts` and install from it.

## This repo is public

Never put any of these in a tracked file, commit message, example, or test
output:

- Passwords, tokens, API keys, webhook URLs, chat IDs, private keys
- IP addresses, public or private
- Real hostnames, internal domains, usernames, email addresses, or network share
  paths

Scripts read these from a git-ignored `.env`. Commit a `.env.example` with blank
values. In docs, use placeholders such as `<SERVER_IP>` and `example.com`. Do not
paste real server output into docs without removing identifying details.

Before every commit, stage the changes and run this check. Review each match;
placeholders and blank variables are fine. It is a backstop, so read the diff too.

```bash
git diff --cached | grep -nEi '([0-9]{1,3}\.){3}[0-9]{1,3}|(token|password|secret|api_?key|chat_id|webhook_url)["'\'' ]*[=:]|PRIVATE KEY|gh[pousr]_[a-z0-9]{20}|api/webhooks/[0-9]'
```

If a secret is ever pushed, tell the user to rotate it immediately. Deleting it
in a later commit is not enough.

## Layout

```text
start.sh              interactive menu that runs the scripts
<script-name>/
  <script-name>.sh    the script
  .env.example        blank settings, if it needs any
  README.md           what it does, install, configure, run, schedule
```

- Add every new script to the `SCRIPTS` list in `start.sh`. The menu loads the
  script's `.env` and offers its `install.sh` if those files exist.
- New scripts are ordinary folders in this repo, named in kebab-case.
- `server-health-check/` is a git submodule with its own repository. Follow its
  `AGENTS.md`. Commit and push changes there first, then commit the updated
  submodule pointer here.

## Script conventions

- Start with `#!/usr/bin/env bash` and a header comment covering purpose,
  prerequisites, and usage.
- Use `set -euo pipefail`. For check or report scripts that must continue after
  a failed probe, use `set -uo pipefail` and handle failures explicitly.
- Set `PATH` explicitly so cron and systemd behave like an interactive shell.
- Make scripts safe to run repeatedly. Check for root when it is required.
- Ask for confirmation before destructive actions, or require an explicit flag.
  Checks must be read-only unless the user agrees to a fix at a prompt. Never
  prompt when there is no terminal, such as under cron.
- When changing SSH or firewall settings, guard against lockout: validate first,
  and restore the old settings on failure.
- Exit non-zero on failure, with errors on stderr.
- Use LF line endings. `.gitattributes` enforces this for files in this repo.
- Mark scripts executable in git: `git add --chmod=+x <file>`.

## Install paths

| What | Where |
|---|---|
| Repo on a server | `/opt/server-scripts` |
| Installed commands | `/usr/local/sbin/<script-name>.sh`, mode `0755` |
| Settings | `/opt/server-scripts/<script-name>/.env`, mode `0600` |
| systemd units | `/etc/systemd/system/<script-name>.service` and `.timer` |

## Keep the README current

Update the root `README.md` in the same commit whenever a script is added,
renamed, or removed, or its install, settings, or usage changes. Each script
needs a row in the **Scripts** table, a section covering install, configure, run,
and schedule, and its reinstall command under **Update**.

Document only what is pushed. For the submodule, that means the pinned commit.

## Before finishing

```bash
bash -n start.sh
bash -n <script-name>/<script-name>.sh
shellcheck <script-name>/<script-name>.sh   # when available
```

Scripts target Linux, so do not claim one works based on a syntax check alone.
Say whether it was run on a real server.
