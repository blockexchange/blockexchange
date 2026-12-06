# In-game schematic search & browser with image previews

## Context
Right now the only way to get a schematic from the server is to already know its `user/name` (`/bx_load`, the sync download wizard). Players should be able to search and browse schematics in-game, see preview images, and load a schematic from the results.

The server already has what's needed:
- `POST /api/search/schema`: `keywords`, `user_name`, `order_column`, `limit`, `offset`, … Client function: `blockexchange.api.search_schemas`, [api/schema.lua:91](api/schema.lua#L91).
- `GET /api/schema/{uid}/screenshot?kind=iso_0|iso_90|iso_180|iso_270|map&width=&height=`: returns a PNG resized on the server, or 404 if there is none. The mod has no client for it yet.

The mod's effective minimum version is Luanti 5.9 (the `promise` dependency requires it). So `core.dynamic_add_media{filedata=…, to_player=…}` can send the downloaded PNG bytes straight to the player's client, with no temp file. `Promise.dynamic_add_media` already exists in `promise/util.lua:73`.

## Preview delivery
- **Primary:** `dynamic_add_media` (ephemeral, per player, named `bx_preview_<schema_uid>_<kind>_<w>.png`). The client caches it, so formspecs only reference the texture name and stay small when they are redrawn.
- **Fallback:** if `dynamic_add_media` is missing, returns false, or rejects, use the inline texture `"[png:" .. core.encode_base64(png)`. The fallback only fetches small thumbnails, so the formspec stays a reasonable size.
- Keep a per-player cache of texture strings: `sent[playername][key] = texture`, so each image is downloaded and sent only once per session. Clear it with `core.register_on_leaveplayer`.
- **No preview** (404 or error): show a "no preview" placeholder texture. This is generated once at startup with `core.encode_png`, a small grey image, used as `[png:` base64. No new asset file is needed.

## Changes

### 1. `api/screenshot.lua` (new; load it in [init.lua:42-51](init.lua#L42-L51) with the other API files)
`blockexchange.api.get_schema_screenshot(schema_uid, kind, width, height)`:
- Calls `Promise.http(http, url.."/api/schema/"..uid.."/screenshot?kind=..&width=..&height=..")`.
- Resolves with the PNG bytes (`res.text()`) if `code == 200`, otherwise with `nil`.
- No version gate: older servers return 404, which just means "no preview".

### 2. `search/preview.lua` (new)
- `blockexchange.search_preview.get(playername, schema_uid, kind, w, h)`: returns a promise for a texture string, which is always usable because it falls back to the placeholder.
- It handles the HTTP fetch, `Promise.dynamic_add_media({filename, filedata=png, to_player=playername, ephemeral=true})`, the `[png:` fallback, and the per-player cache.
- Each fetch gets a timeout via `Promise.with_timeout`, about 5 s.
- `get_many(playername, entries, ...)` uses `Promise.all` so one page of thumbnails loads in parallel.

### 3. `search/ui.lua` (new): the formspec, written in the same style as [sync/ui.lua](sync/ui.lua)
It uses exit buttons only and redraws after each action, because `Promise.formspec` resolves on quit. Per-player context keeps the query, page, results and selection, so going back preserves the state.

**List page** (about 12×10):
- Top row:
  - a keyword field (`keywords`; also accepts `user/` to filter by `user_name`),
  - a sort dropdown: newest (`mtime`) / most stars (`stars`) / created (`created`),
  - a Search button; Enter also submits.
- A 3×2 grid of `image_button[...;<thumb texture>;btn_show_<n>;]`, each with the name and the `by user · stars` line underneath.
  - Thumbnails are fetched at 256×192 with `iso_0`.
  - The page is shown only after its thumbnails are loaded. Thumbnails already in the cache appear immediately.
- Prev/next buttons. Page size is 6; the search requests `limit = 7` to detect whether a next page exists, so no count request is needed.
- Shows "no results" and errors as labels.

**Detail page:**
- A large preview (512×384), with rotate buttons that cycle `iso_0/90/180/270` and a `map` button.
- The info:
  - name, user, short description, description (in a `textarea`),
  - size, part count, downloads, stars, license, modified date, tags,
  - required mods, with missing ones highlighted (same logic as `get_missing_mods`, [sync/ui.lua:459](sync/ui.lua#L459)).
- Buttons:
  - **Back** returns to the list with its state kept.
  - **Load** is shown only with the `blockexchange` priv; otherwise a hint is shown instead.

**Load:** this reuses the existing download wizard, which already handles placement at pos1 or the player position, the protection check, the overlap warning, emerge, one-off vs synced mode, and the final message.
- Call `blockexchange.sync_ui.show_download(playername, { found = entry })`.
- If the wizard is cancelled, return to the detail page.

### 4. [sync/ui.lua](sync/ui.lua): small changes
- `sync_ui.show_download(playername, opts)`: if `opts.found` is given, set:
  - `ctx.found`,
  - `ctx.source = username.."/"..name`, so Back to step 1 still works,
  - `ctx.missing_mods`,
  - `ctx.step = 2`.

  The default mode becomes `"copy"` when the wizard is opened from search. Return `nil` when cancelled, as it does today.
- Move `label`, `has_action` and `get_indexed_button` into `blockexchange.ui` ([util/ui.lua](util/ui.lua)) so the search UI can reuse them. `sync/ui.lua` keeps local aliases to them, so its behaviour stays the same.

### 5. Entry points
- New `commands/search.lua`: `Promise.register_chatcommand("bx_search", { params = "[keywords]", func = show search (the keywords prefill the field and run the search), handle_success = false })`.
  - Load it in the online-only block of [init.lua:101-123](init.lua#L101-L123), together with `search/preview.lua` and `search/ui.lua`. These come after `sync/ui.lua`, because the search UI depends on it.
- In [commands/bx.lua](commands/bx.lua), add a 4th top-nav button **Search** (make the buttons about 2.3 wide) that opens `blockexchange.search_ui.show(playername)`.
- In [readme.md](readme.md), document `/bx_search` in the commands section.
- Add `search/` to the ldoc config, if one exists.

### 6. Tests: `mtt/search_spec.lua` (register it in [init.lua:144-165](init.lua#L144-L165))
- Move `script_formspecs`/`expect` from [mtt/sync_ui_spec.lua:52](mtt/sync_ui_spec.lua#L52) into a shared `mtt/util.lua` (loaded before the specs), and use it in both specs.
- **API test:** `get_schema_screenshot` with an unknown uid resolves with `nil`. With a schema that was just uploaded (same setup as `load_save.spec.lua`), it resolves with either a string starting with `\137PNG` or `nil`, because the test server may not render screenshots.
- **UI test:** stub `Promise.dynamic_add_media` (record the calls, then resolve). Script these steps:
  1. search for the uploaded schema's name,
  2. check the result button is in the formspec,
  3. open the detail page,
  4. press Load and step through the wizard: placement → mode copy → download,
  5. check that the nodes were placed.
- **Fallback test:** make the stub reject, and check that the formspec contains `[png:`.

## Notes / risks
- `Promise.http_debug` (turned on in CI) dumps the binary PNG data into the log. This is only noise, and I'm leaving it as is. As an optional follow-up, `Promise.http` could stop logging non-text bodies.
- `.luacheckrc` needs no changes: everything stays under the `blockexchange` global.

## Verification
1. Run `luacheck .` and make sure it is clean.
2. Run `docker compose up --abort-on-container-exit` (postgres, bx, mtt) and make sure all specs pass, the new ones included.
3. Manual test against `https://bx.luanti.ch` on a local world (`secure.http_mods = blockexchange`):
   - `/bx_search house` shows a grid of thumbnails, and prev/next works.
   - Opening a detail page shows the large preview, and rotation works.
   - Load → place at my position → copy places the build.
   - A schematic without a screenshot shows the placeholder.
   - Without the `blockexchange` priv, there is no Load button.
4. Repeat the manual test with `core.dynamic_add_media` overridden to return false. Previews should still appear through the `[png:` fallback.
