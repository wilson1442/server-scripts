# Server Scripts

Scripts for checking and maintaining Linux servers, kept in one place so they
are easy to track, update, and run. Each script has its own folder with its own
README.

## Scripts

| Script | What it does | Runs on | Installed to |
|---|---|---|---|
| [server-health-check](https://github.com/wilson1442/server-health-check) | Checks load, memory, disks, SMART, RAID, ZFS, network, and swap, then sends one report to Telegram | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-health-check.sh` |

## Paths

| What | Where |
|---|---|
| This repo on a server | `/opt/server-scripts` |
| Installed commands | `/usr/local/sbin/<script>.sh` |
| Settings and credentials | `/opt/server-scripts/<script>/.env` (root only, never committed) |
| systemd units | `/etc/systemd/system/<script>.service` and `.timer` |
| Logs | `/var/log/` when run from cron, `journalctl -u <script>` when run from systemd |

## Download

Run the commands in this README as root.

```bash
apt update
apt install -y git
git clone --recurse-submodules https://github.com/wilson1442/server-scripts.git /opt/server-scripts
```

Some scripts live in their own repository and are linked here as git submodules.
If a script's folder is empty, the submodules were not downloaded. Fetch them
with:

```bash
git -C /opt/server-scripts submodule update --init
```

## server-health-check

### Install

```bash
apt install -y curl iproute2 procps util-linux smartmontools mdadm cron
cd /opt/server-scripts/server-health-check
install -m 0755 server-health-check.sh /usr/local/sbin/server-health-check.sh
```

### Configure

Create the settings file, then fill in `TELEGRAM_BOT_TOKEN` and
`TELEGRAM_CHAT_ID`:

```bash
cp -n .env.example .env
chmod 600 .env
nano .env
```

The [script's README](https://github.com/wilson1442/server-health-check#readme)
explains how to create the bot and find the chat ID.

### Run

```bash
set -a; . /opt/server-scripts/server-health-check/.env; set +a
/usr/local/sbin/server-health-check.sh
```

It prints each result and sends the report. It exits with a non-zero status if
delivery fails.

### Schedule

Open root's crontab with `crontab -e` and add this line to run it every four
hours:

```cron
0 */4 * * * set -a; . /opt/server-scripts/server-health-check/.env; set +a; /usr/local/sbin/server-health-check.sh >> /var/log/health-check.log 2>&1
```

The script's README also covers systemd timers and the warning thresholds. Its
examples assume a standalone copy in `/opt/server-health-check`; with this repo,
use `/opt/server-scripts/server-health-check` instead.

## Update

Pull the latest versions, then reinstall each script you use:

```bash
cd /opt/server-scripts
git pull --ff-only
git submodule update --init
install -m 0755 server-health-check/server-health-check.sh /usr/local/sbin/server-health-check.sh
```

Your `.env` files are not touched by updates.

## Security

This repository is public. It contains no credentials, IP addresses, or details
of specific servers. Keep those in each script's `.env` file, which git ignores.
Read a script before running it as root.
