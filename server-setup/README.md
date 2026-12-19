# Server Setup

Sets up a new Ubuntu or Debian server one step at a time. It asks before every
change, and you can skip any step.

## Steps

1. **Time zone.**
2. **Updates.** Installs all available updates.
3. **Admin user.** Creates a user with `sudo` access, or makes an existing user an
   admin.
4. **SSH key.** Adds a public key you paste in.
5. **Automatic security updates**, through `unattended-upgrades`. Skipped if they
   are already on.
6. **fail2ban**, protecting SSH.
7. **Firewall**, using ufw. Blocks incoming connections except SSH and the ports
   you choose.

It ends with a list of what was done, skipped, or failed.

## Install

There is nothing to install or configure.

## Run

Pick it from the [menu](../README.md#quick-start), or run it as root in a
terminal:

```bash
/opt/server-scripts/server-setup/server-setup.sh
```

It asks questions, so it cannot be scheduled. It is safe to run again: steps that
are already done are left alone.

## Avoiding lockout

- The firewall step allows the port SSH uses before it blocks anything, and stops
  if it cannot find or allow that port.
- Keep your session open and test a new SSH login after the key and firewall
  steps. To turn the firewall off, run `ufw disable`.
- It does not turn off SSH passwords. Once your key works, run
  [server-security-check](../server-security-check/), which can do that safely.

## What it leaves alone

- **Proxmox hosts:** automatic updates and the firewall are skipped. Use the
  Proxmox web interface for its firewall.
- **Existing firewalls:** if ufw, firewalld, or saved nftables or iptables rules
  are already in use, the firewall step is skipped.
- **Docker:** ports published by Docker stay open, because Docker bypasses ufw.
