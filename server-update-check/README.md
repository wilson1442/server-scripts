# Server Update Check

Reports pending updates on Ubuntu, Debian, and Proxmox, and can install them.

## Checks

- **Pending updates**, with security updates listed first. Warns if any security
  updates are waiting. A security fix still counts when a later, ordinary update
  has replaced it.
- **Restart needed**, because an update asked for one or a newer kernel is
  installed than the one running.
- **Automatic security updates**. Warns if they are off, except on Proxmox hosts,
  which are normally updated by hand.
- **Operating system support**. Warns if standard support has ended or ends
  within 180 days.

## Install

Run as root:

```bash
install -m 0755 /opt/server-scripts/server-update-check/server-update-check.sh /usr/local/sbin/server-update-check.sh
```

There are no settings to configure. You can also run it from the
[menu](../README.md#quick-start) without installing it.

## Run

```bash
/usr/local/sbin/server-update-check.sh
```

It refreshes the package lists, which changes nothing that is installed. In a
terminal, it then asks whether to install the updates. If you answer yes, apt
shows exactly what will change and asks once more, and the check runs again when
it finishes. It never asks from cron or systemd.

| Exit status | Meaning |
|---:|---|
| 0 | No warnings |
| 1 | One or more warnings, listed in the summary at the end |
| 2 | Could not run |

## Schedule

To save a report every Monday at 08:00, open root's crontab with `crontab -e` and
add:

```cron
0 8 * * 1 umask 077; /usr/local/sbin/server-update-check.sh > /var/log/update-check.log 2>&1
```

Each run replaces the previous report.

## Limits

- The support date needs the `distro-info-data` package, and is the standard
  support date. Paid or long-term extensions may run longer.
- Only apt packages are covered, not Snap, Docker images, or programs installed
  by hand.
