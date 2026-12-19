# Server Security Check

A Bash report on SSH access and fail2ban for Ubuntu, Debian, and Proxmox hosts.
It prints to the terminal and only reads settings, with one exception: if SSH
accepts passwords, it can [turn them off](#turn-off-password-login) after asking.

## Checks

- **SSH keys, grouped by user.** Covers every account, not just root. One table
  lists each key that can log in (type, size, comment, dates, and fingerprint),
  and another lists private keys stored in `.ssh` folders. Private keys are
  identified by fingerprint and never printed. Key restrictions, such as
  `command=`, are noted below the tables.
- **Key dates.** Shows when each login key was last used, from the system
  journal, and when each key file last changed. SSH does not record when a login
  key was added.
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

The password authentication result is green when passwords are off and red when
they are on, including when they are on for only some users. Lockout warnings are
bold and colored in a terminal. Set `NO_COLOR=1` to turn the
color off. Piped and saved output is always plain.

The key tables fit an 80-column terminal by shortening comments and fingerprints.
Widen the window to about 140 columns, or save the output to a file, to see full
fingerprints.

### Turn off password login

**Have a working SSH key first.** Without one, turning off passwords locks you
out of SSH. The script refuses if no user on the server has a working login key,
and warns you if the account you logged in with does not have one.

To add a key, run `ssh-copy-id <user>@<server>` from your own computer, then check
that you can log in with it.

If SSH accepts passwords and you run the script in a terminal, it lists who can
still log in with a key and who would lose access, then asks whether to turn
passwords off. The default answer is no. If you answer yes, it:

1. Sets `PasswordAuthentication` and `KbdInteractiveAuthentication` to `no` in
   `/etc/ssh/sshd_config.d/00-disable-password-auth.conf`. If that has no effect,
   it uses the top of `/etc/ssh/sshd_config` and saves a backup next to it.
2. Checks that passwords are off in the new settings, then reloads SSH. If either
   step fails, it puts the old settings back.
3. Runs the whole check again.

Keep your session open and test a new login before you disconnect. To undo the
change, delete the file from step 1 or restore the backup, then run
`systemctl reload ssh`.

It does not ask when:

- no user has a working login key. Keys do not count if they are limited to one
  command, or if SSH ignores them because of unsafe file permissions
- `AuthenticationMethods` is set, as with some two-factor logins
- passwords are on only for certain users, through `Match` rules
- it runs from cron or systemd, or its output is piped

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

- The working key check does not consider `AllowUsers`, `DenyUsers`, or similar
  rules, or whether you still have the matching private key. Always test your own
  key before turning off passwords.
- "Last used" goes back only as far as the system journal, whose start date is
  shown in the report. `none found` does not prove a key is unused.
- Slow steps have time limits so the report cannot hang. Reading the journal stops
  after 20 seconds, newest entries first. The report says when a step was cut
  short or a home folder or fail2ban did not respond.
- Keys supplied by `AuthorizedKeysCommand` or an SSH certificate authority are
  mentioned but not listed.
- Users from a directory service such as LDAP appear only if `getent passwd`
  lists them.
- `Match` rules based on address, host, or port are mentioned but not evaluated.
- Per-user settings are read only when the SSH configuration has `Match` rules,
  and for at most 60 seconds in total. On a server with thousands of users, the
  report says when later users were shown with the default settings.
- The settings come from the files on disk. If they changed since the SSH server
  last reloaded, the running server may still use the old ones.
