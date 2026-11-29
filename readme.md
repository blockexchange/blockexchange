Luanti blockexchange mod

![](https://github.com/blockexchange/blockexchange/workflows/luacheck/badge.svg)
![](https://github.com/blockexchange/blockexchange/workflows/test/badge.svg)
![](https://github.com/blockexchange/blockexchange/workflows/ldoc/badge.svg)
[![Coverage Status](https://coveralls.io/repos/github/blockexchange/blockexchange/badge.svg?branch=main)](https://coveralls.io/github/blockexchange/blockexchange?branch=main)
[![License](https://img.shields.io/badge/License-MIT%20and%20CC%20BY--SA%203.0-green.svg)](license.txt)
[![Download](https://img.shields.io/badge/Download-ContentDB-blue.svg)](https://content.minetest.net/packages/BuckarooBanzay/blockexchange)

# Overview

The `blockexchange` mod allows you to share and use your builds across different worlds.
It uses a central (configurable) server to exchange schemas (builds) of near infinite size.

The server part lives at https://github.com/blockexchange/blockexchange_server and can be self-hosted.

Schemas can be browsed and administered on the central server: https://bx.luanti.ch

<img src="./blockexchange.png"/>

# Basic usage

## Download

* Start your Luanti app
* Download the `blockexchange` mod in the "Content" tab from the ContentDB.
* Add the `blockexchange` mod to the secure HTTP-Mods settings (search for "http" in the "settings" tab)
* Create a new world and activate the mod
* Grant yourself the needed privs with `/grantme blockexchange`
* Search for an empty place and mark it with `/bx_pos1`
* Browse online for a schema at https://bx.luanti.ch
* Load the schema with the `/bx_load <username> <schemaname>` command (**WARNING**: this may place the schema over existing builds!)
* Have fun!

## Upload

* Start your Luanti app
* Download the `blockexchange` mod in the "Content" tab from the ContentDB.
* Add the `blockexchange` mod to the secure HTTP-Mods settings (search for "http" in the "settings" tab)
* Create a new world and activate the mod
* Grant yourself the needed privs with `/grantme blockexchange`
* Build a thing
* Set positions on the opposite corners with `/bx_pos1` and `/bx_pos2`
* Login with an access token generated from https://bx.luanti.ch: `/bx_login [username] [access_token]`
* Save the schematic with `/bx_save <name>`

## Sync

Synced regions keep a build in sync with a remote schematic: local changes are tracked and uploaded as deltas
(only the changed nodes), remote changes are merged into the local build.

* Open the sync menu with `/bx_sync`
* **Upload selection**: uploads the marked area as new schematic (or links it to an existing schematic of the same size)
  and registers it as synced region
* **Download**: downloads a schematic as synced region (read-only, or read-write if you own it) or as one-off copy
* Inside a synced region `/bx_sync` shows its status with the local and remote changes:
  * **Push** uploads the local changes (with autosave enabled this happens automatically)
  * **Pull** downloads and merges the remote changes, nodes changed on both sides are conflicts that are resolved
    by keeping the local or the remote version
  * **Unlink** removes the sync information, the build stays in the world

Remote changes can be pulled automatically, set on the status page (**Auto-pull**, enabled by default for read-only
downloads) or with `/bx_sync autopull <off|safe|mirror> [id]`.
Synced regions are checked every `blockexchange.autopull_interval` seconds (default 60, servers with api version 1.3
and up are polled with a single request for all regions), **Check now** on the status page checks immediately.
With api version 1.5 and up a single waiting request (long polling, `blockexchange.autopull_longpoll`, enabled by
default) gets notified of remote changes, they are pulled within seconds:

* **safe**: remote changes are merged as long as they don't conflict with local changes, on a conflict the auto-pull
  pauses until a manual pull (or push) resolved it
* **mirror**: remote changes are always applied, nodes changed on both sides take the remote version

# Chat commands

## Offline

Local commands, they don't need the http-api and make no calls "home"

* **/bx_hud [on|off]** enables or disables the blockexchange hud
* **/bx_pos1 [pos?]** mark position 1 (uses WE positions if available)
* **/bx_pos2 [pos?]** mark position 2 (uses WE positions if available)
* **/bx_cleanup** cleans up stray metadata and invalid param2 values
* **/bx_emerge** emerge the selected area
* **/bx_save_local [schematic-name]** saves a local schematic to `<worldmods>/bxschems`
* **/bx_load_local [schematic-name]** loads a local schematic from `<worldmods>/bxschems`
* **/bx_allocate_local [schematic-name]** allocates a local schema

## Online

Online commands, they call the remote-server with the http api

### Read-only

* **/bx** shows the info and settings menu
* **/bx_info** shows infos about the connected blockexchange server
* **/bx_license** sets or displays the license of your uploaded schematics (defaults to CC0)
* **/bx_load [username] [schematic-name]** load a schematic by name onto pos1
* **/bx_placer [username] [schematic-name]** creates a placement tool for the schematic
* **/bx_allocate [username] [schematic-name]** allocates a schematic by name
* **/bx_login [username] [access_token]** logs in with the username and token
* **/bx_cancel** Cancels an active job

### Write (needs a login)

* **/bx_save [schematic-name]** saves/uploads the selected area as a new schematic
* **/bx_sync** opens the sync menu (upload/download wizards, status of the synced region at your position)
* **/bx_sync status [id]** shows the status of a synced region
* **/bx_sync list** lists all synced regions
* **/bx_sync push [id]** uploads the local changes of a synced region
* **/bx_sync pull [mine|theirs] [id]** downloads and merges the remote changes (aborts on conflicts without `mine`/`theirs`)
* **/bx_sync autosave <on|off> [id]** toggles the automatic upload of local changes
* **/bx_sync autopull <off|safe|mirror> [id]** sets the automatic download of remote changes (see "Sync")
* **/bx_sync unlink [id]** removes the sync information of a region (the build stays)
* **/bx_logout** logs out
* **/bx_login** shows the login status

# Privileges

* **blockexchange** can use the blockexchange commands (admin)
* **blockexchange_protected_upload** can upload self-protected areas (survival-compatible)

# Settings

* **blockexchange.url** URL to the central server
* **blockexchange.min_delay** min delay between http calls

The mod also needs the http api:
```
secure.http_mods = blockexchange
```

# Provisioning

If a `bx_provision.json` file exists in the world folder, the configured remote schematic is downloaded once
to the given position on the first player join:

```json
{
	"schema_uid": "a681b2e3-f44a-47e5-b862-5c4714709040",
	"position": { "x": 0, "y": 0, "z": 0 }
}
```

The download is repeated if the `schema_uid` or `position` changes.

The area is registered as synced region with **safe** auto-pull (see "Sync"): remote changes to the schematic are
merged automatically as long as they don't conflict with local changes. Without authentication the synced region
is read-only.

Optional authentication fields:

* `username` and `access_token`: login with an access token (like `/bx_login`)
* `token`: a raw jwt token

If an authentication is provided, the schematic is placed in read/write mode: the player gets logged in
and the synced region gets autosave enabled, so changes are uploaded automatically.
The authenticated user has to be the owner of the schematic.

## Player state

With `"save_player_state": true` (read/write mode only) the position, look direction, hotbar slot, inventory and
area markers of the player are saved to the server every 20 seconds if they changed (setting
`blockexchange.player_state_interval`), when the player leaves and with **/bx_save_state**.
Positions are relative to the provisioned schematic and clamped to the area around it.
A saved state in the `player` field is restored right after the provisioning:

```json
{
	"schema_uid": "a681b2e3-f44a-47e5-b862-5c4714709040",
	"position": { "x": 0, "y": 0, "z": 0 },
	"token": "<jwt>",
	"save_player_state": true,
	"player": {
		"position": { "x": 1.5, "y": 2, "z": -3 },
		"yaw": 1.57, "pitch": -0.2,
		"wield_index": 1,
		"inventory": { "main": ["default:stone 99", ""] },
		"worldedit": { "pos1": { "x": 0, "y": 0, "z": 0 }, "pos2": { "x": 9, "y": 9, "z": 9 } }
	}
}
```

This is used by the "Edit Online" client of the blockexchange server, which starts with a fresh world every time
and writes the config itself. Needs a blockexchange server with api version 1.6 or newer.

## Mapgen mode

With `"mode": "mapgen"` the schematic is placed chunk by chunk while the map generates, instead of emerging
and placing the whole area on the first player join. This suits large schematics that get explored over time:

```json
{
	"schema_uid": "a681b2e3-f44a-47e5-b862-5c4714709040",
	"position": { "x": -32, "y": -32, "z": -32 },
	"mode": "mapgen"
}
```

* The `position` has to be aligned to the mapgen chunks: `(position + 32) % 80 == 0` on every axis
  (for example `-32`, `48`, `128`), the mapgen `chunksize` has to be `5` (default)
* Only chunks that generate after the mod is set up are filled, use a new world or an area that is not generated yet
* All chunks are downloaded into `<worldpath>/bx_provision/<schema_uid>/` on startup, the cache is cleared if the
  remote schematic changes (already generated chunks stay as they are)
* Chunks that generate before their download is available are deleted and generated again when the download arrives
* Read-only: the authentication options are not supported in this mode
* Other mapgens can place trees or decorations across the chunk borders, `mg_name = singlenode` avoids that
* Needs a blockexchange server with api version 1.2 or newer (5x5x5 chunks)

# Api docs

See: https://blockexchange.github.io/blockexchange/

# License

* Code: MIT

* Textures
    * `textures/blockexchange_button*png` CC0 https://opengameart.org/content/ui-pack
    * `textures/blockexchange_check*png` CC0 https://opengameart.org/content/ui-pack
    * Everything else: CC-BY-SA 3.0 (http://www.small-icons.com/packs/16x16-free-application-icons.htm)
