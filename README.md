# Server Scripts

Scripts for checking and maintaining Linux servers, kept in one place so they
are easy to track, update, and run. Each script has its own folder with its own
README.

## Scripts

| Script | What it does | Runs on | Installed to |
|---|---|---|---|
| [server-health-check](https://github.com/wilson1442/server-health-check) | Checks load, memory, disks, SMART, RAID, ZFS, network, and swap, then sends one report by Telegram, Discord, webhook, or email | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-health-check.sh` |
| [server-security-check](server-security-check/) | Lists SSH keys and their dates by user, warns if SSH accepts passwords and offers to turn them off, and shows fail2ban jails and their settings | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-security-check.sh` |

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

## Quick start

Open the menu, pick a script, and follow the prompts:

```bash
/opt/server-scripts/start.sh
```

The menu runs the copies in this repository, so you do not need to install a
script to use it here. For `server-health-check`, choose **Set up or change
settings** the first time. Press Ctrl+C to stop a running script and return to
the menu.

To run a script by name or on a schedule, install it as described below.

## server-health-check

### Install

The installer asks a few questions, then sets everything up:

```bash
cd /opt/server-scripts/server-health-check
./install.sh
```

It will:

1. Install any missing packages and copy the script to
   `/usr/local/sbin/server-health-check.sh`.
2. Offer to schedule it with systemd. If you decline, it prints a line to add to
   root's crontab instead.
3. Ask where to send reports (Telegram, Discord, webhook, or email) and save the
   credentials to `.env`, readable by root only.

### Configure

Run `./install.sh` again to change the channel or schedule, or edit the settings
directly:

```bash
nano /opt/server-scripts/server-health-check/.env
```

The [script's README](https://github.com/wilson1442/server-health-check#readme)
covers the settings for each channel, manual installation, and the warning
thresholds. Its examples assume a standalone copy in `/opt/server-health-check`;
with this repo, use `/opt/server-scripts/server-health-check` instead.

### Run

```bash
set -a; . /opt/server-scripts/server-health-check/.env; set +a
/usr/local/sbin/server-health-check.sh
```

It prints each result and sends the report. It exits with a non-zero status if
delivery fails.

### Schedule

If you chose systemd in the installer, check the schedule and past runs with:

```bash
systemctl list-timers server-health-check.timer
journalctl -u server-health-check
```

To use cron instead, open root's crontab with `crontab -e` and add this line to
run it every four hours:

```cron
0 */4 * * * set -a; . /opt/server-scripts/server-health-check/.env; set +a; /usr/local/sbin/server-health-check.sh >> /var/log/health-check.log 2>&1
```

## server-security-check

Prints a report. It changes nothing unless you answer yes when it offers to turn
off SSH passwords. There is nothing to configure.

### Install

```bash
cd /opt/server-scripts/server-security-check
install -m 0755 server-security-check.sh /usr/local/sbin/server-security-check.sh
```

### Run

```bash
/usr/local/sbin/server-security-check.sh
```

Warnings are repeated in a summary at the end, and the exit status is 1 if there
are any. The [script's README](server-security-check/README.md) lists every check
and explains [turning off password login](server-security-check/README.md#turn-off-password-login).

### Schedule

To save a report every Monday at 08:00, open root's crontab with `crontab -e` and
add:

```cron
0 8 * * 1 umask 077; /usr/local/sbin/server-security-check.sh > /var/log/security-check.log 2>&1
```

## Update

Pull the latest versions, then reinstall each script you use:

```bash
cd /opt/server-scripts
git pull --ff-only
git submodule update --init
install -m 0755 server-health-check/server-health-check.sh /usr/local/sbin/server-health-check.sh
install -m 0755 server-security-check/server-security-check.sh /usr/local/sbin/server-security-check.sh
```

Your `.env` files are not touched by updates.

## Security

This repository is public. It contains no credentials, IP addresses, or details
of specific servers. Keep those in each script's `.env` file, which git ignores.
Read a script before running it as root.
