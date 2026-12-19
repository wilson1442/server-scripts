# Server Exposure Check

A read-only list of the network ports a server has open and the program behind
each one.

## Checks

- **Ports open to the network**, with the program and the address it listens on.
  Docker ports show the container name, including ports Docker publishes with
  firewall rules alone and no listening program.
- **Concerns.** Warns about services that should rarely be open to a network, such
  as databases, caches, unencrypted Docker control, Telnet, and file sharing.
- **Ports open to this server only**, which other machines cannot reach.
- **Internet addresses.** Says whether the server has a public address.

## Install

Run as root:

```bash
install -m 0755 /opt/server-scripts/server-exposure-check/server-exposure-check.sh /usr/local/sbin/server-exposure-check.sh
```

There are no settings to configure. You can also run it from the
[menu](../README.md#quick-start) without installing it.

## Run

```bash
/usr/local/sbin/server-exposure-check.sh
```

| Exit status | Meaning |
|---:|---|
| 0 | No warnings |
| 1 | One or more warnings, listed in the summary at the end |
| 2 | Could not run |

## Schedule

To save a report every Monday at 08:00, open root's crontab with `crontab -e` and
add:

```cron
0 8 * * 1 umask 077; /usr/local/sbin/server-exposure-check.sh > /var/log/exposure-check.log 2>&1
```

Each run replaces the previous report.

## Limits

- It shows what is listening, not what a firewall blocks. Use
  [server-firewall-check](../server-firewall-check/) for that.
- Concerns are based on the program name or the usual use of a port number, so
  check what is really running before you act on one.
- It cannot see port forwarding on your router.
