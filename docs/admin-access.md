# Admin access

Nobody gets onto the servers as an admin without one of the two registered YubiKeys: not with a
playbook, and not by hand. The way around it is the recovery sheet on paper.

```
ansible-playbook ── touch ──> vault password ──> key from the vault ──> agent for this run ──> all seven machines
ssh podman-server ── PIN + touch ──> key on the YubiKey ──> one machine
```

The machines are podman-server, identity-server, nfs-server, dns-server, pve (as root),
podman-image-builder and audio-zhu.

| What | Where |
| --- | --- |
| Vault password, encrypted to both YubiKeys | `inventories/vault-password.age` |
| Vault password, in print | the recovery sheet |
| Public data of the YubiKeys for `age` | `inventories/vault-identity.txt`, `vault-recipients.txt` |
| Script that gives Ansible the password | [scripts/vault-password.sh](../scripts/vault-password.sh) |
| Ansible's SSH key | `admin_ansible_private_key` in `group_vars/all/vault.yml` |
| SSH keys for logins by hand | on the YubiKeys; `~/.ssh/id_ed25519_sk_homelab` and `…_2` only point to them |
| All public keys | `admin_ssh_keys` in `group_vars/all/env.yml` |
| Installed by | [admin-keys.yml](../playbooks/admin_access/admin-keys.yml), role [admin-keys](../roles/admin-keys/) |

## Everyday use

Run playbooks from the Playbook Runner ([.vscode/settings.json](../.vscode/settings.json)
names the script), or in a terminal from the root of the repository:

```fish
uv run ansible-playbook -i inventories/production/hosts.ini <playbook> --vault-password-file scripts/vault-password.sh
uv run ansible-vault edit --vault-password-file scripts/vault-password.sh <vault.yml>
```

Each run needs one touch. The PIN is asked for once after the YubiKey is plugged in. If none
is plugged in, the script waits: plug one in and press Enter. Without the YubiKey, use `--ask-vault-password` and type the password from the recovery sheet.

For logins by hand, `~/.ssh/config` has one block per machine with `HostName` and `User`, and
this one for all of them:

```
Host nfs-server dns-server podman-server identity-server audio-zhu pve image-builder
    IdentityFile ~/.ssh/id_ed25519_sk_homelab
    IdentitiesOnly yes
```

Use short names there, not the `ansible_host` values, so that Ansible does not pick these
settings up.

**The YubiKey has two PINs here.** The PIV PIN protects the vault password, the FIDO PIN the
SSH key and the website logins. PIV locks after 3 wrong PINs, and the PUK unlocks it. FIDO
locks after 8, and only a reset helps, which deletes every login stored there.

## How it works

- The password script runs once per playbook. It asks only a YubiKey that is registered in
  `vault-identity.txt` and plugged in; with several, the first one in the file. It prints the password only into a pipe, never
  on the screen. Do not set it as `vault_password_file` in `ansible.cfg`: every command would
  ask for the YubiKey then, `--syntax-check` and the lint included.
- `ansible_ssh_private_key` in `group_vars/all/env.yml` names the key from the vault. With
  `ssh_agent = auto` in [ansible.cfg](../ansible.cfg), Ansible loads it into an agent of its
  own that ends with the run. The key is never written to the disk.
- On the servers, the line of the YubiKey key starts with `verify-required`, so they refuse a
  login without the PIN. Other lines in `authorized_keys` stay: Proxmox keeps its own there.
- Keys in `admin_retired_keys` are removed for every account below `/root` and `/home`, not only
  for the one Ansible uses: cloud-init puts the key of a new VM into root's file too.
- Proxmox keeps a copy of the public keys for each VM and hands it to cloud-init, see
  [Store the keys in Proxmox](#store-the-keys-in-proxmox).

## What it does not protect against

- While a playbook runs, its secrets are in the memory of the PC. Until about a minute
  afterwards, programs under your account could use its open connections.
- While the YubiKey is plugged in and the PIN was entered, a touch alone gives out the vault
  password. Touch it only when you started something yourself.
- Older copies of the vaults (the Git history of `inventories/`, backups, old sticks) still
  open with the password of their time. Changing it does not change the secrets in them.
- These keys work without the YubiKey, because machines use them: `cert-push` on
  identity-server, root on nfs-server for the offsite backup, and the read-only key of the
  [diagnostics account](diagnostics-account.md).

## Procedures

The commands are for fish, from the root of the repository. Commit and push `inventories/`
after each of them, and [refresh the emergency kit](disaster-recovery.md#refreshing-copy-4).

### A new machine

Put the public keys into one file and give it to the installer: `--sshkeys` of
`qm set`, or `--ssh-key` of `scripts/rpi-install-lite.sh`. Ansible can then log in at once.

```fish
cat ~/.ssh/homelab-ansible.pub ~/.ssh/id_ed25519_sk_homelab*.pub > /tmp/admin-keys.pub
```

If the files are gone, copy the lines from `admin_ssh_keys`. `qm set` runs on the Proxmox host,
so copy the file there first. Then add the machine to `hosts.ini` and run `admin-keys.yml` with
`--limit <machine>`. A new inventory group also has to be added to `hosts` in that playbook.

The installer's lines stay above those of the role, without `verify-required`. The YubiKey asks
for its PIN anyway, because the key was created that way; to have the server insist on it too,
delete the installer's line for the YubiKey by hand.

### After a restore

A restored dump has the `authorized_keys` of its day: retired keys open the machine again, a
lost YubiKey included. The keys stored for the VM in Proxmox are of that day too. Run
`admin-keys.yml` with `--limit <machine>` right after the start, then [store the keys in
Proxmox](#store-the-keys-in-proxmox).

### Store the keys in Proxmox

Do this after every change of `admin_ssh_keys`, and after `admin-keys.yml` has run on all VMs.
Otherwise cloud-init can bring an old key back: when its data changes, by a new network card for
example, the next full start counts as a new instance, and it writes the stored keys again.

```fish
uv run ansible -i inventories/production/hosts.ini pve -m shell -a 'f=$(mktemp); printf "%s\n" {{ admin_ssh_keys | map("quote") | join(" ") }} > $f; for id in {{ proxmox_vmids.values() | join(" ") }}; do qm set $id --sshkeys $f --ciupgrade 0; done; rm $f' --vault-password-file scripts/vault-password.sh
```

This change makes the next full start such a new instance itself. Then:

- The SSH host keys stay, because `admin-keys.yml` has put `ssh_deletekeys: false` into
  `/etc/cloud/cloud.cfg.d/99-homelab-ssh.cfg`. Without that file, identity-server could no longer
  send certificates to podman-server.
- The admin keys appear in root's file as well.
- cloud-init may lock or reset the password of the login user. SSH does not need it, Cockpit and
  the console do.

A reboot from inside the VM is not a full start; `qm shutdown` and `qm start` are.

### A new PC

Install `age`, `age-plugin-yubikey` and `uv`, and start `pcscd.socket`. Clone both
repositories. `ssh-keygen -K`, run in `~/.ssh`, writes the file for the YubiKey key again;
rename it to `id_ed25519_sk_homelab`. The servers accept SSH only from `admin_hosts` in
`group_vars/all/env.yml`, so the PC needs the address of the old one.

### Replace Ansible's key

1. Create the new key, in memory only:

   ```fish
   ssh-keygen -q -t ed25519 -N "" -C homelab-ansible -f /dev/shm/homelab-ansible
   ```

2. Add `/dev/shm/homelab-ansible.pub` to `admin_ssh_keys`, keep the old one, and run
   `admin-keys.yml` on all machines.
3. Exchange the key in the vault. This overwrites the whole file, which holds only this key.
   Go on only if the last command prints `identical`.

   ```fish
   begin; echo 'admin_ansible_private_key: |'; sed 's/^/  /' /dev/shm/homelab-ansible; end | uv run ansible-vault encrypt --vault-password-file scripts/vault-password.sh --output inventories/production/group_vars/all/vault.yml
   uv run ansible-vault view --vault-password-file scripts/vault-password.sh inventories/production/group_vars/all/vault.yml | sed '1d; s/^  //' | cmp - /dev/shm/homelab-ansible; and echo identical
   ```

4. Check that all seven machines answer. `ControlPath=none` opens new connections; one from
   the last minute would work with any key:

   ```fish
   uv run ansible -i inventories/production/hosts.ini all -m ping --ssh-extra-args='-o ControlPath=none' --vault-password-file scripts/vault-password.sh
   ```

5. Move the old public key from `admin_ssh_keys` to `admin_retired_keys`, run `admin-keys.yml`
   again, and [store the keys in Proxmox](#store-the-keys-in-proxmox). Then clean up:

   ```fish
   mv /dev/shm/homelab-ansible.pub ~/.ssh/; rm /dev/shm/homelab-ansible
   ```

### Add a second YubiKey

Whoever holds it and knows its PINs is an admin of everything.

1. Plug in only the new one. `ykman fido info` has to show that a PIN is set; if not, run
   `ykman fido access change-pin`. Then create its keys and **append** its public data:

   ```fish
   age-plugin-yubikey --generate --type tag --name homelab-vault-2 --pin-policy once --touch-policy always
   age-plugin-yubikey --identity >> inventories/vault-identity.txt
   age-plugin-yubikey --list >> inventories/vault-recipients.txt
   ssh-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:homelab -C homelab-admin-2 -f ~/.ssh/id_ed25519_sk_homelab_2
   ```

   A factory-new YubiKey gets its PIV PIN here, 6 to 8 characters, and the same value as PUK.
   Change the PUK with `ykman piv access change-puk` and keep it with the recovery sheet.

2. Plug in the first one, because only it opens the vault password so far, and encrypt the
   password to both. This replaces the file only if the first part worked:

   ```fish
   scripts/vault-password.sh | age -R inventories/vault-recipients.txt -o /dev/shm/vault-password.age; and test $pipestatus[1] -eq 0; and mv /dev/shm/vault-password.age inventories/vault-password.age; and echo replaced
   ```

3. Test with each of them alone. If one fails, `git -C inventories checkout vault-password.age` brings the old file back.

   ```fish
   uv run ansible-vault view --vault-password-file scripts/vault-password.sh inventories/production/group_vars/all/vault.yml >/dev/null; and echo OK
   ```

4. Add the public SSH key to `admin_ssh_keys`, run `admin-keys.yml`, and [store the keys in
   Proxmox](#store-the-keys-in-proxmox). Logins with this one:
   `ssh -i ~/.ssh/id_ed25519_sk_homelab_2 podman-server`. Mind which key the PIN prompt names:
   the PIN of the other YubiKey counts as a wrong one.

### The YubiKey is lost

1. Move its public key from `admin_ssh_keys` to `admin_retired_keys`, and run
   `admin-keys.yml` with `--ask-vault-password` and the password from the recovery sheet.
   It opens no machine the run has reached; switch on the image builder for it, and repeat the
   run until all seven end without an error.
2. Remove it from authentik, Proxmox, GitHub and every other account.
3. Delete its lines from `inventories/vault-identity.txt` and `vault-recipients.txt`. Create the
   keys of the new one as in step 1 of [Add a second YubiKey](#add-a-second-yubikey).
4. Encrypt the vault password again, typed from the sheet, and check it:

   ```fish
   read -s -P 'Vault password: ' | age -R inventories/vault-recipients.txt -o inventories/vault-password.age
   uv run ansible-vault view --vault-password-file scripts/vault-password.sh inventories/production/group_vars/all/vault.yml >/dev/null; and echo OK
   ```

5. Add the new public key to `admin_ssh_keys`, run `admin-keys.yml`, and [store the keys in
   Proxmox](#store-the-keys-in-proxmox), which still has the lost one.
6. Could someone know its PIV PIN and have a copy of `inventories/`? Then they can read every
   secret in that copy, whatever the vault password is now. [Replace Ansible's
   key](#replace-ansibles-key) at once, [change the vault password](#change-the-vault-password),
   and then replace the secrets in the vaults, the most important first.

### Change the vault password

Keep the old recovery sheet and stick until the last step. Use one terminal for all of it.

1. Create the password and encrypt it. The last command has to print `identical`.

   ```fish
   umask 077
   head -c 20 /dev/urandom | base32 | string lower | fold -w4 | string join -- - > /dev/shm/vault-password
   age -R inventories/vault-recipients.txt -o inventories/vault-password.age /dev/shm/vault-password
   scripts/vault-password.sh | cmp - /dev/shm/vault-password; and echo identical
   ```

2. Put it into the vault for the recovery sheet, as `ansible_vault_passphrase`, still with the
   **old** password, and commit:

   ```fish
   mkdir -p /dev/shm/ansible-tmp
   EDITOR=nano ANSIBLE_LOCAL_TEMP=/dev/shm/ansible-tmp uv run ansible-vault edit --ask-vault-password inventories/production/group_vars/recovery/vault.yml
   git -C inventories add -A; git -C inventories commit -m "Prepare the new vault password"
   ```

3. Change all vaults. It asks for the old password, then for a touch. If it stops,
   `git -C inventories checkout production` restores all of them.

   ```fish
   set vaults (grep -rl --include=vault.yml '^\$ANSIBLE_VAULT' inventories/production)
   uv run ansible-vault rekey --vault-id old@prompt --new-vault-password-file scripts/vault-password.sh $vaults
   uv run ansible-vault view --vault-password-file scripts/vault-password.sh $vaults >/dev/null; and echo all open
   ```

4. Commit, and print the new sheet with `scripts/print-recovery-sheet.sh`. Check it by typing
   the password from the paper:

   ```fish
   uv run ansible-vault view --ask-vault-password $vaults[1] >/dev/null; and echo the paper is right
   ```

5. Refresh the stick, destroy the old sheet, and run `rm -r /dev/shm/vault-password /dev/shm/ansible-tmp`.

### Locked out

- **The Proxmox host** has its local console, and the web UI with the root password and a YubiKey
  or a Proxmox recovery key.
- **A VM** has a console in that web UI, but a login there needs a password for its user. Without
  one, `qm guest exec <vmid> -- <command>` on the Proxmox host runs a command as root, if the
  guest agent runs in the VM.
- **The Pi** has its SD card.

## Tests

```bash
bash tests/vault-password.sh   # the password script, with a software key
bash tests/admin-keys.sh       # the role, against a local sshd
bash tests/rpi-ssh-keys.sh     # the keys for a new Raspberry Pi
```
