# Petdex contract verification (Companion Phase B, Block 2)

**Verified on:** 2026-06-25

**Method:** Read-only HTTP probes (`curl -I`, `curl`, inspection of HTML/JSON
and a ZIP downloaded to a temporary scratch directory). No `npx`, Petdex CLI,
script execution, or downloads to app storage.

## Findings

- **Verified canonical URL:** `https://petdex.dev` (HTTP 200).
  - `https://petdex.crafter.run` → **308** redirect to `https://petdex.dev`.
  - `kPetdexUrlVerified` is set to `true`, enabling **View Petdex** in the external browser.
- **There is no public JSON listing or search API.** All tested endpoints
  (`/api/pets`, `/api/companions`, `/api/v1/pets`, `/api/search`,
  `/api/registry`, `/pets.json`, `/api/trpc/pets.list`, …) returned **404**.
  The catalog appears only in server-rendered HTML (Next.js RSC payload).
  Programmatic retrieval would depend on fragile, unversioned scraping.
- **Direct in-app installation is not safe** under this contract. See
  [Why direct installation is unsafe](#why-direct-installation-is-unsafe).

## Observed infrastructure (from the petdex.dev CSP)

| Resource | Host |
|---|---|
| App / SSR | `petdex.dev` (Next.js on Cloudflare) |
| Assets / media | `assets.petdex.dev` (Cloudflare R2) |
| Authentication (publishing only) | `clerk.petdex.dev` (Clerk) |

## Asset layout (direct, public HTTPS with ETag)

- **Curated pets:**
  - `https://assets.petdex.dev/curated/<slug>/pet.json` → 200 `application/json`
  - `https://assets.petdex.dev/curated/<slug>/spritesheet.webp` → 200 `image/webp`
  - No `zip.zip` for curated pets.
  - Observed slugs: `boba`, `noir-webling`.
- **User uploads:**
  - `https://assets.petdex.dev/pets/<id-hash>/sprite.webp` → 200 `image/webp`
  - `https://assets.petdex.dev/pets/<id-hash>/zip.zip` → 200 (`pet.json` + `spritesheet.webp`)
  - `https://assets.petdex.dev/pets/<id-hash>/preview.webp`
  - Observed IDs: `2-fortnight-afb6630b6fa3`, `11-8115f64f9fbf`.

The `zip.zip` downloaded for inspection contained exactly these two files:

```
pet.json            243 bytes
spritesheet.webp    ~1.77 MB   (RIFF…WEBP VP8L — WebP lossless válido)
```

## Actual `pet.json` schema (same for curated and user pets)

```json
{
  "id": "2-fortnight",
  "displayName": "2-Fortnight",
  "description": "…",
  "spritesheetPath": "spritesheet.webp"
}
```

### Fields missing from Petdex `pet.json`

- `frameWidth`, `frameHeight`, `cols`, `rows`, `fps` (grid geometry).
- `states` (mapping from idle/run/waiting/wave/failed/jump to row, frames, and loop).
- `author`, `license`.

Geometry (`width`, `height`, `states`, `frames`) appears only in each pet page's
HTML RSC payload, not in a stable manifest.

## Why direct installation is unsafe

The Phase A `Companion` model requires `frameWidth`, `frameHeight`, `cols`,
`rows`, `fps`, and the `states{}` map to slice and animate the spritesheet.
Installation rules also require valid `author`, `license`, and `slug` values.
The Petdex contract:

1. Does not satisfy the Companion schema: geometry and `states` are missing.
2. Does not include `author` or `license` in the assets.
3. Does not offer a listing API; the catalog would require fragile Next.js RSC
   scraping, which can break on a deployment.

The sprint rules required valid manifests with an author and license and ruled
out fragile scraping. **Block 3** (live gallery) and **Block 4** (direct Petdex
installation) were therefore skipped.

## What the app supports

- **View Petdex** (US5) opens the verified URL in the system browser. It does not
  download anything.
- **Local import of a Petdex ZIP.** Petdex `pet.json` is minimal, but its
  spritesheets follow the Phase A grid: 192×208 frames. Both observed samples,
  `noir-webling` and `2-fortnight`, were 1536×1872 (8×9). If `pet.json` omits
  `grid`/`states`, `CompanionImportService` builds a Phase A manifest by
  inferring `cols = width/192` and `rows = height/208` from the WebP/PNG header
  without decoding it, then applying the standard state map
  (idle/run/waiting/wave/failed). It uses `author`="Petdex" and
  `license`="unknown (Petdex)". The importer rejects dimensions that are not
  multiples of 192×208 and explains why. Users can download a pet in the browser
  and import it locally. The app does not fetch it or install it via an API.

## ZIP format supported by local import

`BoundedCompanionZip` accepts only single-disk, unencrypted ZIP32 files with
STORE (0) or DEFLATE (8) entries, UTF-8 names, and optional data descriptors.
The observed Petdex `zip.zip` (`pet.json` and `spritesheet.webp`) uses this
format. The importer rejects traditional or strong encryption, ZIP64, multiple
volumes, and other codecs (bzip2, LZMA, zstd, and others) before inflating any
data. Limits: 12 MiB and 256 entries.

The Pets UI maps `UnsupportedCompanionZipException` to
`CompanionImportException.unsupportedZipFormat` and shows
`petImportUnsupportedZip`. The user can download the Petdex ZIP again or
re-create it without a password using standard ZIP compression. Corrupt or
malformed ZIPs still show the generic error. This is based on source and tests,
not Android-device execution.

## When to reconsider direct installation

Safe in-app installation requires a documented public API with a stable,
versioned manifest per pet. Along with the spritesheet, it must publish grid
geometry (`frameWidth/frameHeight/cols/rows/fps`), `states`, `author`, and
`license`. Until then, direct installation is out of scope. Local import
(Block 5) is user-controlled, strictly validated, and does not use the network.

## Recheck on 2026-06-26 (read-only `curl` probes)

An unattended recheck for feature 006 found no safe contract for the in-app
gallery or remote installation:

- JSON listing remained unavailable. `https://petdex.dev/api/pets`, `/pets.json`,
  and `/api/v1/pets` returned `404`.
- The curated manifest (`assets.petdex.dev/curated/boba/pet.json`) returned `200`
  and still contained only `id`, `displayName`, `description`, and
  `spritesheetPath`. It did not include `frameWidth/frameHeight/cols/rows/fps`,
  `states`, `author`, or `license`.

The Phase 4 decision-tree condition was not met. Remote galleries and
installation by slug remained out of scope. The supported paths were opening
Petdex externally and importing a ZIP downloaded by the user. Pets screen copy
clarified that the app does not download or install a pet by itself.

## Recheck on 2026-06-25 (read-only `curl` probes)

This recheck also found no safe contract for an in-app gallery or remote installation:

- `https://petdex.dev/` → `200`; `https://petdex.crafter.run/` → `308` → petdex.dev.
- No JSON listing API. `/api/pets`, `/api/companions`, `/api/v1/pets`,
  `/api/search`, `/pets.json`, and `/api/registry` returned `404`.
  `robots.txt` reports `Disallow: /api/`.
- `sitemap.xml` returned `200` and enumerated pet pages as
  `https://petdex.dev/pets/<slug>` (about 10.4k entries). It is an XML web-page
  list, not an API: no pagination, search, or per-pet metadata beyond `loc` and
  `lastmod`.
- Slugs do not resolve deterministically to assets. `curated/boba/pet.json` and
  `curated/boba/spritesheet.webp` returned `200`, but user pets `aang`,
  `2-fortnight`, and `ada-lovelace` did not resolve under `curated/<slug>` or
  `pets/<slug>`. User assets live under a hashed ID discoverable only by
  scraping the details page, for example
  `assets.petdex.dev/pets/aang-71d06f672df2/sprite.webp` (and `zip.zip`).
- Curated `pet.json` still provided only `id`, `displayName`, `description`,
  and `spritesheetPath`; no `frameWidth/frameHeight/cols/rows/fps`, `states`,
  `author`, or `license`.

The Phase 4 decision-tree condition was not met. An in-app gallery would have
required scraping HTML for the hashed asset ID and inferring geometry missing
from the manifest, rather than using a stable endpoint and a directly
validatable `pet.json`. Remote galleries and installation by slug stayed out of
scope. The supported options remained the external link and local ZIP import,
which infers 192×208 geometry and detects frames by row.
