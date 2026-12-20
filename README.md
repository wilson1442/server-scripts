# Server Scripts

Scripts for checking and maintaining Linux servers, kept in one place so they
are easy to track, update, and run. Each script has its own folder with its own
README.

## Scripts

| Script | What it does | Runs on | Installed to |
|---|---|---|---|
| [server-health-check](https://github.com/wilson1442/server-health-check) | Checks load, memory, disks, SMART, RAID, ZFS, network, and swap, then sends one report by Telegram, Discord, webhook, or email | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-health-check.sh` |
| [server-security-check](server-security-check/) | Lists SSH keys and their dates by user, warns if SSH accepts passwords and offers to turn them off, and shows fail2ban jails and their settings | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-security-check.sh` |
| [server-update-check](server-update-check/) | Lists pending updates with security updates first, says whether a restart is needed, and offers to install updates | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-update-check.sh` |
| [server-exposure-check](server-exposure-check/) | Lists open network ports and the program behind each, and warns about risky ones such as databases | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-exposure-check.sh` |
| [server-firewall-check](server-firewall-check/) | Shows whether a firewall blocks incoming connections, its nftables rules, and whether it survives a restart | Ubuntu, Debian, Proxmox | `/usr/local/sbin/server-firewall-check.sh` |
| [server-setup](server-setup/) | Sets up a new server step by step: updates, admin user, SSH key, fail2ban, and firewall | Ubuntu, Debian, Proxmox | Run from the menu |
| [server-wazuh-agent](server-wazuh-agent/) | Installs the Wazuh 4 agent and connects it to your manager. Asks for the manager, deploy key, and groups | Ubuntu, Debian, Proxmox | Run from the menu |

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
the menu. Each script's last result is shown under it until you quit. To turn off
color, start it with `NO_COLOR=1`.

To run a script by name or on a schedule, install it as described below.

## server-health-check

### Install

The installer asks a few questions, then sets everything up:

```bash
cd /opt/server-scripts/server-health-check
./install.sh
```

It explains each step before asking, and changes nothing until you answer yes to
the first question. It will:

1. List and install any missing packages, and copy the script to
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

It prints each result and sends the report. The exit status is 0 if everything
is OK, 1 if the report has warnings or critical results, and 2 if it could not
run or could not send the report. If you scheduled it with systemd before this
was added, run `install.sh` again so the timer does not count a report with
warnings as a failed run.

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

## Update, exposure, and firewall checks

Three more reports with nothing to configure. The exposure and firewall checks
are read-only. The update check installs updates only if you say yes.

### Install

```bash
cd /opt/server-scripts
for name in server-update-check server-exposure-check server-firewall-check; do
    install -m 0755 "$name/$name.sh" "/usr/local/sbin/$name.sh"
done
```

### Run

```bash
/usr/local/sbin/server-update-check.sh
/usr/local/sbin/server-exposure-check.sh
/usr/local/sbin/server-firewall-check.sh
```

Each ends with a summary of warnings. For scheduling and details, see the README
for the [update](server-update-check/README.md),
[exposure](server-exposure-check/README.md), and
[firewall](server-firewall-check/README.md) checks.

## server-setup

For new servers. It asks before every change, so run it in a terminal:

```bash
/opt/server-scripts/server-setup/server-setup.sh
```

Read [how it avoids locking you out](server-setup/README.md#avoiding-lockout)
first. Afterwards, run `server-security-check` to turn off SSH passwords.

## server-wazuh-agent

Installs the Wazuh 4 agent. Have your manager's host name or IP address, its
deploy key (enrollment password), and the agent's groups ready, then run it in a
terminal:

```bash
/opt/server-scripts/server-wazuh-agent/server-wazuh-agent.sh
```

It shows a summary and asks before changing anything. Run it again to change the
manager. See [its README](server-wazuh-agent/README.md) for updating the agent and
the limits, including Wazuh 5.

## Update

Pull the latest versions, then reinstall each script you use:

```bash
cd /opt/server-scripts
git pull --ff-only
git submodule update --init
install -m 0755 server-health-check/server-health-check.sh /usr/local/sbin/server-health-check.sh
install -m 0755 server-security-check/server-security-check.sh /usr/local/sbin/server-security-check.sh
for name in server-update-check server-exposure-check server-firewall-check; do
    install -m 0755 "$name/$name.sh" "/usr/local/sbin/$name.sh"
done
```

Your `.env` files are not touched by updates.

## Security

This repository is public. It contains no credentials, IP addresses, or details
of specific servers. Keep those in each script's `.env` file, which git ignores.
Read a script before running it as root.
