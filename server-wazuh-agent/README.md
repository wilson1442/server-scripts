# Wazuh Agent

Installs the Wazuh 4 agent on an Ubuntu, Debian, or Proxmox server and connects it
to your Wazuh manager.

## Before you start

You need:

| Question | Where to find it |
|---|---|
| Manager host name or IP address | The server your Wazuh manager runs on |
| Deploy key | The enrollment password in `/var/ossec/etc/authd.pass` on the manager. Press Enter if your manager does not use one |
| Groups | Names of groups that already exist on the manager, separated by commas. Press Enter for `default` |

The manager must accept TCP ports 1514 and 1515 from this server.

## Run

Pick it from the [menu](../README.md#quick-start), or run it as root in a
terminal:

```bash
/opt/server-scripts/server-wazuh-agent/server-wazuh-agent.sh
```

There is nothing to install or configure first. It asks questions, so it cannot
be scheduled.

## What it does

1. Checks that the manager can be reached, then asks for the rest of the details.
2. Shows a summary. Nothing is changed until you say yes.
3. Adds the Wazuh 4 package repository, after checking that its signing key is
   Wazuh's, and installs `wazuh-agent`.
4. Enrolls the server under its host name. If the manager refuses, it shows the
   reason.
5. Starts the agent, sets it to start with the server, and waits for it to
   connect.

If the agent is newer than your manager, it offers to install the version that
matches.

The deploy key is hidden as you type and is never shown or logged. The agent keeps
it in `/var/ossec/etc/authd.pass`, readable by root and the `wazuh` group only, so
that it can enroll again if needed.

The exit status is 0 if it finished or you cancelled, 1 if a step failed, and 2 if
it could not run.

## Change the manager or groups

Run it again and answer yes to enrolling again. If the new details do not work, the
old ones are put back.

The manager may refuse a name it already has. Remove the old entry on the manager
first, or change only the groups, which you can do in the Wazuh dashboard without
enrolling again.

## Update the agent

An agent must not be newer than its manager, so the package is held and normal
updates skip it. After updating the manager, run:

```bash
apt-mark unhold wazuh-agent
apt update
apt install --only-upgrade wazuh-agent
apt-mark hold wazuh-agent
```

## Limits

- **Wazuh 5 is not supported.** It replaces the manager address and key with an
  enrollment token. If the manager only accepts Wazuh 5 agents, the script says so
  and changes nothing.
- It does not run on the manager itself, because installing the agent there would
  remove the manager.
- It sets up one manager address. Add others in `/var/ossec/etc/ossec.conf`.
- Enrolling again replaces the `<server>` and `<enrollment>` settings in that file.
