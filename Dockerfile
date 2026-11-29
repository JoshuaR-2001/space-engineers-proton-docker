# Space Engineers Dedicated Server on Proton-Wine 11 with fsync.
#
# The Wine prefix (.NET Framework 4.8 + VC runtime) is taken from
# devidian/spaceengineers, pinned by digest. Only the prefix is copied; the
# runtime here is Debian 13 with Valve's Wine branch (standalone build by Kron4ek).
FROM devidian/spaceengineers@sha256:15bd1fff0d524dbfbb6cfd50c9d64deec57e778d9bf86598275f28427bfaa7a9 AS prefix

FROM debian:13-slim
ARG WINE_URL=https://github.com/Kron4ek/Wine-Builds/releases/download/proton-11.0-3/wine-proton-11.0-3-amd64-wow64.tar.xz
ARG WINE_SHA256=152cfcbc7b5e97ab40bfb648aecb8f874fd4a17246b6491c77fe8295374c9718
ARG DEBIAN_FRONTEND=noninteractive

# lib32gcc-s1: SteamCMD is a 32-bit program. The rest is what Wine actually
# loads without a display (wow64 build: 64-bit libraries only).
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      ca-certificates curl xz-utils lib32gcc-s1 \
      libfreetype6 libfontconfig1 libgnutls30t64 libunwind8 libkrb5-3 libgssapi-krb5-2 \
 && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL -o /tmp/wine.tar.xz "$WINE_URL" \
 && echo "$WINE_SHA256  /tmp/wine.tar.xz" | sha256sum -c - \
 && mkdir /opt/wine && tar -xJf /tmp/wine.tar.xz -C /opt/wine --strip-components=1 && rm /tmp/wine.tar.xz

RUN mkdir -p /opt/steamcmd /usr/games \
 && curl -fsSL https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz | tar -xz -C /opt/steamcmd \
 && printf '#!/bin/sh\nexec /opt/steamcmd/steamcmd.sh "$@"\n' > /usr/games/steamcmd && chmod +x /usr/games/steamcmd \
 && /usr/games/steamcmd +quit

COPY --from=prefix /root/server /root/server

# WINEFSYNC: thread synchronisation through kernel futexes instead of the
# single wineserver process - this is where the performance comes from.
# PROTON_DISABLE_LSTEAMCLIENT: Proton redirects steamclient64.dll to its bridge
# to the Linux Steam client. The dedicated server ships the Windows DLL itself
# and fails with "Error starting Steam dedicated server" if it is redirected.
ENV WINEPREFIX=/root/server WINEARCH=win64 WINEDEBUG=-all \
    PATH=/opt/wine/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    WINEFSYNC=1 PROTON_DISABLE_LSTEAMCLIENT=1

# Upgrade the prefix to the new Wine once, at build time. The test aborts the
# build if .NET 4.8 did not survive.
RUN wineboot -u && wineserver -w \
 && test -f /root/server/drive_c/windows/Microsoft.NET/Framework64/v4.0.30319/clr.dll

COPY default.cfg /opt/se/default.cfg
COPY entrypoint.sh /opt/se/entrypoint.sh
VOLUME /appdata/space-engineers
EXPOSE 27016/udp
ENTRYPOINT ["/opt/se/entrypoint.sh"]
