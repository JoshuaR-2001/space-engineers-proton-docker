#!/bin/sh
# Entrypoint: install/update the Space Engineers Dedicated Server via SteamCMD,
# create a default config on first start, load the newest save and start the
# server under Proton-Wine with fsync.
set -u
BASE=/appdata/space-engineers
GAME_DIR=$BASE/SpaceEngineersDedicated
INST=$(printf '%s' "${INSTANCE_NAME:-SE}" | tr -cd 'A-Za-z0-9_-')
[ -n "$INST" ] || INST=SE
INSTANCE_DIR=$BASE/instances/$INST
CFG=$INSTANCE_DIR/SpaceEngineers-Dedicated.cfg
SE_EXE=$GAME_DIR/DedicatedServer64/SpaceEngineersDedicated.exe
SE_MANIFEST=$GAME_DIR/steamapps/appmanifest_298740.acf

# ── Install / update ───────────────────────────────────────────────
steamcmd_run() {
  # Platform must be set BEFORE login, otherwise the first run of a fresh
  # SteamCMD fails with "Missing configuration".
  /usr/games/steamcmd +@sSteamCmdForcePlatformType windows +force_install_dir $GAME_DIR \
    +login anonymous +app_update 298740 ${1:-} +quit || true
}
manifest_value() {
  [ -f "$SE_MANIFEST" ] || return 1
  sed -n "s/.*\"$1\"[^\"]*\"\([0-9]*\)\".*/\1/p" "$SE_MANIFEST" | head -n 1
}
# Bit 2 of StateFlags = "update required". SteamCMD's exit code and the
# presence of the .exe say nothing about whether the update went through.
update_pending() {
  SF=$(manifest_value StateFlags) || return 0
  [ -n "$SF" ] || return 0
  [ $((SF & 2)) -ne 0 ]
}

if [ "${SKIP_UPDATE:-0}" = 1 ] && [ -f "$SE_EXE" ]; then
  echo "[se] SKIP_UPDATE=1 - not contacting Steam"
else
  echo "[se] Installing/updating Space Engineers Dedicated Server via SteamCMD (~8 GB on first start)"
  i=1
  while [ $i -le 3 ]; do
    steamcmd_run
    if [ -f "$SE_EXE" ] && ! update_pending; then break; fi
    # Usual cause of a stuck update: Steam refuses the old installed manifest to
    # anonymous users. Without the manifest it skips the delta; "validate" keeps
    # unchanged files and only downloads the difference.
    if [ -f "$SE_EXE" ] && [ -f "$SE_MANIFEST" ]; then
      echo "[se] Update stuck (installed $(manifest_value buildid), target $(manifest_value TargetBuildID)) - forcing full validation"
      mv "$SE_MANIFEST" "$SE_MANIFEST.stale-$(date +%Y%m%d-%H%M%S)"
      ls -1t "$SE_MANIFEST".stale-* 2>/dev/null | tail -n +4 | while read -r old; do rm -f "$old"; done
      steamcmd_run validate
      if [ -f "$SE_EXE" ] && ! update_pending; then break; fi
    fi
    echo "[se] SteamCMD attempt $i failed - retrying in 10s"
    i=$((i+1))
    sleep 10
  done
fi
echo  # SteamCMD does not end its output with a newline
if [ ! -f "$SE_EXE" ]; then
  echo "[se] ERROR: installation via SteamCMD failed"
  exit 1
fi
# A Steam outage must not take the server offline: start with the old build, but say so.
if [ "${SKIP_UPDATE:-0}" != 1 ] && update_pending; then
  echo "[se] WARNING: update NOT applied, starting old build $(manifest_value buildid). See /root/Steam/logs/content_log.txt"
else
  echo "[se] Game build: $(manifest_value buildid)"
fi

# ── Config ─────────────────────────────────────────────────────────
mkdir -p "$INSTANCE_DIR/Saves"
if [ ! -f "$CFG" ]; then
  echo "[se] No config found - creating default config (Star System world)"
  # XML-escape the name, then escape what is special in a sed replacement.
  SN=$(printf '%s' "${SERVER_NAME:-Space Engineers Server}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' | sed 's/[&|\\]/\\&/g')
  sed "s|\$SN|$SN|" /opt/se/default.cfg > "$CFG"
fi
# VRage Remote API (port 8080, not published): lets you read sim speed and
# players. The key is generated once and stays in the cfg.
grep -q "<RemoteApiEnabled>" "$CFG" || sed -i "s|</MyConfigDedicated>|  <RemoteApiEnabled>true</RemoteApiEnabled>\n</MyConfigDedicated>|" "$CFG"
grep -q "<RemoteSecurityKey" "$CFG" || sed -i "s|</MyConfigDedicated>|  <RemoteSecurityKey></RemoteSecurityKey>\n</MyConfigDedicated>|" "$CFG"
grep -q "<RemoteApiPort>" "$CFG" || sed -i "s|</MyConfigDedicated>|  <RemoteApiPort>8080</RemoteApiPort>\n</MyConfigDedicated>|" "$CFG"
if grep -qE "<RemoteSecurityKey ?/>|<RemoteSecurityKey></RemoteSecurityKey>" "$CFG"; then
  RKEY=$(head -c 16 /dev/urandom | base64)
  sed -i "s|<RemoteSecurityKey />|<RemoteSecurityKey>$RKEY</RemoteSecurityKey>|; s|<RemoteSecurityKey/>|<RemoteSecurityKey>$RKEY</RemoteSecurityKey>|; s|<RemoteSecurityKey></RemoteSecurityKey>|<RemoteSecurityKey>$RKEY</RemoteSecurityKey>|" "$CFG"
fi
# The server announces its own port to Steam, so it has to listen on the same
# number that is published on the host (compose maps SE_PORT:SE_PORT).
PORT=$(printf '%s' "${SE_PORT:-27016}" | tr -cd '0-9')
[ -n "$PORT" ] || PORT=27016
sed -i "s|<ServerPort>[^<]*</ServerPort>|<ServerPort>$PORT</ServerPort>|" "$CFG"
echo "[se] Game port: $PORT/udp"

# ── Mods from Steam Workshop collections ───────────────────────────
# MOD_COLLECTION: one or more collection IDs (or URLs). On every start the
# collections are resolved and their items become the mod list of the cfg -
# the collection is the single source of truth. The server then downloads or
# updates the mods itself. If Steam cannot be reached or a collection comes
# back empty, the existing list is kept: starting a world without its mods
# would delete their blocks.
if [ -n "${MOD_COLLECTION:-}" ]; then
  IDS=""
  for COL in $(printf '%s' "$MOD_COLLECTION" | tr -c '0-9' ' '); do
    ITEMS=$(curl -fsS -m 20 -d "collectioncount=1&publishedfileids[0]=$COL" \
              https://api.steampowered.com/ISteamRemoteStorage/GetCollectionDetails/v1/ 2>/dev/null \
            | grep -o '{"publishedfileid":"[0-9]*","sortorder":[0-9]*,"filetype":0}' \
            | grep -o '"publishedfileid":"[0-9]*"' | grep -o '[0-9][0-9]*')
    if [ -z "$ITEMS" ]; then
      echo "[se] WARNING: collection $COL could not be read (Steam unreachable, wrong ID or not public) - keeping the existing mod list"
      IDS=""
      break
    fi
    IDS="$IDS $ITEMS"
  done
  if [ -n "$IDS" ]; then
    MODXML="<Mods>$(printf '%s\n' $IDS | awk '!seen[$0]++ { printf "<ModItem><Name>%s.sbm</Name><PublishedFileId>%s</PublishedFileId><PublishedServiceName>Steam</PublishedServiceName></ModItem>", $0, $0 }')</Mods>"
    # The cfg may be one long line or pretty-printed; perl handles both.
    MODXML="$MODXML" perl -0pi -e 's{<Mods\s*/>|<Mods>.*?</Mods>}{$ENV{MODXML}}s' "$CFG"
    echo "[se] Mods from collection(s): $(grep -o "<PublishedFileId>" "$CFG" | wc -l)"
  fi
fi

# ── World ──────────────────────────────────────────────────────────
# A brand-new world is created by the server from the premade checkpoint, and
# that ignores the mod list of the cfg. With a collection set, copy the
# checkpoint into Saves ourselves so the sync below adds the mods before the
# very first start.
if [ -n "${IDS:-}" ] && ! ls "$INSTANCE_DIR"/Saves/*/Sandbox.sbc >/dev/null 2>&1; then
  PRE=$(sed -n 's|.*<PremadeCheckpointPath>Z:\([^<]*\)</PremadeCheckpointPath>.*|\1|p' "$CFG" | tr '\\' '/')
  WN=$(sed -n 's|.*<WorldName>\([^<]*\)</WorldName>.*|\1|p' "$CFG" | tr -cd 'A-Za-z0-9 _-')
  if [ -f "$PRE/Sandbox.sbc" ] && [ -n "$WN" ]; then
    cp -r "$PRE" "$INSTANCE_DIR/Saves/$WN"
    echo "[se] New world '$WN' created from $(basename "$PRE") so the collection mods apply from the first start"
  fi
fi
LAST=$(ls -1dt "$INSTANCE_DIR"/Saves/*/Sandbox.sbc 2>/dev/null | head -n 1)
if [ -n "$LAST" ]; then
  WORLD=$(basename "$(dirname "$LAST")")
  echo "[se] Loading existing save: $WORLD"
  sed -i "s|<LoadWorld.*|<LoadWorld>Z:\\\\appdata\\\\space-engineers\\\\instances\\\\$INST\\\\Saves\\\\$WORLD</LoadWorld>|" "$CFG"
  # Once a world exists the server ignores SessionSettings and Mods in the cfg;
  # the world config (Sandbox_config.sbc, older saves: Sandbox.sbc) wins. So the
  # cfg is copied into the world on every start - edit the cfg, restart, done.
  TARGET=$(dirname "$LAST")/Sandbox_config.sbc
  [ -f "$TARGET" ] || TARGET=$LAST
  echo "[se] Syncing settings and mods from the config into the world save ($(basename "$TARGET"))"
  cp "$TARGET" "$TARGET.bak"
  SYNC_TAGS="GameMode MaxPlayers OnlineMode EnvironmentHostility AutoHealing
    WeaponsEnabled CargoShipsEnabled ThrusterDamage EnableCopyPaste EnableSpectator
    AutoSaveInMinutes InventorySizeMultiplier AssemblerSpeedMultiplier
    AssemblerEfficiencyMultiplier RefinerySpeedMultiplier WelderSpeedMultiplier
    GrinderSpeedMultiplier HarvestRatioMultiplier HackSpeedMultiplier
    CharacterSpeedMultiplier BlocksInventorySizeMultiplier SpawnShipTimeMultiplier
    ProceduralDensity PredefinedAsteroids EnableVoxelDestruction StationVoxelSupport EnableVoxelHand
    ViewDistance EnableSpiders EnableWolfs EnableDrones MaxDrones EnableEncounters
    EnablePlanetaryEncounters EnableContainerDrops EnableOxygen
    EnableOxygenPressurization EnableJetpack EnableRadiation PermanentDeath
    EnableRespawnShips SpawnWithTools EnableSurvivalBuffs EnableAutorespawn
    EnableSpaceSuitRespawn BlockLimitsEnabled MaxGridSize MaxBlocksPerPlayer
    TotalPCU MaxFloatingObjects MaxFactionsCount EnableIngameScripts EnableResearch
    EnableSubgridDamage DestructibleBlocks EnableConvertToStation EnableSupergridding
    EnableSunRotation SunRotationIntervalMinutes WeatherSystem WeatherLightingDamage
    EnvironmentDamageMultiplier EnableEconomy EnableBountyContracts EnablePcuTrading
    TradeFactionsCount ReputationDecayRate EconomyTickInSeconds TrashRemovalEnabled
    VoxelTrashRemovalEnabled BackpackDespawnTimer PlayerInactivityThreshold
    RemoveOldIdentitiesH MaxBackupSaves EnableFriendlyFire EnableTurretsFriendlyFire
    EnableTeamBalancing InfiniteAmmo SyncDistance PhysicsIterations
    SimplifiedSimulation AdaptiveSimulationQuality EnableSelectivePhysicsUpdates"
  # A tag missing from the save cannot be replaced by sed, it has to be inserted.
  SETBLOCK=/tmp/se-settings.xml
  MISSING=/tmp/se-missing.xml
  sed -n "/<Settings/,/<\/Settings>/p" "$TARGET" > "$SETBLOCK"
  : > "$MISSING"
  for tag in $SYNC_TAGS; do
    VAL=$(grep -m1 -o "<$tag>[^<]*</$tag>" "$CFG")
    [ -n "$VAL" ] || continue
    if grep -q "<$tag>" "$SETBLOCK"; then
      sed -i "/<Settings/,/<\/Settings>/s|<$tag>[^<]*</$tag>|$VAL|" "$TARGET"
    else
      printf '    %s\n' "$VAL" >> "$MISSING"
    fi
  done
  if [ -s "$MISSING" ]; then
    echo "[se] Adding $(wc -l < "$MISSING" | tr -d ' ') setting(s) missing from the world save"
    awk -v mf="$MISSING" '
      /<Settings/ && !d { print; while ((getline l < mf) > 0) print l; d=1; next }
      { print }
    ' "$TARGET" > "$TARGET.new" && mv "$TARGET.new" "$TARGET"
  fi
  rm -f "$SETBLOCK" "$MISSING"
  MODIDS=$(grep -o "<PublishedFileId>[0-9]*</PublishedFileId>" "$CFG" | grep -o "[0-9][0-9]*")
  MODS_TMP=/tmp/se-mods.xml
  if [ -n "$MODIDS" ]; then
    {
      echo "  <Mods>"
      for id in $MODIDS; do
        printf '    <ModItem>\n      <Name>%s.sbm</Name>\n      <PublishedFileId>%s</PublishedFileId>\n      <PublishedServiceName>Steam</PublishedServiceName>\n    </ModItem>\n' "$id" "$id"
      done
      echo "  </Mods>"
    } > "$MODS_TMP"
  else
    echo "  <Mods />" > "$MODS_TMP"
  fi
  awk -v mf="$MODS_TMP" '
    /<Mods ?\/>/ && !done { while ((getline l < mf) > 0) print l; done=1; next }
    /<Mods>/ && !done { while ((getline l < mf) > 0) print l; done=1; skip=1; next }
    skip && /<\/Mods>/ { skip=0; next }
    skip { next }
    { print }
  ' "$TARGET" > "$TARGET.new" && mv "$TARGET.new" "$TARGET"
  echo "[se] Mods in world save: $(grep -c "<PublishedFileId>" "$TARGET")"
  # Admins: <Administrators> in the cfg is not enough, the checkpoint needs
  # <PromotedUsers>. Only 17-digit SteamID64 values are taken.
  ADMINIDS=$(awk '/<Administrators>/{f=1} f{print} /<\/Administrators>/{f=0}' "$CFG" | grep -oE "[0-9]{17}")
  PROM_TMP=/tmp/se-promoted.xml
  {
    echo "  <PromotedUsers>"
    if [ -n "$ADMINIDS" ]; then
      echo "    <dictionary>"
      for sid in $ADMINIDS; do
        printf '      <item>\n        <Key>%s</Key>\n        <Value>Admin</Value>\n      </item>\n' "$sid"
      done
      echo "    </dictionary>"
    else
      echo "    <dictionary />"
    fi
    echo "  </PromotedUsers>"
  } > "$PROM_TMP"
  awk -v pf="$PROM_TMP" '
    /<PromotedUsers ?\/>/ && !d { while ((getline l < pf) > 0) print l; d=1; next }
    /<PromotedUsers>/ && !d { while ((getline l < pf) > 0) print l; d=1; s=1; next }
    s && /<\/PromotedUsers>/ { s=0; next }
    s { next }
    /<\/MyObjectBuilder_Checkpoint>/ && !d { while ((getline l < pf) > 0) print l; d=1; print; next }
    { print }
  ' "$LAST" > "$LAST.new" && mv "$LAST.new" "$LAST"
  echo "[se] Admins in world save: $(sed -n "/<PromotedUsers>/,/<\/PromotedUsers>/p" "$LAST" | grep -c "<Key>")"
else
  echo "[se] No save found - a new world will be created from the config"
  sed -i "s|<LoadWorld.*|<LoadWorld />|" "$CFG"
fi
rm -f "$INSTANCE_DIR"/SpaceEngineersDedicated_*.log


# ── Runtime ────────────────────────────────────────────────────────
# The container sees every host CPU but may only use its limit. SE sizes its
# worker pool by the reported CPU count; WINE_CPU_TOPOLOGY reports the allowed
# number and pins the server to that many CPUs - the ones that were least busy
# during the last second. A preset WINE_CPU_TOPOLOGY is left alone.
pick_cpus() {
  { grep '^cpu[0-9]' /proc/stat; sleep 1; grep '^cpu[0-9]' /proc/stat; } | awk -v n="$1" '
    { id = substr($1, 4) + 0; busy = $2 + $3 + $4 + $7 + $8 + $9
      if (id in first) load[id] = busy - first[id]; else first[id] = busy
      if (id > max) max = id }
    END {
      for (k = 0; k < n; k++) {
        best = -1
        for (id = 0; id <= max; id++)
          if ((id in load) && !(id in taken) && (best < 0 || load[id] < load[best])) best = id
        if (best < 0) break
        taken[best] = 1
      }
      out = ""
      for (id = 0; id <= max; id++) if (id in taken) out = out (out == "" ? "" : ",") id
      print out
    }'
}
if [ -z "${WINE_CPU_TOPOLOGY:-}" ] && read -r QUOTA PERIOD < /sys/fs/cgroup/cpu.max 2>/dev/null && [ "$QUOTA" != max ]; then
  NCPU=$(( (QUOTA + PERIOD - 1) / PERIOD ))
  if [ "$NCPU" -ge 2 ] && [ "$NCPU" -lt "$(nproc)" ]; then
    CPUS=$(pick_cpus "$NCPU")
    if [ "$(printf '%s' "$CPUS" | tr -cd ',' | wc -c)" -eq $((NCPU - 1)) ]; then
      export WINE_CPU_TOPOLOGY="$NCPU:$CPUS"
    fi
  fi
fi
echo "[se] Runtime: $(wine --version 2>/dev/null), fsync=${WINEFSYNC:-0}, CPU topology=${WINE_CPU_TOPOLOGY:-host}"

rm -f "$INSTANCE_DIR"/SpaceEngineersDedicated_*.log
cd $GAME_DIR/DedicatedServer64
echo "[se] Starting Space Engineers Dedicated Server (instance: $INST)"
# No exec: the shell stays PID 1 and forwards the stop signal. The server ignores
# SIGTERM (docker stop), so it used to be killed after the grace period without a
# final save. On SIGINT (Ctrl+C) it saves the world and exits by itself.
SE_PID=
trap 'echo "[se] Stop requested - saving world and shutting down"; [ -n "$SE_PID" ] && kill -INT "$SE_PID" 2>/dev/null' TERM INT
wine SpaceEngineersDedicated.exe -noconsole -ignorelastsession -path "Z:\\appdata\\space-engineers\\instances\\$INST" &
SE_PID=$!
# The console output above is only a short version. Copy the detailed log file
# into the container log as well, prefixed so it can be filtered:
#   docker compose logs | grep -F "[Space Engineers]"
(
  while kill -0 "$SE_PID" 2>/dev/null && ! ls "$INSTANCE_DIR"/SpaceEngineersDedicated_*.log >/dev/null 2>&1; do sleep 1; done
  tail -n +1 -F "$INSTANCE_DIR"/SpaceEngineersDedicated_*.log 2>/dev/null | sed -u 's/\r$//; s/^/[Space Engineers] /'
) &
wait "$SE_PID"
RC=$?
# wait returns as soon as the signal arrives - keep waiting for the real exit.
while kill -0 "$SE_PID" 2>/dev/null; do
  wait "$SE_PID"
  RC=$?
done
sleep 1  # let the log copy catch the last lines (crash trace) before the container ends
exit $RC
