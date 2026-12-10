# tmbox

A private Time Machine destination on Hetzner, set up by one shell script from a
Mac that has nothing installed.

```zsh
curl -fsSLO https://github.com/lab22poland/tmbox/releases/download/v0.3.0/tmbox.zsh
curl -fsSLO https://github.com/lab22poland/tmbox/releases/download/v0.3.0/tmbox.zsh.sha256
shasum -a 256 -c tmbox.zsh.sha256    # must print "tmbox.zsh: OK"
less tmbox.zsh && zsh tmbox.zsh setup
```

The digest is published twice: as the `tmbox.zsh.sha256` asset on the release,
and in the repository itself at
[`dist/tmbox.zsh.sha256`](dist/tmbox.zsh.sha256) under the `v0.3.0` tag. The
file is the line `shasum -a 256` itself prints, so `shasum -c` checks it
directly when both files are in the same directory. The build is reproducible,
so `make dist` on a checkout of the tag produces the same digest.

The one-liner form works too, and is offered second on purpose:

```zsh
curl -fsSL https://github.com/lab22poland/tmbox/releases/download/v0.3.0/tmbox.zsh | zsh -s -- setup
```

At the end, Time Machine is backing up to an appliance in your own Hetzner
account, encrypted at rest, reachable only through an encrypted tunnel from your Mac,
costing about **€17.39/month at 2 TB**. You need a Mac, an administrator
password and a payment card. You do not need a Hetzner account yet, a package
manager, or any idea what a sparsebundle is.

> **Status: 0.3.0 is the current release.** It builds the appliance, connects
> your Mac to it over the transport you choose, points Time Machine at it,
> starts the first backup, watches it every hour, and gives you commands to
> check, repair, restart, unlock and remove it. It has been run end to end on a
> stock macOS 26 install with nothing added. It does **not** yet unlock the
> appliance by itself after a reboot, produce a recovery card, or support
> restoring from macOS Recovery.
> Read [Limitations](#limitations) before you rely on it; what changed in each
> release is in the [changelog](CHANGELOG.md).

## What it builds

```mermaid
flowchart LR
  subgraph mac["Your Mac"]
    script["tmbox.zsh (zsh 5.9)<br/>curl, plutil, ssh, osascript"]
    tm["Time Machine"]
  end
  subgraph hz["Hetzner, your own account"]
    api["Hetzner API"]
    subgraph cax["CAX11, Debian 13, arm64"]
      samba["Samba + vfs_fruit"]
      zfs["ZFS, natively encrypted"]
      loop["loop device, direct-io asserted"]
    end
    box[("Storage Box<br/>tank.img container")]
  end
  script -->|"REST over HTTPS"| api
  script -->|"ssh: setup, unlock, status"| cax
  tm <-->|"SMB 3.1.1 in a tunnel:<br/>SSH, WireGuard or Tailscale"| samba
  samba --> zfs --> loop -->|"CIFS"| box
```

Every layer above was measured on real hardware before it was written into the
installer.

In your Hetzner account, `tmbox setup` creates one CAX11 server, one reserved
IPv4 address, one Cloud Firewall, one registered SSH key and one Storage Box,
all labelled `tmbox=1`. On your Mac it creates:

| What | Where |
|---|---|
| State, credentials, SSH keys, pinned host key, transcript | `~/.config/tmbox/` (or `$XDG_CONFIG_HOME/tmbox/`) |
| The tunnel's LaunchDaemon | `/Library/LaunchDaemons/pl.lab22.tmbox.tunnel.plist` |
| The tunnel's helper, key and pinned host key | `/Library/Application Support/tmbox/` |
| The tunnel's log | `/Library/Logs/tmbox/tunnel.log` |
| A loopback alias the SMB client needs | `127.0.0.2` on `lo0` |
| A Time Machine destination | `smb://tmuser@127.0.0.2/tm-<mac-name>` |

With the WireGuard or Tailscale transport the tunnel's files and the address
are different - see [Choosing a transport](#choosing-a-transport).

tmbox does not install itself as a command. Keep `tmbox.zsh` and run it with
`zsh tmbox.zsh <command>`; the rest of this page writes that as `tmbox
<command>`. An alias does the same: `alias tmbox='zsh ~/tmbox.zsh'`.

## Choosing a transport

Setup asks how this Mac should reach the appliance. Both ways are encrypted end
to end, and in neither is SMB ever exposed to the internet.

| | SSH tunnel (default) | WireGuard | Tailscale |
|---|---|---|---|
| Installs on the Mac | nothing | `wireguard-tools` from Homebrew, with your agreement - or the WireGuard app from the App Store | the Tailscale app, if it is not there already, with your agreement |
| Survives an address change | no: a running backup stops, and with the firewall pinned the Mac is locked out until `tmbox doctor --fix` | yes: the tunnel follows the Mac, and connections inside it carry on | yes, the same way |
| Time Machine talks to | `127.0.0.2` (a loopback alias) | `10.209.77.1` (the appliance's end of the tunnel) | the appliance's address in your tailnet |
| Opens on the firewall | tcp/22 from your address, or from any with `tmbox firewall any` | the same, plus udp/51820 from any address | the same, plus udp/41641 from any address |
| Depends on | nothing else | nothing else | your Tailscale account, and the Mac being on that tailnet |

**Pick WireGuard if your Mac's public address changes often** - a phone's
hotspot, LTE or 5G, a laptop that moves between networks. Measured in a test
guest: changing the Mac's WireGuard source address three times during a backup,
the appliance followed each change and the backup completed. The SSH tunnel is
one TCP connection tied to the old address, and ends with it.

With WireGuard, tmbox runs `wireguard-go` as a LaunchDaemon of its own
(`pl.lab22.tmbox.wireguard`), so the tunnel is up before anyone logs in and
restarts if it dies. Only the appliance's address is routed through it, so it
runs alongside any other VPN. On the appliance, an nftables guard lets only
Samba, SSH and ping through the tunnel, and only from this Mac's tunnel address.
WireGuard does not answer anything that does not carry this Mac's key, so its
open port shows nothing to anyone else. If you use the App Store app instead,
setup writes a configuration for you to import; switch on On-Demand in the app,
or the tunnel is not up after a restart.

**Tailscale** suits a Mac that already runs it. The appliance joins your
tailnet with an auth key you make in Tailscale's admin console; tmbox sends it
to the appliance on standard input and keeps no copy. Tailscale is on one
tailnet at a time, so **while you have it switched to another tailnet, or
logged in to another control server, the appliance is out of reach** and
backups fail until you switch back - `tmbox doctor` says so in those words. If
you switch tailnets, prefer WireGuard: it runs alongside Tailscale and does not
care which tailnet that is on. Two more things to know:

- Disable key expiry for the appliance in the admin console's Machines list, or
  use a tagged auth key, whose machines do not expire. Otherwise the appliance
  leaves the tailnet when its key expires; `tmbox doctor` warns while it can.
- If your tailnet has access rules, they have to let this Mac reach the
  appliance on tcp/445 and tcp/22.

**Changing your mind later** is `tmbox transport ssh`, `tmbox transport
wireguard` or `tmbox transport tailscale`: it sets up the new transport, points Time Machine at the same share
through it, and only then removes the old one. The backups stay where they are,
and Time Machine continues the same history - measured across WireGuard → SSH →
WireGuard, with incremental backups in between.

The SSH account and its restricted key are set up on the appliance whichever
you choose, because they are also the restore path.

## Requirements

- A Mac running macOS 26 or later. Nothing else - no Homebrew, no Xcode tools -
  unless you choose the WireGuard transport, which needs Homebrew or the
  WireGuard app, or Tailscale, which needs the Tailscale app and an account.
  tmbox refuses to run on an older macOS, because nothing it does has been
  checked there. Nothing on the Mac side is specific to Apple silicon, but only
  Apple silicon has been tested.
- An administrator account. macOS asks for your password through `sudo`, to
  bind port 445 on the loopback alias, install the tunnel's LaunchDaemon and set
  the Time Machine destination. The password goes to `sudo`; tmbox never sees
  or stores it.
- A payment card. Hetzner account creation is the one step nobody can automate
  for you; the script opens the page and waits.
- Full Disk Access for the terminal app you run setup in (Terminal, iTerm,
  kitty, …), in System Settings → Privacy & Security → Full Disk Access. macOS
  accepts a new Time Machine destination only from a program that has it, and
  there is no command-line way to grant it. Setup checks before it creates
  anything and stops if it is missing. Quit and reopen the terminal app after
  switching it on; a running app does not pick up the change. It is needed for
  that one step: once setup has finished you can switch it off again, and
  `tmbox status` then shows the backup history as not readable rather than
  empty.

## Usage

```
tmbox <command> [options]
```

Run with no command, or with `--help`, for the full usage text.

### Commands

**`tmbox setup`** builds everything, in nine steps: capacity and a name for this
Mac, the Hetzner account, an API token, a confirmation screen with the monthly
cost, provisioning, the appliance bootstrap, the tunnel, the Time Machine
destination, and the first backup. Nothing is created in Hetzner before you
confirm on the cost screen, and the prices shown there are read live from
Hetzner's API. Every step records what it did, the moment it does it, so setup
can be stopped at any point and run again. On a Mac that already has an
appliance, or part of one, it shows what exists and asks once whether to
continue; it does not ask again for the size, the name or the location, and
creates only what is missing. Before it connects to the appliance it re-pins
the firewall if this connection's public address has changed, and it re-reads
the share password from the appliance if the copy on this Mac differs. Before
the first backup it measures this connection's upload and offers to cap backups
at 80% of it - see `tmbox limit`. Needs a terminal unless run with
`--non-interactive`.

**`tmbox status`** answers four questions - is a backup running, when was the
last one, is the tunnel up, how full is the appliance - and shows the upload
limit and the monthly cost. The cost is read live from Hetzner for the server
and Storage Box that actually exist, so a price change or a rescale in the
Console shows up; it is broken down into server, IPv4 and Storage Box, and the
figure from setup is shown next to it when the two differ. It is read-only and
never changes anything. It still works when the appliance is unreachable, and
says so.

**`tmbox doctor [--fix]`** runs every known failure as a named check: the
tunnel daemon, whether Samba actually answers through the tunnel (it sends a
real SMB2 negotiate, not just a TCP connect), whether the tunnel has been
dropping and restarting, whether the firewall still allows this Mac's current
public address, whether the appliance is locked, the ZFS pool's health, the
Storage Box mount, the loop device, whether writes still reach the Storage Box,
whether the connection to the Storage Box is up and to the host its name points
to now, whether the appliance could follow the Storage Box to a new host,
whether the kernel the appliance boots next has ZFS, whether the appliance's
watchdog is on, whether background checks are on, Samba, free space, stale
Samba sessions, whether the upload limit is in force, the Time Machine
destination, Time Machine encryption and the last backup - a warning when it is
two days old, a failure at seven, three days before Time Machine says anything.
With WireGuard or Tailscale it checks that transport instead of the SSH tunnel
- for Tailscale also whether it is on, on the right tailnet, connected directly
or through a relay, and whether the appliance's key is about to expire - and a
stale route that sends the appliance's address around the tunnel.

With `--fix` it repairs the faults that are safe to repair without asking: it
re-pins the firewall to this Mac's current address, clears stale Samba
sessions by restarting Samba, restarts a tunnel that is down, turns SMB
multichannel off on an appliance built before 0.1.3 - only while no backup is
running, since that restarts Samba too - re-applies an upload limit that is
recorded but not in force, lets this Mac's new tailnet address through the
appliance's guard, and removes a stale route to the appliance. On the
appliance it installs what lets the connection to the Storage Box follow the
box to a new host (`keyutils`) and what gives every kernel update a ZFS module
(the kernel headers metapackage), finishes an interrupted package installation,
and builds ZFS for the next kernel if it is missing. If the Storage Box refuses
the appliance's login, it gives the subaccount a new password through the API
and hands it to the appliance. It installs the appliance's watchdog, which
stops Samba while writes cannot reach the Storage Box - so Time Machine fails
at once instead of waiting an hour on each attempt - and starts it again when
they can, and it turns on background checks on this Mac.
Everything else is reported with the command that would fix it.

Exit status, so it can run from cron or a monitoring job:

| Code | Meaning |
|---|---|
| 0 | Every check passed |
| 1 | At least one check failed |
| 2 | Warnings only, nothing broken |
| 3 | This Mac has no appliance recorded, so nothing was checked |

**`tmbox unlock`** sends the ZFS passphrase to an appliance that has rebooted,
so it can serve the share again. It first asks the appliance whether it is
locked, and does nothing if it is not. The passphrase comes from the copy this
Mac saved during setup, from `--zfs-passphrase`, or from a prompt, in that
order, and it travels over SSH on standard input - never on a command line and
never into a file on the appliance. It then reports whether Samba came back.
Exit status: 0 unlocked or already unlocked, 3 no appliance recorded, 4 the
appliance did not answer, 5 the passphrase was not accepted, 6 no passphrase
available.

**`tmbox restart [--yes]`** reboots an appliance that is stuck - `tmbox
doctor` says writes no longer reach the Storage Box, or the appliance does not
answer - and unlocks it. A write the Storage Box cannot take waits rather than
fails, and a reboot can hang on it, so when the appliance is still up after
three minutes tmbox resets the server through the Hetzner API. It asks first:
whatever the appliance had not yet written to the Storage Box is lost, while
backups that completed before it got stuck are not affected. Exit status: 0
restarted and unlocked, 3 no appliance recorded, 4 it did not come back, 5 it
could not be reset; otherwise that of `tmbox unlock`.

**`tmbox watch [on | off]`** checks the appliance every hour in the
background, and tells you when something fails. macOS itself says nothing until
there has been no backup for ten days. The check is `tmbox doctor`, run by a
LaunchAgent (`~/Library/LaunchAgents/pl.lab22.tmbox.watch.plist`) from a copy
of tmbox in `~/.config/tmbox/`. A failure brings up a dialog that names it,
with a **Fix…** button that opens Terminal on `tmbox doctor --fix`, so you see
every step. `--fix` repairs only what cannot harm your backups; it never
reboots, resets, rolls back or deletes anything, and a test pins that. If the
fault is writes stuck on the Storage Box, the dialog names `tmbox restart` as
the next step, and leaves running it to you. The same problem is shown again
after a day; when it clears, you get one notification saying so. Setup offers
to turn it on, and `tmbox doctor --fix` turns it on and keeps the copy current.
It needs no Full Disk Access: when it cannot read Time Machine's own record, it
reads the date of the last backup from the share. When it is turned on, macOS
says "“tmbox-watch” can run in the background": that is this agent, listed
under System Settings → General → Login Items & Extensions next to
`tmbox-tunnel`. macOS shows only the name there, without a description, since
tmbox is a script and not a signed app.

**`tmbox limit [Mbit/s | auto | off]`** caps how much of this connection's
upload a backup may take. Time Machine sends as fast as the line allows, and on
a line with a deep buffer in the modem - LTE and 5G especially - that makes
everything else on the network slow down or drop while a backup runs. With no
argument it shows the limit in force; `tmbox limit 20` caps backups at
20 Mbit/s, `auto` measures the upload with macOS's own `networkQuality` and
takes 80% of it, and `off` removes the cap. The limit is applied on the
appliance, to the tunnel's traffic only, and survives its reboots; nothing on
this Mac changes. `auto` refuses while a backup to the appliance is running,
because it would measure only what that backup leaves over. The usable upload
under load is often well below what a speed test shows, so if the network still
suffers during a backup, lower the number. Appliances built before 0.1.4 get
the shaper the first time this is run.

**`tmbox firewall [any | pin]`** shows or changes who may reach the
appliance's SSH. By default the Hetzner firewall admits only this Mac's public
address, and setup and `tmbox doctor --fix` re-pin it when the address changes.
On a connection whose address keeps changing - a phone's hotspot, LTE, 5G -
every change locks the Mac out until then, and with the SSH tunnel the backups
stop. `tmbox firewall any` opens SSH to every address instead: the appliance's
sshd accepts no passwords, only tmbox's two keys, and the one this Mac keeps
for the tunnel can open a single forward to Samba and nothing else. SMB itself
is never opened to the internet either way. `tmbox firewall pin` limits it to
this connection's address again, and with no argument the command shows the
rules Hetzner has in force.

**`tmbox transport [ssh | wireguard | tailscale]`** shows how backups reach the appliance
and whether SMB answers through it, or switches to the other transport. See
[Choosing a transport](#choosing-a-transport). It refuses while a backup to the
appliance is running, and needs Full Disk Access, like setup, because it points
Time Machine at the new address.

**`tmbox tunnel <action>`** manages the LaunchDaemon that carries SMB over SSH,
or over WireGuard when that is the transport. With Tailscale, which tmbox does
not run, only `status` applies.
Actions: `install`, `uninstall`, `start`, `stop`, `restart`, and `status` (the
default). Setup installs the tunnel itself; these are for repair. A stopped
tunnel means failed backups until it is started again.

**`tmbox destroy [--delete-storage-box] [--yes]`** tears the appliance down and
then audits your Hetzner project against the API. See
[Uninstalling](#uninstalling).

**`tmbox help`** and **`tmbox version`** do what they say.

### General options

| Option | Effect |
|---|---|
| `-h`, `--help` | Usage text |
| `-V`, `--version` | Version, and build date for the built file |
| `-v`, `--verbose` | Show on screen everything the transcript records |
| `-q`, `--quiet` | Errors only |
| `--no-color` | No ANSI colour. `NO_COLOR` is honoured too |

### Running unattended

Every question tmbox asks can be answered in advance: by its own flag, by
`--yes` for the ordinary confirmations, by an environment variable, or by an
answers file. Precedence is flag, then environment, then answers file, then the
prompt's own default.

| Option | Effect |
|---|---|
| `-y`, `--yes` | Accept every ordinary confirmation. It never answers the one that deletes the Storage Box |
| `-n`, `--non-interactive` | Never prompt. A missing answer is an error that names the flag that would have supplied it |
| `--answers FILE` | Answers as `KEY=value`, one per line. Lines starting with `#` are comments |
| `--show-answers` | Print the answers in force, secrets masked, then exit |
| `--dry-run` | Setup stops after the cost screen; nothing is created in Hetzner |

Setup answers:

| Flag | Meaning |
|---|---|
| `--capacity` | `1TB`, `2TB`, `4TB`, `5TB` or `10TB`. tmbox picks the smallest Storage Box that fits |
| `--region` | A location Hetzner offers CAX11 in, such as `fsn1`, `nbg1` or `hel1`. The menu is built from the API |
| `--mac-name` | The name of this Mac's share. Reduced to `a-z`, `0-9` and `-`, 24 characters at most |
| `--hetzner-token` | The Hetzner Cloud API token, with Read & Write permission |
| `--container-mb` | Size of the pool's container file in MiB. Defaults to 95% of the Storage Box |
| `--backup-wait` | Minutes to watch the first backup. `0` starts it and returns; unset watches until it ends |
| `--zfs-passphrase` | The appliance's dataset passphrase, for `tmbox unlock` |
| `--uplink-limit` | Cap backups at this many Mbit/s; `auto` takes 80% of a measured upload, `off` sets no cap. Default `auto` |
| `--admin-cidr` | Who may reach the appliance's SSH: `auto`, this connection's address only, or `any`. See `tmbox firewall`. Default `auto` |
| `--transport` | How backups reach the appliance: `ssh`, `wireguard` or `tailscale`. Default `ssh` when unattended |
| `--wireguard-client` | WireGuard on this Mac: `brew` (tmbox installs and runs it) or `app` (the App Store app) |
| `--tailscale-authkey` | The auth key the appliance joins your tailnet with. Never printed or stored |

Any answer can also be given as `TMBOX_ANSWER_<KEY>` in the environment, for
example `TMBOX_ANSWER_CAPACITY=2TB`.

`--fix` (for `doctor`) and `--delete-storage-box` (for `destroy`) are described
with their commands.

One thing still needs a person or a policy: administrator rights. Unattended,
run tmbox under `sudo` or from an account with passwordless `sudo`, or it stops
at the step that needs them.

```zsh
tmbox setup --capacity 2TB --region fsn1 --mac-name studio --yes
TMBOX_ANSWER_HETZNER_TOKEN=... tmbox setup --non-interactive --answers ./studio.answers
```

## What it costs

About **€17.39 a month at 2 TB**, net of VAT, at Hetzner's prices in October
2026: a CAX11 server (€5.99), its IPv4 address (€0.50) and a BX21 Storage Box
(€10.90). 4 TB lands on the same Storage Box tier and costs the same. 1 TB, on
a BX11 (€3.20), comes to €9.69.

Everything is billed by Hetzner to your own account; nothing is hosted or
billed by us. Setup reads the current prices from Hetzner's API and shows the
total before it creates anything, so the figure on that screen is the one that
counts. Afterwards `tmbox status` reads them again each time it runs. The
Hetzner Console shows the server and the Storage Box on separate pages and the
IPv4 address on neither, so its pages add up to €0.50 less than tmbox's total.
Hetzner bills hourly against a monthly cap, and VAT is added according to your
account's country.

<a id="limitations-in-010"></a>

## Limitations

Read these before you trust it with your only backup.

- **A rebooted appliance stops your backups until you unlock it.** The
  appliance comes up with its encrypted dataset locked, because the key is
  never stored on it. Nothing unlocks it automatically yet. Until you run
  `tmbox unlock` from your Mac, Time Machine has nowhere to write. `tmbox
  status` and `tmbox doctor` both report a locked appliance.
- **Restoring needs a working Mac.** To reach your backups you need a Mac with
  tmbox's state (`~/.config/tmbox/`, which holds the keys, the address and the
  credentials) and the ZFS passphrase. Restoring from macOS Recovery is not
  supported and has not been tested. No release has yet been tested
  restoring; testing so far has covered backing up.
- **The ZFS passphrase exists only on the Mac that ran setup**, in
  `~/.config/tmbox/secrets/zfs-passphrase`. If that Mac is lost, so are the
  backups: nobody, including us, can unlock the appliance without it. tmbox
  does not produce a recovery card yet, so **copy that file - better, the whole
  `~/.config/tmbox/` directory - somewhere durable that does not depend on
  this Mac**, such as a password manager or an encrypted drive kept elsewhere.
- **Time Machine's own encryption cannot be turned on for you.** macOS has no
  command-line way to set it, so tmbox cannot. Your data is still encrypted at
  rest by ZFS on the appliance, so the Storage Box holds nothing readable; but
  while the appliance is unlocked, anyone with root on it could read the
  backups. Time Machine's encryption is the layer that excludes everyone else.
  tmbox reports whether it is on. To turn it on: System Settings → General →
  Time Machine, remove the tmbox destination, add it again and tick **Encrypt
  Backup Disk**. If macOS asks for the share's credentials, the user is
  `tmuser` and the password is in `~/.config/tmbox/secrets/samba-password`.
  Keep the encryption password you choose; tmbox does not store it, and it
  cannot be recovered.
- **A rebuilt appliance can need a Mac restart.** Once this Mac has backed up
  to one appliance, a destination pointing at a rebuilt one can fail every
  backup with an authentication error until the Mac restarts - even under a
  different Mac name, and even if the old destination was removed first. tmbox
  cannot clear this. It warns you when it replaces an old destination itself;
  if you removed it by hand or chose a different name, restart the Mac before
  the first backup.
- **The firewall is pinned to your Mac's public IP address** unless you choose
  otherwise. When that address changes - a new ISP lease, another network -
  backups stop. Run `tmbox doctor --fix` to re-pin it; that needs the Hetzner
  API token this Mac saved during setup. On a connection whose address changes
  often, `tmbox firewall any` (or `--admin-cidr any` at setup) removes the pin.
- **A Storage Box that moves takes the backups with it, on appliances built
  by tmbox 0.2.2 or earlier.** Hetzner can move a Storage Box to another host;
  the appliance's connection to it can follow only with `keyutils` installed,
  which setup did not install until after 0.2.2. Without it the appliance keeps
  connecting to the old host and every write waits, while the pool still says
  ONLINE. Run `tmbox doctor --fix` once to install it. If it has already
  happened, `tmbox doctor` says so, and `tmbox restart` recovers.
- **macOS 26 or later only, and one server type.** The appliance is always a
  Hetzner CAX11 (Arm64) running Debian 13.

## Security model

- **SMB is never exposed to the internet.** The Hetzner firewall allows only
  SSH and ping - from your Mac's public address by default, or from any
  address after `tmbox firewall any` - plus the WireGuard or Tailscale port
  when that is the transport. Samba is reached only through the tunnel: over
  SSH as one forward to the appliance's own loopback, and over WireGuard or
  Tailscale past an nftables guard that admits only this Mac's tunnel address.
  Samba requires SMB 3.1.1 with encryption on top of that.
- **The tunnel's key can do one thing.** On the appliance it is restricted to
  opening a single forward to Samba's port - no shell, no other forward.
- **Host keys are pinned.** The appliance's SSH host key is recorded on first
  connection, and a different key afterwards is refused. Hetzner recycles
  addresses, so trusting whatever answers would mean trusting the next holder
  of yours.
- **The encryption key is never stored on the appliance.** The ZFS passphrase
  is generated on your Mac and sent over SSH into `zfs load-key`'s standard
  input, so it exists on the appliance only in memory. That is why a disk,
  Storage Box or snapshot held by anyone else is ciphertext - and why a reboot
  locks the appliance.
- **No credential is ever passed on a command line**, where `ps` would show it.
  The Hetzner token reaches `curl` through a config read from standard input,
  and passwords travel on standard input or in mode-0600 temporary files. A
  test enforces this.
- **Credentials are files, not keychain items**, mode 0600 under
  `~/.config/tmbox/secrets/`. At rest they are protected by FileVault; while
  you are logged in, anything running as you can read them, exactly as with
  `~/.ssh`.

## Uninstalling

```zsh
tmbox destroy
```

This removes, in order: the tunnel from this Mac, the server (after stopping
Samba and closing the pool cleanly), its IPv4 address, the firewall and the SSH
key registered with Hetzner. It then asks the Hetzner API what is still there
and reports anything billing, so a resource tmbox failed to record is found
rather than forgotten. `--yes` answers its confirmation, for an unattended
teardown.

**The Storage Box is kept** - it holds your backups, and it keeps billing. So
are the credentials on this Mac, because without them the backups on that box
cannot be read. To delete the Storage Box as well:

```zsh
tmbox destroy --delete-storage-box
```

That asks a second, separate question before deleting anything, and `--yes`
never answers it; only `--delete-storage-box` does. There is no undo. Once the
Storage Box is gone, destroy also removes tmbox's credentials, keys and state
from this Mac.

destroy also removes the tunnel and the Time Machine destination from this Mac,
whether or not the Storage Box is kept; removing a destination deletes nothing
on it. That needs Full Disk Access for the terminal app, as setting it did; without
it destroy carries on and prints the `tmutil removedestination` command to run
later. If you set tmbox up again on the same Mac and the first backup fails with
an authentication error, restart the Mac: macOS can keep the old destination's
connection state for the 127.0.0.2 address until then.

## Why zsh

zsh has been the default login shell for new accounts since macOS 10.15, and
Apple has pointed developers at it in anticipation of `/bin/bash` going away.
The bash that ships is 3.2.57, frozen in 2007 because bash 4 moved to GPLv3 -
so `curl … | bash` on a Mac means an eighteen-year-old shell with no
associative arrays, byte-wise string lengths, and a deprecation notice over it.
Targeting `/bin/zsh` 5.9 is both the more capable choice and the more durable
one. The installer is macOS-only by definition - it drives `tmutil` - so
nothing is lost by not being portable to Linux.

The appliance half is a separate story: `appliance/bootstrap.sh` runs on Debian
under bash, because Debian does not ship zsh. `tools/lint.zsh` checks each half
with the interpreter it actually runs on and refuses zsh builtins in the Debian
half.

## Development

```zsh
make help      # every target
make check     # lint + unit tests, under /bin/zsh
make dist      # build dist/tmbox.zsh and its SHA-256
make demo      # render the interface without provisioning anything
```

Tests and lint both run under Apple's `/bin/zsh` on purpose: a check that passes
under a Homebrew zsh and fails under 5.9 is a check that did not run.

Changes are recorded in [CHANGELOG.md](CHANGELOG.md).

## Reporting a security issue

Please do not open a public issue. See [SECURITY.md](SECURITY.md).

## Licence

BSD-3-Clause. Copyright (c) 2026, Lab22 Poland Sp. z o.o. See [LICENSE](LICENSE).

tmbox is a backup destination for Apple Time Machine. It is not affiliated with
or endorsed by Apple Inc. or by Hetzner Online GmbH.
