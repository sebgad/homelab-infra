# Home Assistant login through authentik (OIDC)

Home Assistant is public (`homeassistant.<domain>`), and its own login is a
password without MFA. Home Assistant has no OIDC login of its own, so the
community integration [hass-oidc-auth](https://github.com/christiaangoossens/hass-oidc-auth)
adds one: users log in at authentik, with its forced MFA, and the local
username/password login is switched off.

What Ansible manages (`playbooks/homeassistant/homeassistant.yml`, tag
`homeassistant-config`, all settings in `group_vars/homeassistant/env.yml`):

- the integration, downloaded on the control node, checked against
  `homeassistant_oidc_sha256` and copied to `/config/custom_components/auth_oidc`
- a marked block at the end of `configuration.yaml` with `homeassistant:`
  (`auth_providers`) and `auth_oidc:`. The rest of the file stays hand-edited.
  The run refuses to start if one of those keys, or `http:`, is set outside the
  block.
- not `http:` (reverse proxy, IP ban): HA migrated it from YAML into
  `.storage/http` on 2026-09-26, manages it in the UI since, and raises a
  repair ("yaml_still_present_after_migration") while an `http:` key is still in
  `configuration.yaml`.
- the backend's port 8123 bound to 127.0.0.1, since HA trusts the
  `X-Forwarded-For` of whatever connects to it

## 1. authentik (once, in the admin UI)

1. **Scope mapping** - Customization > Property Mappings > Create > Scope
   Mapping. HA's usernames are lower case (`sebastian`, `yue`), authentik's are
   not, and the integration links users by exact username.
   - Name: `Home Assistant: lowercase username`
   - Scope name: `homeassistant`
   - Expression: `return {"ha_username": request.user.username.lower()}`
2. **Provider** - Applications > Providers > Create > OAuth2/OpenID Provider:
   - Name: `Provider for homeassistant`, authorization flow as for the other apps
   - Client type: **Public** (PKCE, no secret to keep)
   - Redirect URIs: Strict, `https://homeassistant.<domain>/auth/oidc/callback`
   - Signing key: the authentik certificate. Without one authentik signs with
     HS256 and the client secret, which a public client does not have; the
     integration expects RS256.
   - Scopes: `openid`, `profile`, and the mapping from step 1
3. **Application** - slug **`homeassistant`** (the discovery URL uses it),
   provider from step 2, bound to the group **`family`**.
4. Copy the provider's client ID into `homeassistant_oidc_client_id`.

## 2. Phase 1: link the existing users

With `homeassistant_oidc_link_existing_users: true` and
`homeassistant_local_login_enabled: true` (the defaults in env.yml):

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/homeassistant/homeassistant.yml \
  --tags podman-user-setup,deploy-app,podman-kube-start --vault-password-file scripts/vault-password.sh
```

`deploy-app` is needed this once for the 127.0.0.1 binding in the manifest;
later changes only need `homeassistant-config`. The run ends by checking HA
through nginx, the offered login providers and the OIDC welcome page.

Then each person opens `https://homeassistant.<domain>/auth/oidc/welcome` and
logs in through authentik once. That links their authentik account to the
existing HA user, by the `ha_username` claim. Check that both are linked
(prints usernames and provider types only):

```bash
ssh podman-server 'cd / && sudo python3 -c "
import json
a = json.load(open(\"/home/homeassistant/k8s/storage/homeassistant/homeassistant/.storage/auth\"))[\"data\"]
names = {c[\"user_id\"]: c[\"data\"].get(\"username\") for c in a[\"credentials\"] if c[\"auth_provider_type\"] == \"homeassistant\"}
for c in a[\"credentials\"]:
    print(names.get(c[\"user_id\"]), c[\"auth_provider_type\"])
"'
```

Each of `sebastian` and `yue` should appear once with `homeassistant` and once
with `auth_oidc`.

## 3. Phase 2: OIDC only

Set both switches to `false` and run:

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/homeassistant/homeassistant.yml \
  --tags podman-user-setup,homeassistant-config,podman-kube-start --vault-password-file scripts/vault-password.sh
```

`auth_providers: []` leaves HA with no password login at all; the login page
sends everyone to authentik. `require_existing_user` stays on, so an authentik
account that is not linked to an HA user is turned away.

**Companion app:** a phone that is already signed in keeps its session. A new
sign-in uses a device code: the app shows a 6-digit code, enter it at
`https://homeassistant.<domain>/auth/oidc/device` in a browser, log in at
authentik, confirm, and keep the app open until it continues.

## Recovery: OIDC broken, local login off

The local users and their passwords are still stored; only the provider is
switched off. On podman-server, in
`/home/homeassistant/k8s/storage/homeassistant/homeassistant/configuration.yaml`,
replace `auth_providers: []` in the Ansible block with

```yaml
  auth_providers:
    - type: homeassistant
```

and restart: `systemctl --user restart homeassistant` as the homeassistant
user. Then set `homeassistant_local_login_enabled: true` in env.yml, or the
next run puts `[]` back.

If HA's login page changed and the redirect breaks, OIDC itself still works at
`/auth/oidc/welcome`.

## Operating notes

- **Revoking access:** disabling a user in authentik does not end their HA
  sessions. Delete their refresh tokens in HA (profile > Security), or
  deactivate the HA user.
- **Adding a person:** go back to phase 1, create their HA user with the lower
  case authentik username, let them log in through authentik once, then phase
  2 again. Roles only apply when the HA user is created, so HA's own admin flag
  is what counts.
- **IP ban:** after the login attempts threshold (3, set in the HA UI) failed
  logins from one address, HA bans it in `ip_bans.yaml` in the config folder.
  Delete the line and restart to lift it.
- **HA answers 400 to everything:** HA rejects `X-Forwarded-For` from a proxy
  it does not trust. Check which address nginx's connections arrive from (the
  homeassistant user's rootless podman bridge, 10.89.0.x) against the trusted
  proxies in the HA UI (`.storage/http`).
- **Updating the integration:** read the release notes, then change
  `homeassistant_oidc_version` and `homeassistant_oidc_sha256` (the asset digest
  on the release page) together, and run with `homeassistant-config` and
  `podman-kube-start`.
