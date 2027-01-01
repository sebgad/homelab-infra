# Vault and Admin Keys Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every playbook run needs the YubiKey, and no usable admin key lies on the PC any more. Ansible takes its key from the vault, logins by hand need the YubiKey, and the seven key files without a passphrase are gone.

**Architecture:** Part 1 gives all vaults a long random password that is stored encrypted to the YubiKey; a small script hands it to Ansible after PIN and touch. Part 2 moves the admin keys: one new key for Ansible is stored in `group_vars/all/vault.yml`. Ansible loads it into an SSH agent of its own that exists only during a run. A second key lives on the YubiKey and needs PIN and touch for every login. A small role writes both public keys to all seven machines and later removes the old ones.

**Tech Stack:** age 1.4 with age-plugin-yubikey 0.6, ansible-core 2.22.1 (`ssh_agent`, since 2.19), ansible-vault, OpenSSH 10 with FIDO2 keys, YubiKey 5 NFC (firmware 5.4.3).

**Spec:** the Design section below. There is no separate document.

## Design

```
ansible-playbook ── PIN + touch ──> vault password ──> key from the vault ──> agent for this run ──> all seven machines
ssh podman-server ── PIN + touch ──> key on the YubiKey ──> one machine
```

**The vault password** is random (160 bits, eight groups of four characters). It is stored in `inventories/vault-password.age`, which only the YubiKey can decrypt, in the vault for the recovery sheet, and in print on that sheet. Typed by hand with `--ask-vault-password` it works without the YubiKey.

**Machines:** podman-server, identity-server, nfs-server, dns-server, pve (root), podman-image-builder, audio-zhu.

Each of them gets these lines in the `authorized_keys` of its admin user:

```
ssh-ed25519 AAAA… homelab-ansible
verify-required sk-ssh-ed25519@openssh.com AAAA… homelab-admin
```

**Tested on 2027-01-01** against a local `sshd`:

| Finding | Consequence |
| --- | --- |
| A password script passed with `--vault-password-file` runs once per run and has a terminal, so it can ask for the PIN | one touch per playbook, and the PIN once after plugging in |
| `ansible-vault rekey --vault-id old@prompt --new-vault-password-file <script>` changes several vaults at once; the old password is refused afterwards | no vault has to be opened by hand |
| A key from a vault works with `ssh_agent = auto`, and no agent is left afterwards | the design holds |
| If `ansible_ssh_private_key` is set, Ansible no longer tries `ansible_ssh_private_key_file` | the key is stored under another name first and switched on only when all machines know it |
| A plain `ssh` in a task delegated to localhost can use that agent | the connection test in `proxmox_servers/firewall.yml` works without `-i` |
| `--syntax-check` still needs no vault password | Claude can keep checking playbooks |

**What this protects against, and what not:**

- Copied files, backups and a stolen PC give no admin access without the YubiKey and its PIN, or the recovery sheet. The password is too long to guess.
- No playbook can start unnoticed, because each start needs a touch. The PIN is asked for once after the YubiKey is plugged in; until it is unplugged, a touch alone is enough.
- While a playbook runs, its secrets are in the memory of the PC. Until about a minute afterwards, programs under your account could use its open connections.
- The Git history of `inventories/`, its copies and the old emergency stick hold vaults under the **old** password. Whoever has that one can still read the secrets of that time. This plan does not change those secrets.
- Machine keys stay as they are: `cert-push` on identity-server, root on nfs-server, and `id_ed25519_diag`.

**Left out:** a password for `sudo` on the servers. It would be in the same vault, so it only helps during a run.

**Not tested yet:** a real YubiKey with the plugin. Task 1 does that before anything is changed.

## Global Constraints

- **Claude never opens a vault, never sees the private key or the vault password, and never runs `ansible-playbook` against the production inventory except with `--syntax-check`.** Steps marked **Operator** are the user's; their commands are in fish syntax.
- Do not set `vault_password_file` in `ansible.cfg` or in the environment. Every Ansible command would ask for the YubiKey then, `--syntax-check` and the lint included.
- The vault password is never an argument of a command and never on the disk in plain text, only in `/dev/shm`.
- The old keys work until Task 8. Until then, reverting the switch commit in `inventories/` (Task 6, step 4) is the way back.
- Never use `exclusive` for `authorized_keys`: machines may have other keys there, Proxmox its own for example.
- This repository is public. Public keys belong in `inventories/`, addresses there or in `~/.ssh/config`.
- Names: `admin_ansible_private_key` (vault), `admin_ssh_keys` and `admin_retired_keys` (`group_vars/all/env.yml`), YubiKey key `~/.ssh/id_ed25519_sk_homelab` with the FIDO application `ssh:homelab`.
- Tests touch only temporary directories and 127.0.0.1. Lint with `uv run ansible-lint <changed files>`: 0 failures, never `--fix`.
- Work on `main`. Do not push.

## Review Focus

| Condition | Expected | Pinned in |
| --- | --- | --- |
| YubiKey lost, broken or not at hand | the password from the recovery sheet, typed in, opens every vault | Task 3, steps 4 and 6 |
| Changing the password stops halfway, because one vault had another password | back to the committed state with one command, nothing lost | Task 3, step 3 |
| The password script fails: no YubiKey, wrong PIN, `pcscd` not running | clear message, no output, Ansible stops before it connects | Task 2, tests 2 and 3 |
| A machine was off during the rollout of the new SSH key | noticed before the switch, and the old keys stay until it works | Task 6, steps 2 and 3; Task 8, step 2 |
| Removing old SSH keys while still connected with one of them | refused before anything changes | Task 5, test 5 |

---

## Part 1: The vault password on the YubiKey

### Task 1: Set up the YubiKey for age (Operator)

- [x] **Step 1: Install the plugin and start the smart card service.**

```fish
sudo pacman -S age-plugin-yubikey
sudo systemctl enable --now pcscd.socket
```

- [x] **Step 2: Create the key** by running `age-plugin-yubikey` and following its questions: a free slot, name `homelab-vault`, type `tag`, **PIN once, touch always**. It uses the PIV part of the YubiKey, which has a PIN of its own. If that is still the factory PIN, the plugin asks for a new one (6 to 8 characters) and uses it as PUK too. Give the PUK, which unlocks a blocked PIN, a value of its own with `ykman piv access change-puk`, and keep it with the recovery sheet. After 3 wrong PINs the PIV part locks; SSH and website logins are not affected.

- [x] **Step 3: Save the two public files.** Neither is secret: one names the slot, the other is the public key. `<slot>` is the one from step 2. With a second YubiKey, repeat step 2 with it, and append its lines to both files.

```fish
age-plugin-yubikey --identity --slot <slot> > inventories/vault-identity.txt
age-plugin-yubikey --list > inventories/vault-recipients.txt
```

- [x] **Step 4: Test with something harmless.** Expected: PIN, touch, then `hello`. Run the second command twice: the second time it has to ask for the touch only. **If this fails, stop here.** Nothing has changed yet.

```fish
echo hello | age -R inventories/vault-recipients.txt -o /dev/shm/hello.age
age -d -i inventories/vault-identity.txt /dev/shm/hello.age
rm /dev/shm/hello.age
```

### Task 2: The password script

**Files:**
- Create: `scripts/vault-password.sh`
- Modify: `scripts/print-recovery-sheet.sh`, `.claude/settings.json`
- Test: `tests/vault-password.sh`

**Interfaces:**
- Produces: `scripts/vault-password.sh`, no arguments. Prints the vault password to a pipe, exit status not 0 on any failure. It reads `vault-identity.txt` and `vault-password.age` from `inventories/` beside its own directory.

- [x] **Step 1: Write the test** in the style of `tests/cert-install.sh`. It copies the script into a temporary `scripts/` with an `inventories/` beside it, and uses a software key from `age-keygen` instead of the YubiKey:

| # | Situation | Expected |
| --- | --- | --- |
| 1 | called from another directory, and through a symbolic link | prints exactly the password |
| 2 | `vault-identity.txt` or `vault-password.age` missing, or encrypted for another key | exit status not 0, empty standard output, a message that names the recovery sheet |
| 3 | `age` not installed (`PATH` without it) | the same |
| 4 | standard output is a terminal (`script -qec`) | refuses, so the password does not end up on the screen |
| 5 | `ansible-vault encrypt` and `view` of a temporary file with it | works |

- [x] **Step 2:** Run `bash tests/vault-password.sh`. Expected: fails, the script is missing.
- [x] **Step 3:** Write the script: the checks, then `age -d -i <identity> <password file>`. Messages go to standard error.
- [x] **Step 4:** `print-recovery-sheet.sh` uses the script if `inventories/vault-password.age` exists, and asks for the password otherwise or with the option `--ask`.
- [x] **Step 5:** In `.claude/settings.json`, add `"deny": ["Bash(scripts/vault-password.sh *)", "Bash(scripts/vault-password.sh)"]`. The touch is the real barrier; this keeps Claude from asking for it by mistake.
- [x] **Step 6:** The test passes. Commit: `Read the vault password with the YubiKey`.

### Task 3: Change the vault password (Operator)

Keep the old recovery sheet and the old stick until step 6 is done.

- [x] **Step 1: Create the password** and encrypt it. Expected: PIN (if not given since plugging in), touch, `identical`. `umask` keeps the file from other accounts on the PC; use the same terminal for all steps.

```fish
umask 077
head -c 20 /dev/urandom | base32 | string lower | fold -w4 | string join -- - > /dev/shm/vault-password
age -R inventories/vault-recipients.txt -o inventories/vault-password.age /dev/shm/vault-password
scripts/vault-password.sh | cmp - /dev/shm/vault-password; and echo identical
```

- [x] **Step 2: Put it into the vault for the recovery sheet**, still with the old password. Replace the value of `ansible_vault_passphrase`; in nano, `Ctrl+R` inserts `/dev/shm/vault-password`. The temporary directory in memory matters: `edit` writes the decrypted text into one.

```fish
mkdir -p /dev/shm/ansible-tmp
ANSIBLE_LOCAL_TEMP=/dev/shm/ansible-tmp uv run ansible-vault edit --ask-vault-password inventories/production/group_vars/recovery/vault.yml
git -C inventories add -A; git -C inventories commit -m "Prepare the new vault password"
```

- [x] **Step 3: Change all vaults.** `count` has to print 22. The command asks for the old password, then for a touch.

```fish
set vaults (grep -rl --include=vault.yml '^\$ANSIBLE_VAULT' inventories/production)
count $vaults
uv run ansible-vault rekey --vault-id old@prompt --new-vault-password-file scripts/vault-password.sh $vaults
```

  If it stops with an error, `git -C inventories checkout production` restores all of them. Then find the vault with a different password.

- [x] **Step 4: Check both ways in.** The first command opens all vaults with the YubiKey. For the second, type the password by hand.

```fish
uv run ansible-vault view --vault-password-file scripts/vault-password.sh $vaults >/dev/null; and echo all open
uv run ansible-vault view --ask-vault-password $vaults[1] >/dev/null; and echo typed password works
git -C inventories add -A; git -C inventories commit -m "Change the vault password"
```

- [x] **Step 5: Tell the Playbook Runner**, in `.vscode/settings.json` (not in the user settings: `remote-pcs` has an environment called `production` too), then run one harmless playbook from it. It has to ask for a touch in its terminal, and for the PIN if the YubiKey was unplugged since.

```json
"playbookRunner.vaultPasswordFiles": { "production": "${workspaceFolder}/scripts/vault-password.sh" }
```

- [x] **Step 6: Renew the emergency kit.** Print the sheet with `scripts/print-recovery-sheet.sh`, and check it by typing the password **from the paper** into the second command of step 4. The stick follows in Task 6, step 8, because Task 4 adds a vault: until then, keep the old sheet and the old stick together. Run `rm -r /dev/shm/vault-password /dev/shm/ansible-tmp`.

- [x] **Step 7: Remove the old password from the PC.** `~/.ansible-vault/prod.pass` (45 bytes, January 2026) probably holds a vault password in plain text. Look at it yourself, check that nothing else needs it, and delete it. Its content may also be in backups or file system snapshots of the PC. The two vaults in the repository `remote-pcs` are separate: if they have the same old password, change them the same way.

## Part 2: The admin keys

### Task 4: Create the keys (Operator)

- [x] **Step 1: Check the YubiKey.** `ykman fido info` has to show that a PIN is set. If not: `ykman fido access change-pin`. After 8 wrong PINs the FIDO part locks, and resetting it deletes every login stored there, GitHub, Proxmox and authentik included.

- [x] **Step 2: Create the key on the YubiKey.** `resident` lets a new PC fetch it with `ssh-keygen -K`. With a second YubiKey, repeat this with the file name ending in `_2`; whoever holds it is an admin of everything.

```fish
ssh-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:homelab -C homelab-admin -f ~/.ssh/id_ed25519_sk_homelab
```

- [x] **Step 3: Create the key for Ansible**, in memory only, and encrypt it with the vault password.

```fish
ssh-keygen -q -t ed25519 -N "" -C homelab-ansible -f /dev/shm/homelab-ansible
begin; echo 'admin_ansible_private_key: |'; sed 's/^/  /' /dev/shm/homelab-ansible; end | uv run ansible-vault encrypt --vault-password-file scripts/vault-password.sh --output inventories/production/group_vars/all/vault.yml
mv /dev/shm/homelab-ansible.pub ~/.ssh/
```

- [x] **Step 4: Check, then delete the plain key.** Delete it only if this prints `identical`.

```fish
uv run ansible-vault view --vault-password-file scripts/vault-password.sh inventories/production/group_vars/all/vault.yml | sed '1d; s/^  //' | cmp - /dev/shm/homelab-ansible; and echo identical
rm /dev/shm/homelab-ansible
```

### Task 5: The role

**Files:**
- Create: `roles/admin-keys/{defaults,tasks}/main.yml`, `roles/admin-keys/templates/admin-keys.j2`, `playbooks/admin_access/admin-keys.yml`
- Modify: `ansible.cfg`
- Test: `tests/admin-keys.sh`

**Interfaces:**
- Consumes `admin_ssh_keys` (list of public keys, at least one) and `admin_retired_keys` (list, default empty).
- Produces a block in `~/.ssh/authorized_keys` of the user Ansible logs in as. Keys whose type starts with `sk-` get the option `verify-required`.

- [x] **Step 1: Write the test** in the style of `tests/cert-install.sh`. It applies the role to localhost with a temporary home:

| # | Situation | Expected |
| --- | --- | --- |
| 1 | file with a foreign key and an old key | both still there, plus the block with the two lines from the Design |
| 2 | second run | no change |
| 3 | `authorized_keys` is a symbolic link | the target is changed, the link stays a link |
| 4 | old key in `admin_retired_keys`, `ansible_ssh_private_key` set | only that line is gone |
| 5 | the same, but `ansible_ssh_private_key` not set | fails, file unchanged |
| 6 | `admin_ssh_keys` empty, with an entry that is not a public key, or a key in both lists | fails, file unchanged |
| 7 | no file and no `.ssh` directory yet | created with `0600` and `0700` |

  A last case starts `sshd` on 127.0.0.1 with the resulting file. It encrypts a software key like Task 4 does, and checks a run with `ansible_ssh_private_key: "{{ admin_ansible_private_key }}"`.

- [x] **Step 2:** Run `bash tests/admin-keys.sh`. Expected: fails, the role is missing.
- [x] **Step 3: Write the role**, in this order:
  1. The checks of cases 5 and 6, with `no_log: true` on the one that touches `ansible_ssh_private_key`.
  2. Create `~/.ssh`, then `stat` `authorized_keys` without following it. Use `lnk_source` as the path if it is a link.
  3. `blockinfile` with the template and the marker `# {mark} Managed by Ansible (roles/admin-keys)`. `unsafe_writes: true`, because `/etc/pve` does not support replacing files.
  4. `lineinfile` with `state: absent` for each retired key, matched by its base64 part with `regex_escape`.
- [x] **Step 4: Write the playbook:** all seven machines, `become: no` (the keys belong to the login user), `gather_facts: no`, tag `admin-keys`.
- [x] **Step 5: Let Ansible start its agent.** Add to `ansible.cfg`, with a comment that the key comes from the vault:

```ini
[connection]
ssh_agent = auto
```

- [x] **Step 6:** Test, lint and `--syntax-check` pass. Commit: `Add a role for the admin keys of the servers`.

### Task 6: Rollout and switch

- [x] **Step 1:** Add `admin_ssh_keys` to `group_vars/all/env.yml`, below `diag_public_key`, with the contents of `~/.ssh/homelab-ansible.pub` and `~/.ssh/id_ed25519_sk_homelab.pub`. The operator commits this together with the new vault in `inventories/`.

- [x] **Step 2 (Operator): deploy, still with the old keys.** Switch the image builder on first. All seven machines have to end without an error.

```fish
ansible-playbook -i inventories/production/hosts.ini playbooks/admin_access/admin-keys.yml --limit dns_server --vault-password-file scripts/vault-password.sh
ansible-playbook -i inventories/production/hosts.ini playbooks/admin_access/admin-keys.yml --vault-password-file scripts/vault-password.sh
```

- [x] **Step 3 (Operator): try both new keys on all seven machines** before switching.

```fish
uv run ansible -i inventories/production/hosts.ini all -m ping --vault-password-file scripts/vault-password.sh -e '{"ansible_ssh_private_key": "{{ admin_ansible_private_key }}"}'
ssh -o IdentitiesOnly=yes -i ~/.ssh/id_ed25519_sk_homelab <user>@<host> true; and echo ok
```

  Expected: seven times `SUCCESS`. The second command, with `<user>` and `<host>` from `hosts.ini`, asks for PIN and touch on each machine.

- [x] **Step 4: Switch.** In `inventories/`, in one commit:
  - `group_vars/all/env.yml`: `ansible_ssh_private_key: "{{ admin_ansible_private_key }}"`, with a comment that says where the key is.
  - `hosts.ini`: remove `ansible_ssh_private_key_file` from all seven machines, and add `-o IdentitiesOnly=yes -o BatchMode=yes` to `ansible_ssh_common_args`. Otherwise `ssh` would fall back to `~/.ssh/id_ecdsa_sk` and wait for a touch.

  The way back is to revert this commit as a whole: `hosts.ini` names the old key files.

- [x] **Step 5: Adapt `playbooks/proxmox_servers/firewall.yml`.** In "Open a new SSH connection from the control node", remove `-i` and the key file, and say in the comment that the key comes from Ansible's agent. Lint, syntax check, commit: `Test the Proxmox firewall with the key from the vault`.

- [x] **Step 6 (Operator): check.**
  - `uv run ansible -i inventories/production/hosts.ini all -m ping --vault-password-file scripts/vault-password.sh` succeeds seven times.
  - A playbook started from the Playbook Runner works.
  - The connection test of `playbooks/proxmox_servers/firewall.yml` works with the key from the vault. The playbook itself skips that test while its rules are unchanged, so it is run on its own once.
  - At the next planned update, a `setup-system.yml` that reboots its server continues afterwards.

- [x] **Step 7 (Operator): `~/.ssh/config`** for logins by hand: one block per machine with `HostName` and `User`, and a shared one. Use short names, not the `ansible_host` values, so these settings do not apply to Ansible.

```
Host podman-server identity-server nfs-server dns-server pve image-builder audio-zhu
    IdentityFile ~/.ssh/id_ed25519_sk_homelab
    IdentitiesOnly yes
```

- [x] **Step 8 (Operator): refresh the stick** as described in `docs/disaster-recovery.md`, with the password from the new sheet, and check it. Only then destroy the old sheet.

### Task 7: Documentation

**Files:**
- Create: `docs/admin-access.md`
- Modify: `README.md`, `CLAUDE.md`, `docs/disaster-recovery.md`, `docs/diagnostics-account.md`, `docs/spotify-relay.md`, `scripts/rpi-install-lite.sh`

- [x] **Step 1:** `docs/admin-access.md`: the Design above, and how to replace the Ansible key (add the new public key, deploy, exchange the vault entry, retire the old one), a lost YubiKey (retire its SSH key, remove it from both `vault-*.txt` files and encrypt the password again; change the vault password if its PIN may be known), and a changed vault password (Task 3). For a new machine, pass a file with both public keys as `--sshkeys` or `--ssh-key`; Ansible can then log in at once.
- [x] **Step 2:** `docs/disaster-recovery.md`: rewrite "The control-node SSH private keys". The key is in the vault now, so the inventory and the vault password are enough. The password comes from the recovery sheet or, with the YubiKey, from `vault-password.age`, and `ssh-keygen -K` fetches the YubiKey key. Correct the number of vaults, the emergency kit and `--sshkeys` for identity-server.
- [x] **Step 3:** `scripts/rpi-install-lite.sh` uses only the first line of its key file. Let it take all lines, check each one, and no longer pick the first `~/.ssh/id_*.pub` by itself: without `--ssh-key` it warns, as it does today when there is none. Adjust its help text and `docs/spotify-relay.md`, where `hosts.ini` also loses its key file.
- [x] **Step 4:** `docs/diagnostics-account.md`: replace the limit about admin keys without a passphrase: Claude cannot get the vault password without a touch on the YubiKey. `CLAUDE.md` keeps its rule and adds that Claude does not run `scripts/vault-password.sh` and does not use connections or agents of a running playbook. Replace `--ask-vault-password` with `--vault-password-file scripts/vault-password.sh` in the examples of `CLAUDE.md`, `README.md` and `docs/`, but not in old plans.
- [x] **Step 5:** Add the document to `README.md`. Commit: `Document the admin keys`.

### Task 8: Remove the old keys

Planned after a week of normal use; the operator brought it forward to 2027-01-01, after the vault key and both YubiKeys had worked on all seven machines. Not tested before: a playbook that reboots its server.

- [x] **Step 0 (Operator): free `inventories/` from an old key.** Its `git push` uses `id_ed25519_nfs-server`. Use the short name from `~/.ssh/config` instead, which needs the YubiKey:

```fish
git -C inventories config --unset core.sshCommand
git -C inventories remote set-url origin ssh://nfs-server/kubernetes/inventory/inventory.git
git -C inventories push
```

- [x] **Step 1:** Add the seven old public keys to `admin_retired_keys` in `group_vars/all/env.yml`. Their files are those named in `hosts.ini` before the switch. Commit in `inventories/`.
- [x] **Step 2 (Operator):** Stay logged in to dns-server in a second terminal while it runs there. The run for all needs every machine switched on.

```fish
ansible-playbook -i inventories/production/hosts.ini playbooks/admin_access/admin-keys.yml --limit dns_server --vault-password-file scripts/vault-password.sh
ansible-playbook -i inventories/production/hosts.ini playbooks/admin_access/admin-keys.yml --vault-password-file scripts/vault-password.sh
```

- [x] **Step 3 (Operator): look for forgotten keys** on each machine with `ssh <name> 'ssh-keygen -lf .ssh/authorized_keys'`. Every line has to be known; retire the others the same way, without options such as `verify-required` in front of the key (the role refuses those). `id_ed25519_sk_pve_sebastian` may be one of them.
- [x] **Step 3a: the same keys elsewhere.** The list of all accounts showed the old keys in root's file on five VMs and for `ubuntu` on the image builder, and Proxmox had them stored for cloud-init. The playbook now cleans all accounts and keeps the SSH host keys; the new keys are stored in Proxmox. Tested with a full stop and start of the image builder.

- [ ] **Step 4 (Operator):** each old key is refused on its own machine, with `ssh -F none -o IdentitiesOnly=yes -i <old key> <user>@<host>`. Delete the seven old key pairs not before 2027-01-18: until then, a weekly dump from before the switch may be restored, and it knows only these keys. Then delete them and refresh the emergency stick: its old copy of `~/.ssh` still contains them. Other keys in `~/.ssh` belong to other machines and are not part of this.
- [x] **Step 5:** Remove the sentences about the old key files from `docs/admin-access.md` and `docs/diagnostics-account.md`, and update the memory: SSH keys without a passphrase are no longer a deferred item.

## If you lock yourself out

The VMs have a console in the Proxmox web UI, which needs the root password and a YubiKey or a Proxmox recovery key. The Proxmox host has its local console, and the Pi its SD card. None of them depends on SSH.
