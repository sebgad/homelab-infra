# HyCanvas Immich Connector Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let each HyCanvas user browse, search and place their own Immich photos from inside the editor.

**Architecture:** A new Go package in HyCanvas talks to Immich with the user's encrypted API key and copies placed photos into HyCanvas' uploads. A settings tab manages the key, and an editor panel appears only for connected users. The change is kept as a patch in `podman-images`, which builds and publishes our own image.

**Tech Stack:** HyCanvas v0.4.1 (Go 1.26, chi, pgx; Next.js, React, vitest), Immich API 3.4, rootless podman, Ansible.

**Spec:** [../specs/2026-12-26-hycanvas-immich-connector-design.md](../specs/2026-12-26-hycanvas-immich-connector-design.md)

## Global Constraints

- **Three repositories.** HyCanvas code: `~/Programmierprojekte/HyCanvas`, branch `immich-connector`, based on tag `v0.4.1`. Image: `~/Programmierprojekte/podman-images`. Deployment: `homelab-infra`.
- **Never run `ansible-playbook`, never read vaults or API keys.** The operator deploys, pushes to GitHub, and enters keys.
- New code goes in new files. Edits to existing HyCanvas files stay as small as possible, because every edited line can conflict with a release.
- The API key never appears in a response, log line or error.
- An image whose metadata could not be removed is never stored.
- Upstream status 401 must never be passed on: the SDK treats 401 as an expired HyCanvas session.
- Problem codes are string literals in `problemWithCode` calls, each with an `errors.api_<code>` entry in `en.json`. HyCanvas' own tests enforce both.
- Every UI string goes through `tr()`, in `frontend/src/locales/en.json` and `frontend/public/locales/de.json`. `tr()` is never called at module scope.
- Migrations are additive only.
- Go is not installed on the workstation. Run Go and Node in containers from the HyCanvas checkout:

```bash
hgo() { podman run --rm --network host -v "$PWD/backend:/src" -v hc-gomod:/go/pkg/mod -v hc-gobuild:/root/.cache/go-build -w /src -e DATABASE_URL -e JWT_SECRET docker.io/library/golang:1.26-bookworm go "$@"; }
hnode() { podman run --rm -v "$PWD:/app" -w /app docker.io/library/node:24-bookworm "$@"; }
```

## Review Focus

| Input or condition | Expected | Pinned in |
| --- | --- | --- |
| Portrait phone photo whose rotation exists only in EXIF | Upright after metadata removal | Task 2 |
| Motion photo with an MP4 behind the JPEG, holding its own location | Video part removed | Task 2 |
| Immich key revoked while the editor is open | "Reconnect Immich", user stays signed in to HyCanvas | Tasks 4, 6 |
| Search text changed while an older search is still running | Older results never replace newer ones | Task 6 |
| User disconnects, then opens the editor again | Button gone, cached key no longer usable | Tasks 3, 6 |

## File Structure

| File (HyCanvas) | Responsibility |
| --- | --- |
| `backend/internal/immich/metadata.go` | Remove metadata from JPEG, PNG, WebP |
| `backend/internal/immich/client.go` | Immich HTTP calls |
| `backend/internal/immich/service.go` | Keys, cache, permission check, choosing original or preview |
| `backend/internal/migrations/sql/20261226000000_user_immich_keys/migration.sql` | Key table |
| `backend/internal/httpapi/immich.go` | Routes and error mapping |
| `frontend/src/lib/immich.ts` | Connection status hook |
| `frontend/src/components/settings/ImmichSettings.tsx` | Settings tab |
| `frontend/src/components/editor/ImmichPanel.tsx` | Editor panel |

Edited: `uploads.go`, `server.go`, `cmd/api/main.go`, `packages/sdk/src/index.ts`, `SettingsApp.tsx`, `settings/tabs.ts`, `ToolRail.tsx`, `EditorPanels.tsx` (one `export`), `en.json`, `de.json`.

---

### Task 1: Measure the build

Decides how much memory the builder VM (VMID 111, 2 GB, off after 40 minutes) needs.

**Files:** none changed; creates the HyCanvas checkout.

**Interfaces:**
- Produces: checkout on branch `immich-connector`, and the VM memory figure used in Task 7.

- [ ] **Step 1: Create the checkout**

```bash
git clone https://github.com/hyscaler/HyCanvas.git ~/Programmierprojekte/HyCanvas
cd ~/Programmierprojekte/HyCanvas && git switch -c immich-connector v0.4.1
```

- [ ] **Step 2: Build the unmodified image with 2, 4 and 6 GB, one after the other**

Run in the background: `time podman build --no-cache --memory 2g --memory-swap 2g --cpus 4 -t hc-measure .`, then with `4g` and `6g`. Stop at the first size that succeeds.
Expected: one size succeeds in under 20 minutes. The VM also has to run the tests, the other images and the scans within its 40 minutes.

- [ ] **Step 3: Report the figure to the operator and stop for a decision**

pve had about 6 GB available on 2026-12-26. If no size fits, or the build takes longer than 20 minutes, the VM route in the spec does not work and the build location has to be decided again.

---

### Task 2: Remove metadata

**Files:**
- Create: `backend/internal/immich/metadata.go`
- Test: `backend/internal/immich/metadata_test.go`

**Interfaces:**
- Produces: `func StripMetadata(data []byte) ([]byte, error)`, `var ErrUnsupportedImage error`

Rules per format:

| Format | Keep | Remove |
| --- | --- | --- |
| JPEG | Image data, APP0, APP2 only if `ICC_PROFILE`, APP14 | All other APPn, COM, everything after EOI |
| PNG | Everything else | `eXIf`, `tEXt`, `zTXt`, `iTXt`, `tIME`, everything after `IEND` |
| WebP | Everything else | `EXIF`, `XMP ` chunks and their VP8X flags; RIFF size corrected |

If the orientation is 2 to 8, write a new Exif block that holds only tag `0x0112`. Finding the JPEG's EOI means walking the segments between scans (progressive files have several), treating `FF 00` and `FF D0`-`FF D7` inside scan data as data.

- [ ] **Step 1: Write the failing tests**

Build fixtures in the test: encode a 4x2 image with `image/jpeg` and `image/png`, then insert segments by hand. Embed a small WebP as base64. Every fixture carries the marker text `GPS-SECRET` in each segment that must go.

```go
func TestStripMetadata_RemovesEverythingIdentifying(t *testing.T) // jpeg, png, webp: !bytes.Contains(out, []byte("GPS-SECRET")); jpeg and png still decode to 4x2
func TestStripMetadata_KeepsOrientation(t *testing.T)            // jpeg with orientation 6: exifOrientation(out) == 6
func TestStripMetadata_KeepsICCProfile(t *testing.T)             // bytes.Contains(out, []byte("ICC_PROFILE"))
func TestStripMetadata_DropsMotionPhotoVideo(t *testing.T)       // jpeg + "ftypmp42GPS-SECRET": out ends in FF D9, no "ftyp"
func TestStripMetadata_ProgressiveJPEG(t *testing.T)             // embedded progressive fixture still decodes
func TestStripMetadata_RefusesWhatItCannotParse(t *testing.T)    // truncated jpeg, gif, empty: errors.Is(err, ErrUnsupportedImage), out == nil
```

- [ ] **Step 2: Run them.** `hgo test ./internal/immich/` Expected: FAIL, `undefined: StripMetadata`
- [ ] **Step 3: Implement `StripMetadata`** with one function per format and a shared `orientationTIFF(o int) []byte`. Any length running past the buffer returns `ErrUnsupportedImage`.
- [ ] **Step 4: Run them again.** Expected: PASS
- [ ] **Step 5: Commit** `feat(immich): remove metadata from imported photos`

---

### Task 3: Immich client, keys and service

**Files:**
- Create: `backend/internal/immich/client.go`, `backend/internal/immich/service.go`, the migration
- Test: `backend/internal/immich/client_test.go`, `backend/internal/immich/service_test.go`

**Interfaces:**
- Consumes: `StripMetadata`; `secrets.EncryptAISecret(plain, secret string, nonce []byte) (secrets.Encrypted, error)`, `secrets.DecryptAISecret(enc secrets.Encrypted, secret string) (string, error)`
- Produces:

```go
var ErrNotConfigured, ErrNotConnected, ErrKeyInvalid, ErrForbidden, ErrUnreachable, ErrNotFound, ErrBadRequest error

type Status struct {
	Available bool     `json:"available"`         // IMMICH_URL is set
	Connected bool     `json:"connected"`         // a key is stored
	Missing   []string `json:"missing,omitempty"` // permissions a refused key lacks
}
type Photo struct {
	ID       string `json:"id"`
	Filename string `json:"filename"`
	TakenAt  string `json:"takenAt"` // Immich localDateTime
}
type PhotoPage struct {
	Items []Photo `json:"items"`
	Next  string  `json:"next,omitempty"` // opaque
}
type Album struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Count   int    `json:"count"`
	CoverID string `json:"coverId,omitempty"`
	Shared  bool   `json:"shared"`
}
type PhotoQuery struct{ Text, AlbumID, Next string }

func NewService(db DBTX, secret, baseURL string) (*Service, error) // "" = not configured; error unless http(s) with a host
func (s *Service) Status(ctx context.Context, userID string) (Status, error)
func (s *Service) Connect(ctx context.Context, userID, apiKey string) (Status, error)
func (s *Service) Disconnect(ctx context.Context, userID string) error
func (s *Service) Photos(ctx context.Context, userID string, q PhotoQuery) (PhotoPage, error)
func (s *Service) Albums(ctx context.Context, userID string) ([]Album, error)
func (s *Service) Thumbnail(ctx context.Context, userID, photoID string) (data []byte, mime string, err error)
func (s *Service) Download(ctx context.Context, userID, photoID string) (data []byte, filename string, err error) // cleaned
```

Immich calls, all with header `x-api-key`:

| Purpose | Request |
| --- | --- |
| Check key | `GET /api/api-keys/me`; `permissions` must contain `all` or all four from the spec |
| Recent, album | `POST /api/search/metadata` `{"size":60,"cursor":…,"orderBy":{"field":"localDateTime","direction":"desc"},"filter":{"type":{"eq":"IMAGE"},"visibility":{"eq":"timeline"},"albumIds":{"any":[id]}}}`; next = `assets.nextCursor` |
| Search | `POST /api/search/smart` `{"query":…,"size":60,"page":n,"filter":{…}}`, same filter; next = `assets.nextPage` |
| Albums | `GET /api/albums` |
| Thumbnail | `GET /api/assets/{id}/thumbnail?size=thumbnail&edited=true` |
| Details | `GET /api/assets/{id}` |
| Original | `GET /api/assets/{id}/original?edited=true` |
| Preview | `GET /api/assets/{id}/thumbnail?size=preview&edited=true` |

`Next` is `c:<cursor>` or `p:<page>`; anything else is `ErrBadRequest`. Limits: 15 s and 5 MB for lists and thumbnails, 60 s and 25 MB for photos. The client refuses redirects. Upstream 401 is `ErrKeyInvalid`, 403 `ErrForbidden`, 400 and 404 on an asset `ErrNotFound`, transport errors and 5xx `ErrUnreachable`.

- [ ] **Step 1: Write the migration**

```sql
-- Homelab patch: one Immich API key per user, encrypted like the AI keys.
CREATE TABLE IF NOT EXISTS "user_immich_keys" (
    "user_id" UUID PRIMARY KEY REFERENCES "users"(id) ON DELETE CASCADE,
    "key_cipher" TEXT NOT NULL,
    "key_iv" TEXT NOT NULL,
    "key_tag" TEXT NOT NULL,
    "updated_at" TIMESTAMPTZ NOT NULL DEFAULT now()
);
```

- [ ] **Step 2: Write the failing client tests** against an `httptest` server that records requests

```go
func TestPhotos_RecentUsesFilterAndCursor(t *testing.T)  // body equals the table; deprecated fields absent; Next "c:abc" is sent as cursor "abc"
func TestPhotos_SearchPagesByNumber(t *testing.T)        // Next "p:2" is sent as page 2
func TestPhotos_RejectsForeignNextToken(t *testing.T)    // Next "x" -> ErrBadRequest, no request sent
func TestIDsMustBeUUIDs(t *testing.T)                    // photo "../users/me", album "x" -> ErrBadRequest, no request sent
func TestClient_RefusesRedirects(t *testing.T)           // 302 -> ErrUnreachable, target never called
func TestClient_MapsStatus(t *testing.T)                 // 401, 403, 404, 500, closed server -> errors above
func TestErrorsNeverContainTheKey(t *testing.T)          // !strings.Contains(err.Error(), key)
func TestDownload_OriginalForWebFormats(t *testing.T)    // image/jpeg -> /original called, result is cleaned
func TestDownload_PreviewForHEICAndLargeFiles(t *testing.T) // image/heic and a 26 MB original -> preview called
func TestDownload_StoresNothingUncleaned(t *testing.T)   // unparseable original and preview -> error, data == nil
```

- [ ] **Step 3: Write the failing service tests**, skipping without `DATABASE_URL` like `internal/ai/personal_test.go` and using its transaction pattern

```go
func TestConnect_StoresEncrypted_DB(t *testing.T)          // Connected true; key_cipher does not contain the key
func TestConnect_ReportsMissingPermissions_DB(t *testing.T) // key without album.read -> Connected false, Missing ["album.read"], no row
func TestConnect_FailedReplacementKeepsOldKey_DB(t *testing.T)
func TestKeysAreSeparatePerUser_DB(t *testing.T)           // each user's calls carry only their own key
func TestDisconnect_DropsCachedKey_DB(t *testing.T)        // Photos after Disconnect -> ErrNotConnected, no request sent
func TestStatus_NotConfigured(t *testing.T)                // baseURL "" -> Available false; Photos -> ErrNotConfigured
```

- [ ] **Step 4: Run them.** Start a throwaway database first, and remove it after Task 4:

```bash
podman run -d --name hc-testdb -e POSTGRES_HOST_AUTH_METHOD=trust -p 127.0.0.1:55432:5432 docker.io/library/postgres:18
export DATABASE_URL=postgresql://postgres@127.0.0.1:55432/postgres JWT_SECRET=test-only
hgo run ./cmd/api   # applies the migrations; stop it once it listens
hgo test ./internal/immich/
```

Expected: FAIL, undefined names.

- [ ] **Step 5: Implement `client.go` and `service.go`.** The key cache is a mutex-guarded map with a five-minute lifetime; `Connect` and `Disconnect` delete the user's entry. `Connect` validates before it writes.
- [ ] **Step 6: Run them again.** Expected: PASS, no skipped tests
- [ ] **Step 7: Commit** `feat(immich): client, encrypted keys and photo download`

---

### Task 4: Routes

**Files:**
- Create: `backend/internal/httpapi/immich.go`
- Modify: `backend/internal/uploads/uploads.go`, `backend/internal/httpapi/server.go` (`Deps`, mount beside `mountStock`), `backend/cmd/api/main.go`
- Test: `backend/internal/httpapi/immich_test.go`

**Interfaces:**
- Consumes: everything Task 3 produces
- Produces: `func (s *uploads.Service) StoreImage(ctx context.Context, userID, workspaceID, filename string, data []byte) (UploadedAsset, error)`, which checks membership like `ImportFromURL`, then calls `store` with `requireImage` true. `Deps.Immich *immich.Service`. Routes, all behind `requireAuth`:

| Route | Success |
| --- | --- |
| `GET /v1/me/immich` | 200 `Status` |
| `PUT /v1/me/immich` `{"apiKey"}` | 200 `Status` (`missing` set when refused) |
| `DELETE /v1/me/immich` | 204 |
| `GET /v1/immich/photos?q=&albumId=&next=` | 200 `PhotoPage` |
| `GET /v1/immich/albums` | 200 `[]Album` |
| `GET /v1/immich/photos/{photoId}/thumb` | 200 bytes, `Cache-Control: private, max-age=86400`, `X-Content-Type-Options: nosniff` |
| `POST /v1/workspaces/{id}/assets/from-immich` `{"photoId"}` | 201 `UploadedAsset` |

| Error | Status, code | English text |
| --- | --- | --- |
| `ErrNotConfigured` | 404 `immich_not_configured` | Immich is not set up on this server. |
| `ErrNotConnected` | 409 `immich_not_connected` | Connect Immich in your settings first. |
| `ErrKeyInvalid` | 409 `immich_key_invalid` | Immich no longer accepts your API key. |
| `ErrForbidden` | 409 `immich_forbidden` | Your Immich API key is missing a permission. |
| `ErrUnreachable` | 502 `immich_unreachable` | Immich is not responding. |
| `ErrNotFound` | 404 `immich_photo_not_found` | This photo is no longer in Immich. |
| `ErrBadRequest` | 400 `invalid_body` (exists) | |
| `StripMetadata` failed twice | 422 `immich_photo_unsupported` | This photo can't be used in a design. |

Upload errors go through the existing `uploadsProblem`.

- [ ] **Step 1: Write the failing tests**

```go
func TestImmichRoutes_RequireLogin(t *testing.T)             // every route without a session -> 401
func TestImmichRoutes_RefuseHyCanvasAPIKeys(t *testing.T)    // Bearer hyk_... -> 403 or 401, handler not reached
func TestImmichProblem_NeverAnswers401(t *testing.T)         // every error above -> the listed status and code
func TestImmichThumb_IsPrivatelyCached(t *testing.T)         // headers as listed
func TestFromImmich_ChecksMembershipBeforeDownloading_DB(t *testing.T) // foreign workspace -> 403, Immich stub not called
func TestFromImmich_StoresCleanCopy_DB(t *testing.T)         // 201; stored bytes contain no "GPS-SECRET"
```

- [ ] **Step 2: Run them.** `hgo test ./internal/httpapi/ -run Immich` Expected: FAIL
- [ ] **Step 3: Implement.** `main.go` reads `IMMICH_URL`, passes `aiSecret`, and exits with a clear message if the URL is invalid. Add the error texts to `en.json` and `de.json`.
- [ ] **Step 4: Run the whole backend suite.** `hgo vet ./... && hgo test ./...` Expected: PASS, including `problem_code_test.go`. If a test fails, check whether it also fails on `v0.4.1`.
- [ ] **Step 5: Remove the test database.** `podman rm -f hc-testdb`
- [ ] **Step 6: Commit** `feat(immich): API routes`

---

### Task 5: SDK and settings tab

**Files:**
- Create: `frontend/src/lib/immich.ts`, `frontend/src/components/settings/ImmichSettings.tsx`
- Modify: `packages/sdk/src/index.ts`, `frontend/src/components/settings/SettingsApp.tsx`, `frontend/src/components/settings/tabs.ts`, both catalogs
- Test: `frontend/src/components/settings/ImmichSettings.test.tsx`

**Interfaces:**
- Consumes: the routes from Task 4
- Produces: SDK types `ImmichStatus`, `ImmichPhoto`, `ImmichPhotoPage`, `ImmichAlbum` mirroring the Go structs, and methods

```ts
getImmichStatus(): Promise<ImmichStatus>
connectImmich(apiKey: string): Promise<ImmichStatus>
disconnectImmich(): Promise<void>
immichPhotos(q: { text?: string; albumId?: string; next?: string }): Promise<ImmichPhotoPage>
immichAlbums(): Promise<ImmichAlbum[]>
importFromImmich(workspaceId: string, photoId: string): Promise<UploadedAsset>
```

  and `useImmichStatus(): { status: ImmichStatus | null; refresh: () => void }` in `lib/immich.ts`; `null` while loading or after an error. `immichThumbUrl(photoId: string): string` in the same file, passed through `resolveAssetUrl`.

- [ ] **Step 1: Write the failing tests**, mocking `@/lib/sdk` as `AiProviderSettings.test.tsx` does

```ts
it("connects, clears the field and shows Connected")
it("names missing permissions and does not show Connected")   // missing ["album.read"] -> text contains "album.read"
it("never shows a stored key")                                // connected: no input holds a value
it("asks before disconnecting")                               // confirmAction false -> disconnectImmich not called
it("links to the source of this modified version")            // href https://github.com/sebgad/podman-images
```

- [ ] **Step 2: Run them.** `hnode sh -c 'npm ci && npm run build:packages && npm test -w frontend -- ImmichSettings'` Expected: FAIL
- [ ] **Step 3: Implement.** Add `"immich"` to `settingsTabs` (title "Immich settings"). `SettingsApp` leaves the tab out unless `status?.available`. The page lists the four permissions so the user can tick them in Immich.
- [ ] **Step 4: Run them again.** Expected: PASS
- [ ] **Step 5: Commit** `feat(immich): settings tab`

---

### Task 6: Editor button and panel

**Files:**
- Create: `frontend/src/components/editor/ImmichPanel.tsx`
- Modify: `frontend/src/components/editor/ToolRail.tsx`, `frontend/src/components/editor/EditorPanels.tsx` (export `placeImage`), both catalogs
- Test: `frontend/src/components/editor/ImmichPanel.test.tsx`, `frontend/src/components/editor/ToolRail.immich.test.tsx`

**Interfaces:**
- Consumes: Task 5's SDK methods, `useImmichStatus`, `immichThumbUrl`; `placeImage(url: string, provenance?: Record<string, unknown>)`, `PanelShell`
- Produces: `ImmichPanel({ workspaceId, onDisconnected }: { workspaceId: string | null; onDisconnected: () => void })`

Layout follows the approved mockup: title, tabs Recent and Albums (styles from `StockPanel`), search box with placeholder "Describe a photo, e.g. beach sunset", two-column grid, month headings in Recent only. Icon: lucide `Images`, label "Immich", directly below Stock.

- [ ] **Step 1: Write the failing rail tests**

```ts
it("hides Immich when the user has not connected it")      // connected false -> no button
it("hides Immich while loading and when the check fails")  // status null -> no button
it("shows Immich directly after Stock when connected")
it("closes the panel when the connection is gone")         // onDisconnected -> panel and button gone
```

- [ ] **Step 2: Write the failing panel tests**

```ts
it("groups recent photos by month")                        // 2026-12-24 and 2026-11-02 -> "December 2026", "November 2026"
it("opens an album and returns to the album list")
it("searches after typing stops and replaces the grid")
it("ignores an older search that answers late")            // resolve "beach" after "beach sunset" -> only the latter's photos
it("loads the next page and never repeats a photo")
it("imports once on a double click, then places the photo") // importFromImmich called once; placeImage got the resolved upload URL
it("offers Reconnect when Immich refuses the key")         // code immich_key_invalid -> link to /settings/immich/
it("offers Try again when Immich is unreachable")
it("explains why nothing was placed when storage is full")
```

- [ ] **Step 3: Run them.** `hnode npm test -w frontend -- Immich` Expected: FAIL
- [ ] **Step 4: Implement.** Use the generation counter from `StockPanel` against late answers and an `IntersectionObserver` for loading more. Code `immich_not_connected` calls `onDisconnected`. Add `"immich"` to `Tool` and `INSERT_TOOLS`.
- [ ] **Step 5: Run the whole frontend suite.** `hnode sh -c 'npm test -w frontend && npm run lint -w frontend && npm run gen:theme:check && npm run lint:theme && node scripts/i18n-coverage.mjs de'` Expected: PASS, German without gaps
- [ ] **Step 6: Commit** `feat(immich): editor panel`

---

### Task 7: Image

**Files (podman-images):**
- Create: `hycanvas-immich/Dockerfile`, `build.sh`, `push.sh`, `check.sh`, `README.md`, `patches/*.patch`
- Modify: `README.md`

**Interfaces:**
- Consumes: branch `immich-connector`, the memory figure from Task 1
- Produces: `docker.io/sebgad/hycanvas-immich:0.4` and `:<exact version>`

- [ ] **Step 1: Export the patch.** `git -C ~/Programmierprojekte/HyCanvas format-patch v0.4.1 -o ~/Programmierprojekte/podman-images/hycanvas-immich/patches`
- [ ] **Step 2: Write `Dockerfile` and `build.sh`.** `build.sh` starts with `set -eu` and finds the newest tag with `git ls-remote --tags --refs https://github.com/hyscaler/HyCanvas.git 'v0.4.*' | sed 's|.*/||' | sort -V | tail -1`, failing if it is empty. The `Dockerfile` is upstream's, with a first stage that clones that tag with `--filter=blob:none` (a shallow clone lacks the blobs a three-way merge needs) and runs `git apply --3way` on each patch, and with `go vet ./... && go test ./...` and the frontend tests before the build steps. The version is `<tag>-immich`. Label `org.opencontainers.image.source` names `podman-images`.
- [ ] **Step 3: Write `push.sh` and `check.sh`.** Push `:0.4` and the exact version; scan `:0.4`. Both like the neighbouring directories.
- [ ] **Step 4: Prove that a bad patch stops the build.** Change one context line in a copy of a patch and build. Expected: `build.sh` exits non-zero and creates no image.
- [ ] **Step 5: Build the real image and run it** as a throwaway pod with `postgres:18`, `IMMICH_URL=https://immich.invalid`. Expected: `/readyz` returns 200, `/v1/me/immich` returns 401 without login, the settings tab is visible after signup, and there is no Immich button in the editor.
- [ ] **Step 6: Prove the way back.** Start `docker.io/hycanvas/hycanvas:0.4` on the same database and storage. Expected: `/readyz` returns 200 and an uploaded picture still loads.
- [ ] **Step 7: Commit.** The README explains how to renew the patch after a conflict. Do not push: `origin/main` is what the VM builds and publishes, so that is the operator's step, together with the VM's memory.

---

### Task 8: Deployment

**Files (homelab-infra):**
- Modify: `inventories/production/group_vars/hycanvas/env.yml`, `playbooks/hycanvas/templates/k8s/deployment.yml.j2`, `docs/image-update-strategy.md`, `docs/podman-image-builder.md`

**Interfaces:**
- Consumes: the published image from Task 7

- [ ] **Step 1: Add the settings** from the spec's "Deployment changes" table: `hycanvas_image`, `hycanvas_asset_quota_bytes: 21474836480`, env `IMMICH_URL` and `ASSET_QUOTA_BYTES` (quoted), and `{{ immich_domain }}` under `hostAliases`.
- [ ] **Step 2: Render the manifest** with the ad-hoc template module, SSO on and off. Expected: valid YAML, both env entries are strings, three host aliases with SSO.
- [ ] **Step 3: Lint.** `ansible-lint --offline playbooks/hycanvas/hycanvas.yml` and `yamllint` on `env.yml`. Expected: no failures
- [ ] **Step 4: Update the docs.** HyCanvas moves to the `sebgad/*` images, with the line tag `0.4`.
- [ ] **Step 5: Hand over the command** once the image is on Docker Hub:

```fish
ansible-playbook -i inventories/production/hosts.ini playbooks/hycanvas/hycanvas.yml --tags podman-user-setup,deploy-app,podman-kube-start --ask-vault-password
```

---

### Task 9: Check with the real Immich

The operator enters their own key; it never appears in the session.

- [ ] **Step 1: Before connecting.** No Immich button in the editor, Immich tab in the settings.
- [ ] **Step 2: Connect with a key lacking `album.read`.** The page names `album.read`. Then connect with all four.
- [ ] **Step 3: Browse.** Recent matches Immich's timeline, a search finds something sensible, an own album is complete.
- [ ] **Step 4: Shared album.** Compare its photo count with Immich. If photos added by other people are missing, record it in the spec as a known limit and tell the operator.
- [ ] **Step 5: Place** a portrait phone photo with a location, a HEIC photo and an edited photo. All upright, edits visible. Download the uploads and check them with `exiftool -gps:all`. Expected: no output.
- [ ] **Step 6: Second user.** A second person connects their own key and sees only their photos.
- [ ] **Step 7: Disconnect.** The button is gone after reopening the editor, and the placed photos are still there.
