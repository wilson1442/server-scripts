# Server Security Check

A read-only Bash report on SSH access and fail2ban for Ubuntu, Debian, and
Proxmox hosts. It prints to the terminal and changes no settings.

## Checks

- **SSH keys, grouped by user.** Covers every account, not just root. Shows each
  key that can log in (type, size, fingerprint, comment, and any restrictions),
  plus private keys stored in the user's `.ssh` folder. Private keys are
  identified by fingerprint and never printed.
- **SSH password authentication.** Warns if it is on, including when it is on
  only for certain users, or when passwords still work through
  `KbdInteractiveAuthentication`. Also shows `PermitRootLogin`.
- **fail2ban.** Warns if it is not installed, not running, or has no SSH jail.
  Lists each active jail with its retry limit, find and ban times, log sources,
  ignored IPs, actions, ports, ban counts, and the files that define it.

Settings are read from `sshd -T` and the running fail2ban service, so the report
shows what is in effect rather than what one config file says.

## Install

Run as root:

```bash
cd /opt/server-scripts/server-security-check
install -m 0755 server-security-check.sh /usr/local/sbin/server-security-check.sh
```

It needs `ssh-keygen` from `openssh-client`. There are no settings to configure.

The script reports a missing fail2ban but does not install it. To install it:

```bash
apt update
apt install -y fail2ban
```

## Run

```bash
/usr/local/sbin/server-security-check.sh
```

| Exit status | Meaning |
|---:|---|
| 0 | No warnings |
| 1 | One or more warnings, listed in the summary at the end |
| 2 | Could not run (not root, or `ssh-keygen` is missing) |

The report names users, keys, and ignored IP addresses. Remove those details
before sharing it.

## Schedule

To save a report every Monday at 08:00, open root's crontab with `crontab -e` and
add:

```cron
0 8 * * 1 umask 077; /usr/local/sbin/server-security-check.sh > /var/log/security-check.log 2>&1
```

Each run replaces the previous report.

## Limits

- Keys supplied by `AuthorizedKeysCommand` or an SSH certificate authority are
  mentioned but not listed.
- Users from a directory service such as LDAP appear only if `getent passwd`
  lists them.
- `Match` rules based on address, host, or port are mentioned but not evaluated.
- The settings come from the files on disk. If they changed since the SSH server
  last reloaded, the running server may still use the old ones.
