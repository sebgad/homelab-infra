# HyCanvas Immich connector: design

Approved 2026-12-26. Plan: [../plans/2026-12-26-hycanvas-immich-connector.md](../plans/2026-12-26-hycanvas-immich-connector.md)

## Why

People designing in HyCanvas want to use their own photos from Immich without
downloading them there and uploading them again here.

## Goals

- Browse, search and place Immich photos inside the HyCanvas editor.
- Every HyCanvas user connects with their own Immich API key and finds only what
  their own Immich account can see.
- Photos in a design keep working when Immich is down or the original is deleted.
- HyCanvas updates keep arriving without manual work as long as the patch applies.

## Not in this version

Videos, browsing by person, dragging a photo onto the canvas, saving designs back
to Immich, and an Immich address per user.

It would be a failure if a key reached the browser, if a location ended up in an
upload, or if a broken patch replaced a working HyCanvas.

## What the user sees

**Settings, new tab "Immich".** Paste a key, connect, disconnect. The key is checked
with Immich before it is saved, and missing permissions are named. Required:

| Permission | For |
| --- | --- |
| `asset.read` | listing and searching photos |
| `asset.view` | thumbnails |
| `asset.download` | copying the original |
| `album.read` | listing albums |

**Editor, "Immich" button below Stock.** It is shown only to users who have connected
Immich in the settings. Without a connection there is no button and no hint. If the
server has no Immich address configured, the settings tab is hidden too.

**The panel** has a search box and two tabs. *Recent* shows the newest photos grouped
by month. *Albums* shows own and shared albums as tiles that open into their photos.
Text in the search box replaces the grid with Immich's smart search results. More
photos load while scrolling. Clicking a photo places it on the page.

| Situation | Behaviour |
| --- | --- |
| Not connected | No button in the editor |
| Key deleted or changed in Immich | Button stays, panel says "Reconnect Immich" with a link to the settings |
| Immich unreachable | Error with "Try again" in the panel, the rest of the editor unaffected |
| Upload space used up | Message, nothing is placed |

## How it works

```
Browser ── session cookie ──> HyCanvas ── x-api-key ──> nginx ──> Immich
                                 │
                                 ├─ Postgres: user_immich_keys (encrypted)
                                 └─ uploads: a copy of every placed photo
```

A new Go package, `backend/internal/immich`, is the only code that talks to Immich.

**Address.** One server-wide `IMMICH_URL`, set by the operator. Users cannot enter
one, so the connector cannot be pointed at other machines. Redirects are refused and
photo and album IDs must be UUIDs.

**Keys.** One row per user in a new table, encrypted with HyCanvas' own AES-256-GCM
helper and `AI_SECRET`. No API response contains the key. Decrypting is deliberately
slow (scrypt), so a decrypted key is held in memory for five minutes.

**Searching.** Lists use Immich's `filter` and `cursor` fields (3.2 and later) and
exclude the trash explicitly, because a filter includes it. Smart search has no cursor
in 3.4, so it pages by number with the older flat fields; Immich refuses a request
that mixes them with `filter`. Only images with visibility `timeline` are requested.
Checked against Immich 3.4.3 and 4.0.1.

**Placing a photo**

1. Read the photo's details.
2. JPEG, PNG and WebP up to 25 MB: fetch the original, with edits made in Immich.
   Everything else, HEIC for example: fetch Immich's preview.
3. Remove all metadata, including the location. Orientation and colour profile stay.
   Anything after the end of the image goes too, such as the video in a motion photo.
4. If that fails, try the preview. If that fails too, place nothing. An uncleaned
   file is never stored.
5. Store the copy through HyCanvas' normal upload path, so quotas and membership
   checks apply.

Step 3 matters because HyCanvas serves uploads without login to anyone who has the
exact URL.

## Building and updating

HyCanvas has no plugin mechanism, so the connector is a patch on its source.

- The patch lives in the public `podman-images` repository, in `hycanvas-immich/`.
  Publishing it also covers the AGPL: the settings tab links to the source.
- The image builder VM builds nightly: newest `v0.4.*` tag, apply patch, run the
  tests, build, push `docker.io/sebgad/hycanvas-immich:0.4` and an exact version tag,
  scan.
- If the patch does not apply or a test fails, nothing is pushed, the existing
  "Image build did not succeed" alert fires, and the running image stays.
- 0.5 is a deliberate move, as before.

**Going back.** The new table is separate, and HyCanvas ignores migrations it does not
know. Setting `hycanvas_image` back to the official image is enough; placed photos
stay, because they are ordinary uploads.

## Deployment changes

| Setting | Value |
| --- | --- |
| `hycanvas_image` | `docker.io/sebgad/hycanvas-immich:0.4` |
| `IMMICH_URL` | `https://{{ immich_domain }}` |
| `ASSET_QUOTA_BYTES` | `21474836480` (20 GB per workspace, default is 2 GB) |
| `hostAliases` | `immich_domain` through the host gateway |

## Approaches considered

| Approach | Trade-off |
| --- | --- |
| **Patch and own image** (chosen) | Inside the editor, but the patch must follow a release every week or two |
| Separate picker app | Official image stays, but a second page and service, and it was unclear whether uploads would work |
| Use HyCanvas' stock provider interface | Least code, but it knows no user, so no key per user |

## Known risks

- **The builder VM has 2 GB of memory and one core**, too little for this build. It
  needs 4 GB and 2 cores, and 90 instead of 40 minutes before it powers itself off.

Settled by a test against real Immich servers: photos that other people added to a
shared album are listed and can be placed.
