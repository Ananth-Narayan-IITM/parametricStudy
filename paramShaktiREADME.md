# ParamShakti connection guide

How to reach the ParamShakti cluster (IIT Madras) from the workstation that runs
`allParametric`, in a way the parametric study tools can reuse without
prompting for a password or OTP on every command.

Everything here was checked against the cluster on 2026-12-14 unless a step is
marked **untested**.  Replace `am24d038` with your own cluster user name.

## Contents

1. [Overview](#1-overview)
2. [Facts about the cluster](#2-facts-about-the-cluster)
3. [SSH key (optional, workstation to login node)](#3-ssh-key-optional-workstation-to-login-node)
4. [`~/.ssh/config` entry](#4-sshconfig-entry)
5. [Open the connection](#5-open-the-connection)
6. [Check the connection](#6-check-the-connection)
7. [Close the connection](#7-close-the-connection)
8. [How login-node to compute-node SSH works](#8-how-login-node-to-compute-node-ssh-works)
9. [Verification script](#9-verification-script)
10. [Troubleshooting](#10-troubleshooting)
11. [Security rules](#11-security-rules)

---

## 1. Overview

ParamShakti login needs a password, a Google Authenticator code and sometimes a
captcha.  Those steps cannot, and must not, be automated.  Instead:

1. You authenticate **once**, by hand.
2. SSH keeps that authenticated connection open in the background (a
   *ControlMaster*).
3. Every later `ssh`, `rsync` and `scp` to the host alias `paramshakti` reuses
   that connection with no prompt, until you close it or it expires.

```text
workstation                        login node                 compute node
-----------                        ----------                 ------------
ssh -fN paramshakti  ── password + OTP ──►  loginNN
(master stays open)
ssh paramshakti cmd  ── reuses master ───►  loginNN  ── ssh rscnNNN ──►  rscnNNN
rsync … paramshakti:  ── reuses master ──►  /scratch (shared Lustre, seen by all nodes)
```

## 2. Facts about the cluster

| Item | Value |
|---|---|
| Host | `paramshakti.iitm.ac.in` |
| SSH port | `4422` (not 22) |
| Authentication | password + Google Authenticator (+ captcha when shown) |
| Login nodes | `login03`, `login04`, ... (the name changes between logins) |
| Compute nodes | `rscn001`-`rscn476` (48 cores, 190 GB), `rshm*` high memory, `rsgpu*` GPU |
| Shared file systems | `/home` (50 GB quota) and `/scratch` (200 GB quota), Lustre, visible from login and compute nodes |
| Containers | `module load apptainer` (1.4.1); Docker is not available |
| Partitions | `debug` (2 h), `small`/`medium`/`large` (2 days), `himem` (1 day), `sgpu`/`gpu` (2 days) |

Check your own quotas:

```bash
ssh paramshakti 'lfs quota -h -u $USER /home; lfs quota -h -u $USER /scratch'
```

Interactive logins that you already use (for example with X11 forwarding) keep
working as before:

```bash
alias paramAnanth='ssh -X am24d038@paramshakti.iitm.ac.in -p 4422'
```

## 3. SSH key (optional, workstation to login node)

Password plus OTP is enough for the ControlMaster method in section 5, so a key
is **not required**.  A key is only useful if the login node accepts public
key authentication.  Whether ParamShakti does is **untested**; the test is
below.  If the key is rejected you lose nothing.

Create a dedicated key (separate from the keys used for other machines):

```bash
ssh-keygen -t ed25519 -a 64 -f ~/.ssh/id_ed25519_paramshakti \
           -C "paramshakti-$(whoami)@$(hostname -s)"
# choose a passphrase; ssh-agent can hold it for the session
```

Authorize it on the cluster.  This needs an interactive login, so it asks for
the password and OTP:

```bash
ssh-copy-id -i ~/.ssh/id_ed25519_paramshakti.pub -p 4422 am24d038@paramshakti.iitm.ac.in
```

If `ssh-copy-id` is not available, append the public key by hand:

```bash
cat ~/.ssh/id_ed25519_paramshakti.pub | \
  ssh -p 4422 am24d038@paramshakti.iitm.ac.in \
  'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys'
```

Permissions on the cluster must be strict or `sshd` ignores the key:

```bash
ssh paramshakti 'chmod 700 ~ ~/.ssh; chmod 600 ~/.ssh/authorized_keys'
```

Test whether the login node accepts the key without asking for a password:

```bash
ssh -i ~/.ssh/id_ed25519_paramshakti -o IdentitiesOnly=yes \
    -o PreferredAuthentications=publickey -o BatchMode=yes \
    -p 4422 am24d038@paramshakti.iitm.ac.in hostname
```

A hostname means key login works.  `Permission denied (publickey)` means the
site requires the interactive prompts, and you must use the ControlMaster.
If the key does work, add `IdentityFile ~/.ssh/id_ed25519_paramshakti` and
`IdentitiesOnly yes` to the config block below.  Even then, MFA may still be
enforced at login, so do not rely on a key to skip it.

## 4. `~/.ssh/config` entry

Add this to `~/.ssh/config` on the **workstation**:

```sshconfig
Host paramshakti
    HostName paramshakti.iitm.ac.in
    User am24d038
    Port 4422
    ControlMaster auto
    ControlPath ~/.ssh/cm-%C
    ControlPersist 12h
    ServerAliveInterval 60
    ServerAliveCountMax 5
    PreferredAuthentications keyboard-interactive,password
    ForwardX11 no
```

| Option | Why |
|---|---|
| `ControlMaster auto` | The first connection becomes the master; later ones share it. |
| `ControlPath ~/.ssh/cm-%C` | `%C` is a short hash of the connection, so the socket path stays below the Unix socket length limit. |
| `ControlPersist 12h` | The master stays alive for 12 hours after the last use. Lower it if the site asks. |
| `ServerAliveInterval 60` | Keeps NAT and firewalls from dropping an idle master. |
| `PreferredAuthentications` | Matches password plus OTP prompts. If you set up a working key in section 3, put `publickey` first. |
| `ForwardX11 no` | X11 forwarding on a shared master only applies to the first connection. Use `paramAnanth` for GUI sessions. |

Restrict the file:

```bash
chmod 600 ~/.ssh/config
```

## 5. Open the connection

Authorize the connection by hand, once per work session:

```bash
ssh -fN paramshakti
```

You are asked for the password, the Google Authenticator code and, if shown,
the captcha.  After a successful login the command goes to the background
(`-f`) without running a remote command (`-N`).  The terminal is free again.

If the captcha does not work in a backgrounded login, log in normally and keep
that window open; it acts as the master:

```bash
ssh paramshakti
```

Any further `ssh paramshakti`, `scp` or `rsync` to `paramshakti:` now needs no
password or OTP.

## 6. Check the connection

```bash
ssh -O check paramshakti            # "Master running (pid=...)"
ssh paramshakti hostname            # returns loginNN with no prompt
ssh -O check paramshakti && echo OPEN || echo CLOSED
```

Make a script fail fast instead of hanging on a prompt:

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 paramshakti true \
    || { echo "ParamShakti connection is closed; run: ssh -fN paramshakti"; exit 1; }
```

`BatchMode=yes` forbids prompts, so a closed master produces an error rather
than a password request.

## 7. Close the connection

```bash
ssh -O exit paramshakti             # closes the master and the socket
```

If the master hangs or the socket is stale:

```bash
ssh -O stop paramshakti             # stop accepting new sessions, keep existing ones
ls ~/.ssh/cm-*                      # list the sockets
rm -f ~/.ssh/cm-*                   # remove a stale socket (only when no master is running)
pgrep -af "ssh.*paramshakti"        # find a leftover master process
```

Close the connection when you finish, on a shared workstation, and before
leaving the machine unattended.  Anyone with access to your account on the
workstation can use an open master.

## 8. How login-node to compute-node SSH works

Inside the cluster, the login node can reach compute nodes **while you hold a
job on them**.  This was verified against your own running job.

The mechanism is a cluster-provisioned key in your shared home directory:

| File on the cluster | Purpose |
|---|---|
| `~/.ssh/cluster` and `~/.ssh/cluster.pub` | Intra-cluster key pair created by the site |
| `~/.ssh/authorized_keys` | Contains the matching public key (comment `Warewulf`) |
| `~/.ssh/config` | Site settings for the cluster |

Leave these files alone.  Deleting or editing them breaks login-to-compute SSH
and job launching.  Home directories are on the shared Lustre, so the same keys
work on every node.

Reaching a compute node from the workstation goes **through the login node**:

```bash
ssh paramshakti ssh rscn048 hostname
```

The workstation does not connect to compute nodes directly.  A direct
`ssh -J paramshakti am24d038@rscn048 ...` failed with
`Host key verification failed`, because the workstation has never seen that
host.  The `ssh paramshakti ssh <node>` form avoids the problem, because the
login node already trusts the compute nodes.

Use the `/scratch` file system for case data.  The login node and compute nodes
see the same files, so `rsync` to the login node is enough and there is no
second copy to the compute node:

```bash
rsync -a --info=progress2 ./case/ paramshakti:/scratch/am24d038/.parametricWork/case/
```

## 9. Verification script

Save as `checkParamShakti.sh` (anywhere on the workstation) and run it after
`ssh -fN paramshakti`.  It only reads; it submits no jobs.

```bash
#!/bin/bash
# Verifies the ParamShakti ControlMaster connection and basic cluster readiness.
H=${1:-paramshakti}
# Directory on the cluster that holds the SIF and the overlay (override with CDIR=...)
CDIR=${CDIR:-'$HOME/Codes/Containers/DAFoam/apptainer'}
SIFN=${SIFN:-dafoam-stable-v6.sif}
OVLN=${OVLN:-dafoam-dev-overlay.img}
ok(){ printf '  [ OK ] %s\n' "$1"; }
no(){ printf '  [FAIL] %s\n' "$1"; FAIL=1; }
FAIL=0

echo "1. Master connection"
ssh -O check "$H" 2>/dev/null && ok "ControlMaster running" \
  || { no "no master; run: ssh -fN $H"; exit 1; }

R(){ ssh -o BatchMode=yes -o ConnectTimeout=10 "$H" "$@"; }

echo "2. Non-interactive command"
LOGIN=$(R hostname 2>/dev/null) && ok "login node: $LOGIN" || no "cannot run a command"

echo "3. Quotas"
R 'lfs quota -h -u $USER /home | tail -1; lfs quota -h -u $USER /scratch | tail -1' 2>/dev/null \
  | sed 's/^/       /'

echo "4. Apptainer module"
R 'module load apptainer 2>/dev/null; apptainer --version' 2>/dev/null \
  | grep -q . && ok "apptainer available" || no "apptainer module missing"

echo "5. Container image and overlay"
R "ls -lh $CDIR/$SIFN $CDIR/$OVLN" 2>/dev/null | sed 's/^/       /'
R "test -f $CDIR/$SIFN" 2>/dev/null && ok "SIF present" || no "SIF missing: $CDIR/$SIFN"
R "test -f $CDIR/$OVLN" 2>/dev/null && ok "overlay present" || no "overlay missing: $CDIR/$OVLN"

echo "6. OpenFOAM inside the container"
R "module load apptainer >/dev/null 2>&1;
   apptainer exec --cleanenv --overlay $CDIR/$OVLN:ro $CDIR/$SIFN bash -c \
   'source /home/dafoamuser/dafoam/loadDAFoam.sh >/dev/null 2>&1; command -v simpleFoam; echo \$WM_PROJECT_VERSION'" \
   2>/dev/null | sed 's/^/       /'

echo "7. Login to compute-node SSH (only if you hold a job)"
NODE=$(R 'squeue -u $USER -h -t R -o %N | head -1' 2>/dev/null)
if [ -n "$NODE" ]; then
  R "ssh -o BatchMode=yes -o ConnectTimeout=8 $NODE hostname" 2>/dev/null \
    | grep -q . && ok "reached $NODE through the login node" || no "cannot reach $NODE"
else
  echo "       no running job; skipped (start one with srun/sbatch to test)"
fi

echo
[ "$FAIL" = 0 ] && echo "All checks passed." || echo "Some checks failed."
exit $FAIL
```

Notes:

* The SIF and overlay are expected in `~/Codes/Containers/DAFoam/apptainer` on
  the cluster.  Override with `CDIR=... SIFN=... OVLN=... bash checkParamShakti.sh`.
  The overlay is opened read-only (`:ro`) so the check cannot change it and
  does not clash with a running job.
* Run it with `bash checkParamShakti.sh`, or pass another host alias as the
  first argument.  The first step fails right away when the master is not open.
* `$USER` inside the single-quoted remote commands is expanded on the cluster,
  so the cluster user name is used automatically.

One-line checks:

```bash
ssh paramshakti 'module load apptainer; apptainer --version'
ssh paramshakti 'sinfo -s'
ssh paramshakti 'squeue -u $USER'
ssh paramshakti 'scontrol show node rscn048 | grep -E "CPUTot|RealMemory|CPUAlloc"'
```

## 10. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Every `ssh paramshakti` asks for a password and OTP | No master is running, or `ControlMaster` is missing from the config | `ssh -fN paramshakti`; check section 4 |
| `ssh -O check` says `Control socket connect(...): No such file or directory` | The master has expired or was closed | Open it again (section 5) |
| `ControlSocket ... already exists, disabling multiplexing` | A stale socket file | `ssh -O exit paramshakti; rm -f ~/.ssh/cm-*` and reopen |
| `unix_listener: path ... too long for Unix domain socket` | `ControlPath` is too long | Use `~/.ssh/cm-%C` as in section 4 |
| `Connection timed out` or `Connection refused` | Wrong port, VPN or campus network not available | Use port 4422 and the IITM network or VPN |
| `Permission denied (publickey)` with a key | The site does not accept this key at login | Use the ControlMaster with interactive login instead |
| `Host key verification failed` for `rscn...` | Direct jump from the workstation to a compute node | Use `ssh paramshakti ssh rscn048 ...` |
| `ssh rscn048` from the login node asks for a password | You hold no job on that node, or `~/.ssh` permissions changed | Request a job first; `chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys ~/.ssh/cluster` |
| Master drops after idle time | Firewall closes idle connections | Keep `ServerAliveInterval 60`; check the site's idle timeout |
| `disk quota exceeded` on build or rsync | Home quota full | Work in `/scratch`; see the Apptainer build notes |
| Script hangs on a prompt | Missing `BatchMode=yes` | Add `-o BatchMode=yes` to the `ssh`/`rsync -e` command |

`rsync` through the master:

```bash
rsync -a -e "ssh -o BatchMode=yes" ./case/ paramshakti:/scratch/am24d038/case/
```

## 11. Security rules

* Never store the password, the OTP secret or a captcha solution in a script,
  and do not try to generate OTP codes automatically.  The login controls are
  intentional, and automating around them may break the site's usage policy.
  If you need unattended access, ask the ParamShakti administrators for an
  approved method.
* Never commit private keys, `~/.ssh/cluster`, or the `.ssh-dafoam` directory to
  git.  The workstation helper `daFoamContainer` copies keys into
  `~/.ssh-dafoam` for containers; keep that directory out of version control.
* Close the master (section 7) when you stop working or leave the workstation.
* Do not run heavy work on login nodes.  Compile, build images and run solvers
  on compute nodes (`srun` or `sbatch`).
* Keep files in `/scratch` and watch the quotas; `/scratch` may be purged for
  old files, so copy results you want to keep to a permanent location.
