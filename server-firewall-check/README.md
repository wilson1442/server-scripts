# Server Firewall Check

A read-only report on the firewall, covering nftables, iptables, ufw, firewalld,
and the Proxmox firewall.

## Checks

- **Firewall tools**: which are installed, which are on, and which start at boot.
  Warns if two could override each other.
- **Incoming connections**: whether they are blocked by default, separately for
  IPv4 and IPv6. Follows nftables rules to their end, so it recognizes firewalls
  that finish with a drop rule instead of a drop policy.
- **Docker**: warns if published ports bypass ufw.
- **Active nftables chains** and the **incoming rules**.
- **After a restart**: warns if the firewall would not come back.

## Install

Run as root:

```bash
install -m 0755 /opt/server-scripts/server-firewall-check/server-firewall-check.sh /usr/local/sbin/server-firewall-check.sh
```

There are no settings to configure. You can also run it from the
[menu](../README.md#quick-start) without installing it.

It reads the rules with `nft`. If that is missing, run `apt install nftables`.

## Run

```bash
/usr/local/sbin/server-firewall-check.sh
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
0 8 * * 1 umask 077; /usr/local/sbin/server-firewall-check.sh > /var/log/firewall-check.log 2>&1
```

Each run replaces the previous report.

## Limits

- It cannot see firewalls outside the server, such as one at a hosting provider.
- For Proxmox, it shows whether the firewall is on, but not its rules. Those are
  in the Proxmox web interface.
- Rules from the older iptables system get only a basic check.
- Bridge, ARP, and netdev tables are listed but do not count as blocking incoming
  connections.
- The report shows your rules and any addresses in them. Remove those details
  before sharing it.
