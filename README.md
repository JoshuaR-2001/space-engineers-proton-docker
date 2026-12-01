# Space Engineers Dedicated Server on Linux — Proton-Wine + fsync

A Docker stack that runs the (Windows-only) Space Engineers 1 dedicated server on Linux.
Compared with the usual Wine 9 images it uses Valve's Proton-Wine 11 with **fsync**, which
roughly halves the simulation load of the same world.

```bash
git clone https://github.com/JoshuaR-2001/space-engineers-proton-docker.git
cd space-engineers-proton-docker
docker compose up -d --build
docker compose logs -f        # wait for "Game ready..."
```

The first start downloads about 8 GB from Steam. Connect in the game with
**Join Game → Direct connect → `your-ip:27016`**.

## Why it is faster

Space Engineers spreads physics over many threads that wake each other constantly. Under plain
Wine every one of those signals goes through a single helper process (`wineserver`). With fsync
the Linux kernel handles them directly through futexes.

Measured on one modded world (43 mods, ~104,000 PCU, no players, 6 cores, 8 GB):

| | Wine 9 image | this image | change |
|---|---|---|---|
| CPU, 10-minute average | 200 % | 114 % | −43 % |
| of which kernel time | 55 % | 26 % | −54 % |
| `wineserver` process | 24.8 % | 4.4 % | −82 % |
| Simulation load, average ¹ | 55 % | 28 % | −49 % |
| World load time | 91 s | 81 s | −11 % |

¹ Share of the 16.7 ms tick budget. Wine 9 cannot answer the Remote API, so that value was
measured with the same Proton-Wine build and fsync switched off.

One world, one machine, no players: treat the numbers as an indication, not a promise.
Sim speed was 1.0 in both setups; what you gain is headroom before it drops.

## Requirements

- Linux on x86-64 with kernel **5.16 or newer** (fsync needs `futex_waitv`; check with `uname -r`)
- Docker with the Compose plugin
- 8 GB RAM for the server (more for large modded worlds), about 15 GB disk
- UDP port 27016 reachable from the internet (firewall / router port forwarding)

## Configuration

Copy `.env.example` to `.env` and adjust. Everything is optional.

| Variable | Default | Meaning |
|---|---|---|
| `SERVER_NAME` | `Space Engineers Server` | Name in the server list. Only used when the config is first created. |
| `INSTANCE_NAME` | `SE` | Folder name of the instance |
| `SE_PORT` | `27016` | UDP game port, published 1:1 |
| `SE_CPUS` | `4` | CPU cores the container may use |
| `SE_MEMORY` | `8g` | Memory limit |
| `MOD_COLLECTION` | empty | Steam Workshop collection ID(s) or URL(s), comma separated — see below |
| `SKIP_UPDATE` | `0` | `1` = do not contact Steam on start |

Apply changes with `docker compose up -d`.

### Game settings, mods, admins

Everything else lives in `SpaceEngineers-Dedicated.cfg` inside the data volume:

```bash
docker compose exec space-engineers sh -c 'cat /appdata/space-engineers/instances/*/SpaceEngineers-Dedicated.cfg'
docker volume inspect space-engineers-proton-docker_se-data   # shows the path on the host
```

Edit the file on the host, then `docker compose restart`. On every start the entrypoint copies
session settings, the mod list (`<Mods>`) and administrators (`<Administrators>`, SteamID64) from
the cfg into the world save. Without that step the server ignores cfg changes once a world exists.

### Mod pack from a Workshop collection

Put your mods into a (public or unlisted) Steam Workshop collection and set its ID:

```env
MOD_COLLECTION=1234567890
```

On every start the collection is read from Steam and its items become the server's mod list;
the server then downloads new mods and updates existing ones. Change the collection in Steam,
run `docker compose restart`, done. Several collections can be given, separated by commas.

- The collection **replaces** the `<Mods>` list in the cfg. Mods you add to the cfg by hand are
  dropped while `MOD_COLLECTION` is set.
- **Removing a mod from the collection removes its blocks from the world** on the next start.
- If Steam cannot be reached or the collection is private, the previous list is kept and a
  warning is logged.
- Collections inside collections are not followed.
- With a collection set, a new world is created from the premade checkpoint before the first
  start, so the mods are active right away.

### Bringing an existing world

Stop the server, copy your world folder to `instances/<INSTANCE_NAME>/Saves/<WorldName>/` in the
volume and start again. The save with the newest `Sandbox.sbc` is loaded.

### A second server on the same machine

Clone into a second folder and set another `SE_PORT` (e.g. `27017`) and `container_name`.
Never map different host and container ports: the server announces the port it listens on to
Steam, and a second server on the default port would hijack the first one's list entry.

## Operation

| Task | Command |
|---|---|
| Logs | `docker compose logs -f` (see [Reading the logs](#reading-the-logs)) |
| Restart | `docker compose restart` |
| Update the game | `docker compose restart` (SteamCMD runs on every start) |
| Update this stack | `git pull && docker compose up -d --build` |
| Backup | stop the server, then archive `instances/` from the volume |

**Stopping saves the world.** The server itself ignores SIGTERM, so the entrypoint forwards
`docker compose stop` / `restart` as Ctrl+C (SIGINT): the server saves and exits within a few
seconds (exit code 0). Images built before this change were killed after the grace period without
a final save — rebuild once with `docker compose up -d --build`.

### Reading the logs

```bash
# Follow everything live (Ctrl+C only leaves the view, the server keeps running)
docker compose logs -f --tail 100

# Follow only the detailed Space Engineers log live
docker compose logs -f --tail 100 | grep -F "[Space Engineers]"

# Read the last 10,000 lines of it
docker compose logs --tail 10000 | grep -F "[Space Engineers]"

# Save it to a file, e.g. for a bug report
docker compose logs --no-color | grep -F "[Space Engineers]" > se.log

# Only the short console output, without the detailed log
docker compose logs -f | grep -vF "[Space Engineers]"
```

The lines with the prefix `[Space Engineers]` are the server's detailed log file
(`SpaceEngineersDedicated_*.log` in the instance folder: mod errors, exceptions, statistics),
copied line by line into the container log. They survive restarts and crashes there, while the
file itself is replaced on every start. The container log is capped at 3 × 10 MB (`logging` in
`docker-compose.yml`).

### Updating

```bash
cd space-engineers-proton-docker
git pull
docker compose up -d --build
```

This rebuilds the image and restarts the server once (the world is saved on stop). World, config
and mods live in the `se-data` volume and are kept.

Keep your own settings in `.env`, which `git pull` never touches. If you edited
`docker-compose.yml` directly, `git pull` may refuse to update; move those settings to `.env` and
run `git checkout docker-compose.yml` first. This matters most for the port: `SE_PORT` is used
in two places of the compose file, and changing only one of them leaves the server without a
published port.

A new **game** version needs no update of this stack: `docker compose restart` is enough.

### Reading sim speed

The VRage Remote API listens on port 8080 inside the container (not published). It works under
this Wine version, so you can monitor sim speed. Requests are HMAC-SHA1 signed with the
`RemoteSecurityKey` from the cfg; see Keen's Remote API documentation for the signature format.

## How it works

- `Dockerfile` — Debian 13, Proton-Wine 11 (standalone build from
  [Kron4ek/Wine-Builds](https://github.com/Kron4ek/Wine-Builds), checksum pinned), SteamCMD.
  The Wine prefix with .NET Framework 4.8 is copied from
  [devidian/spaceengineers](https://github.com/Devidian/docker-spaceengineers), pinned by digest.
- `WINEFSYNC=1` turns fsync on. `PROTON_DISABLE_LSTEAMCLIENT=1` is required: without it
  Proton-Wine redirects the server's own `steamclient64.dll` and the server exits with
  *"Error starting Steam dedicated server"*.
- `entrypoint.sh` — installs/updates the game, creates the default config, syncs the cfg into the
  world, and sets `WINE_CPU_TOPOLOGY` so the server sees as many cores as its CPU limit allows
  (and is pinned to the least busy ones). Without that, a 4-core container on a 32-core host
  starts 32 worker threads that get in each other's way.

## Troubleshooting

- **No `fsync: up and running.` in the log** — kernel older than 5.16. The server still runs, without the gain.
- **`Error starting Steam dedicated server`** — `PROTON_DISABLE_LSTEAMCLIENT` was removed or overridden.
- **Server not in the list / cannot connect** — UDP `SE_PORT` not open, or host and container port differ.
- **`WARNING: update NOT applied`** — Steam was unreachable; the server starts with the installed build.
- **Killed after hours of play** — memory limit reached; raise `SE_MEMORY`.

## Not included

- No web interface, no RCON (the game has none).
- ntsync, the successor of fsync (kernel 6.14+), is not used yet.

## License and credits

MIT, see [LICENSE](LICENSE). Space Engineers is a trademark of Keen Software House; this project
is not affiliated with them. The game server is downloaded from Steam at runtime and is not part
of this repository.
