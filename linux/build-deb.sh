#!/usr/bin/env bash
# Build an All-in-One self-contained Debian/Ubuntu .deb package for NodeDeck v4.0 Linux
# (Flutter Desktop UI + Unified Rust nodedeck-engine/nodedeck-ctl + Native nodedeck-stream
#  + Built-in nodedeck-mesh-daemon + Optional Built-in nodedeck-host).
#
# Cross-distro & zero-extra-deps portability design:
# - Statically links minimal FFmpeg 7.1.1 (H.264/HEVC/AV1 + VAAPI + CUDA/NVDEC via dlopen)
#   into nodedeck-stream -> ZERO libavcodecXX / libavutilXX / libswscaleXX SONAME lock-in.
# - Statically links SDL2 (with X11/Wayland/PulseAudio runtime dlopen) + libopus.a
#   into nodedeck-stream -> ZERO libsdl2-2.0-0 / libopus0 external dependency!
# - Bundles libminiupnpc, libopus, libnuma, libevdev, libva, libva-drm into private lib dirs
#   with absolute+relative RUNPATH (/opt/nodedeck[/host]/lib:$ORIGIN[/..]/lib) so binaries
#   resolve cleanly even under AT_SECURE=1 (cap_sys_admin+p).
# - Preserves /opt/nodedeck/nodedeck-mesh-daemon systemd service, /opt/nodedeck/host/bin/nodedeck-host,
#   /etc/nodedeck, and user state (~/.config/nodedeck) completely intact across upgrades.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-${NODEDECK_VERSION:-4.0.1}}"
BUNDLE_HOST="${BUNDLE_HOST:-1}"
STATIC_FFMPEG="${STATIC_FFMPEG:-1}"
STATIC_SDL2="${STATIC_SDL2:-1}"
FFMPEG_PREFIX="${FFMPEG_PREFIX:-$ROOT/.build/ffmpeg-static}"
SDL2_PREFIX="${SDL2_PREFIX:-$ROOT/.build/sdl2-static}"
FLUTTER_APP_DIR="${FLUTTER_APP_DIR:-$ROOT/flutter/apps/nodedeck_flutter}"
FLUTTER_BUNDLE_DIR="${FLUTTER_BUNDLE_DIR:-}"
if [[ -z "${HOST_SRC_DIR:-}" ]]; then
  if [[ -x "$ROOT/.build/host-linux/bin/nodedeck-host" ]]; then
    HOST_SRC_DIR="$ROOT/.build/host-linux"
  else
    HOST_SRC_DIR="/opt/nodedeck/host"
  fi
fi
ARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
case "$ARCH" in
  amd64|x86_64) FLUTTER_ARCH="x64" ;;
  arm64|aarch64) FLUTTER_ARCH="arm64" ;;
  *) FLUTTER_ARCH="x64" ;;
esac
STAGE="$ROOT/.build/deb-stage"
OUT_DIR="$ROOT/artifacts"
DEB_PATH="$OUT_DIR/nodedeck_${VERSION}_${ARCH}.deb"

rm -rf "$STAGE"
mkdir -p \
  "$STAGE/DEBIAN" \
  "$STAGE/opt/nodedeck" \
  "$STAGE/opt/nodedeck/lib" \
  "$STAGE/opt/nodedeck/easytier" \
  "$STAGE/usr/local/bin" \
  "$STAGE/usr/lib/systemd/user" \
  "$STAGE/usr/share/applications" \
  "$STAGE/usr/share/icons/hicolor/256x256/apps" \
  "$STAGE/usr/share/pixmaps" \
  "$OUT_DIR"

COMMON_SRCS=()
for f in "$ROOT"/Sources/CMoonlightCommon/src/*.c; do
  base="$(basename "$f")"
  [[ "$base" == "SunshineCryptoBridge.c" ]] && continue
  COMMON_SRCS+=("$f")
done

if [[ "$STATIC_FFMPEG" == "1" ]]; then
  PREFIX="$FFMPEG_PREFIX" bash "$ROOT/linux/build-ffmpeg-static.sh"
  FFMPEG_CFLAGS="-I${FFMPEG_PREFIX}/include"
  FFMPEG_LIBS=(
    -Wl,--start-group
    "${FFMPEG_PREFIX}/lib/libavcodec.a"
    "${FFMPEG_PREFIX}/lib/libswscale.a"
    "${FFMPEG_PREFIX}/lib/libavutil.a"
    -Wl,--end-group
    -lva -lva-drm -ldrm -lz -ldl
  )
else
  FFMPEG_CFLAGS="$(pkg-config --cflags libavcodec libavutil libswscale)"
  read -r -a FFMPEG_LIBS <<< "$(pkg-config --libs libavcodec libavutil libswscale)"
fi

if [[ "$STATIC_SDL2" == "1" ]]; then
  PREFIX="$SDL2_PREFIX" bash "$ROOT/linux/build-sdl2-static.sh"
  SDL_CFLAGS="-I${SDL2_PREFIX}/include -I${SDL2_PREFIX}/include/SDL2 -D_REENTRANT"
  SDL_LIBS=("${SDL2_PREFIX}/lib/libSDL2.a" -ldl -lpthread -lm)
else
  SDL_CFLAGS="$(pkg-config --cflags sdl2)"
  read -r -a SDL_LIBS <<< "$(pkg-config --libs sdl2)"
fi

OPUS_STATIC_A="$(find /usr/lib /lib -name libopus.a 2>/dev/null | head -n 1 || true)"
if [[ -n "$OPUS_STATIC_A" && -f "$OPUS_STATIC_A" ]]; then
  OPUS_CFLAGS="$(pkg-config --cflags opus)"
  OPUS_LIBS=("$OPUS_STATIC_A")
else
  OPUS_CFLAGS="$(pkg-config --cflags opus)"
  read -r -a OPUS_LIBS <<< "$(pkg-config --libs opus)"
fi

echo "=== [1/5] Compiling native hardware-accelerated streamer (nodedeck-stream) ==="
"${CC:-gcc}" -O2 -std=gnu11 \
  -DHAS_FCNTL=1 -DHAS_IOCTL=1 -DHAS_POLL=1 \
  -DHAS_GETNAMEINFO=1 -DHAS_GETADDRINFO=1 -DHAS_GETHOSTBYNAME_R=1 -DHAS_GETHOSTBYADDR_R=1 \
  -DHAS_INET_PTON=1 -DHAS_INET_NTOP=1 -DHAS_MSGHDR_FLAGS=1 -DHAS_SOCKLEN_T=1 -DNDEBUG=1 \
  -I"$ROOT/Sources/CMoonlightCommon/include" \
  -I"$ROOT/Sources/CMoonlightCommon/src" \
  -I"$ROOT/Sources/CMoonlightCommon/enet/include" \
  -I"$ROOT/Sources/CMoonlightCommon/nanors" \
  -I"$ROOT/Sources/CMoonlightCommon/nanors/deps" \
  -I"$ROOT/Sources/CMoonlightCommon/nanors/deps/obl" \
  $FFMPEG_CFLAGS $SDL_CFLAGS $OPUS_CFLAGS $(pkg-config --cflags libcrypto) \
  "$ROOT/linux/nodedeck_stream.c" \
  "${COMMON_SRCS[@]}" \
  "$ROOT"/Sources/CMoonlightCommon/enet/{callbacks,compress,host,list,packet,peer,protocol,unix}.c \
  "$ROOT"/Sources/CMoonlightCommon/nanors/rs.c \
  "$ROOT"/Sources/CMoonlightCommon/nanors/deps/obl/{oblas_common,oblas_lite}.c \
  "${SDL_LIBS[@]}" \
  "${OPUS_LIBS[@]}" \
  $(pkg-config --libs libcrypto) \
  "${FFMPEG_LIBS[@]}" \
  -Wl,-rpath,'/opt/nodedeck/lib:$ORIGIN/lib' \
  -lpthread -lm -ldl \
  -o "$STAGE/opt/nodedeck/nodedeck-stream"
strip --strip-unneeded "$STAGE/opt/nodedeck/nodedeck-stream" 2>/dev/null || true

bundle_so() {
  local soname="$1"
  local dest_dir="$2"
  if [[ -f "$dest_dir/$soname" ]]; then
    return 0
  fi
  local found
  found="$(ldconfig -p 2>/dev/null | awk -v lib="$soname" '$1 == lib {print $NF; exit}' || true)"
  if [[ -n "$found" && -f "$found" ]]; then
    cp -L "$found" "$dest_dir/$soname"
    chmod 0644 "$dest_dir/$soname"
  fi
}

# Bundle tiny VAAPI glue libs for nodedeck-stream so libva2/libva-drm2 aren't required externally
bundle_so "libva.so.2" "$STAGE/opt/nodedeck/lib"
bundle_so "libva-drm.so.2" "$STAGE/opt/nodedeck/lib"

# Build & bundle NodeDeck v4.0 unified Rust workspace binaries:
# nodedeck-engine, nodedeck-ctl, and nodedeck-mesh-daemon
export PATH="$HOME/.cargo/bin:$PATH"
if [[ ! -f "$ROOT/Cargo.toml" ]] || ! command -v cargo >/dev/null 2>&1; then
  echo "ERROR: cargo or workspace Cargo.toml missing; cannot build nodedeck-engine & nodedeck-mesh-daemon" >&2
  exit 1
fi

echo "=== [2/5] Building unified Rust v4.0 engine (nodedeck-engine, nodedeck-ctl, nodedeck-mesh-daemon) ==="
(cd "$ROOT" && cargo build --release -p nodedeck-engine -p nodedeck-mesh-daemon)

for bin_name in nodedeck-engine nodedeck-ctl; do
  if [[ ! -x "$ROOT/target/release/$bin_name" ]]; then
    echo "ERROR: expected $ROOT/target/release/$bin_name after cargo build" >&2
    exit 1
  fi
  install -m 0755 "$ROOT/target/release/$bin_name" "$STAGE/opt/nodedeck/$bin_name"
  strip --strip-unneeded "$STAGE/opt/nodedeck/$bin_name" 2>/dev/null || true
done

cat > "$STAGE/usr/local/bin/nodedeck-ctl" <<'EOF'
#!/usr/bin/env bash
exec /opt/nodedeck/nodedeck-ctl "$@"
EOF
chmod 0755 "$STAGE/usr/local/bin/nodedeck-ctl"

# Prefer static musl nodedeck-mesh-daemon when target is installed; otherwise use workspace release build
RUST_MESH_BIN=""
if rustup target list --installed 2>/dev/null | grep -qx "x86_64-unknown-linux-musl" && [[ "$ARCH" == "amd64" ]]; then
  if (cd "$ROOT" && cargo build --release --target x86_64-unknown-linux-musl -p nodedeck-mesh-daemon); then
    RUST_MESH_BIN="$ROOT/target/x86_64-unknown-linux-musl/release/nodedeck-mesh-daemon"
  fi
fi
if [[ -z "$RUST_MESH_BIN" ]]; then
  RUST_MESH_BIN="$ROOT/target/release/nodedeck-mesh-daemon"
fi
install -m 0755 "$RUST_MESH_BIN" "$STAGE/opt/nodedeck/nodedeck-mesh-daemon"
strip --strip-unneeded "$STAGE/opt/nodedeck/nodedeck-mesh-daemon" 2>/dev/null || true
cp "$STAGE/opt/nodedeck/nodedeck-mesh-daemon" "$OUT_DIR/nodedeck-mesh-daemon-linux-${ARCH}"

if [[ ! -x "$STAGE/opt/nodedeck/nodedeck-mesh-daemon" ]]; then
  echo "ERROR: nodedeck-mesh-daemon binary missing; cannot package mesh service" >&2
  exit 1
fi
MESH_EXEC="/opt/nodedeck/nodedeck-mesh-daemon"

# Build or stage Flutter Linux desktop UI bundle as primary v4.0 launcher (/opt/nodedeck/nodedeck-ui)
USING_FLUTTER=0
if [[ -n "$FLUTTER_BUNDLE_DIR" && -x "$FLUTTER_BUNDLE_DIR/nodedeck_flutter" ]]; then
  echo "=== [3/5] Staging pre-built Flutter Linux release bundle from $FLUTTER_BUNDLE_DIR ==="
  USING_FLUTTER=1
elif command -v flutter >/dev/null 2>&1 && [[ -f "$FLUTTER_APP_DIR/pubspec.yaml" ]]; then
  echo "=== [3/5] Building Flutter Linux release bundle ($FLUTTER_ARCH) ==="
  flutter config --enable-linux-desktop --no-analytics
  (cd "$FLUTTER_APP_DIR" && flutter pub get && flutter build linux --release --build-name="$VERSION")
  FLUTTER_BUNDLE_DIR="$FLUTTER_APP_DIR/build/linux/${FLUTTER_ARCH}/release/bundle"
  if [[ ! -x "$FLUTTER_BUNDLE_DIR/nodedeck_flutter" ]]; then
    echo "ERROR: Flutter build succeeded but $FLUTTER_BUNDLE_DIR/nodedeck_flutter not found" >&2
    exit 1
  fi
  USING_FLUTTER=1
elif [[ -x "$FLUTTER_APP_DIR/build/linux/${FLUTTER_ARCH}/release/bundle/nodedeck_flutter" ]]; then
  FLUTTER_BUNDLE_DIR="$FLUTTER_APP_DIR/build/linux/${FLUTTER_ARCH}/release/bundle"
  echo "=== [3/5] Staging existing Flutter Linux release bundle from $FLUTTER_BUNDLE_DIR ==="
  USING_FLUTTER=1
fi

if [[ "$USING_FLUTTER" == "1" ]]; then
  install -m 0755 "$FLUTTER_BUNDLE_DIR/nodedeck_flutter" "$STAGE/opt/nodedeck/nodedeck_flutter"
  if [[ -d "$FLUTTER_BUNDLE_DIR/lib" ]]; then
    cp -a "$FLUTTER_BUNDLE_DIR/lib/." "$STAGE/opt/nodedeck/lib/"
  fi
  if [[ -d "$FLUTTER_BUNDLE_DIR/data" ]]; then
    mkdir -p "$STAGE/opt/nodedeck/data"
    cp -a "$FLUTTER_BUNDLE_DIR/data/." "$STAGE/opt/nodedeck/data/"
  fi

  cat > "$STAGE/opt/nodedeck/nodedeck-ui" <<'EOF'
#!/usr/bin/env bash
export NODEDECK_ENGINE_BIN="${NODEDECK_ENGINE_BIN:-/opt/nodedeck/nodedeck-engine}"
exec /opt/nodedeck/nodedeck_flutter "$@"
EOF
  chmod 0755 "$STAGE/opt/nodedeck/nodedeck-ui"
else
  echo "ERROR: Flutter SDK or pre-built Linux bundle is required to package NodeDeck v4.0 .deb" >&2
  exit 1
fi

cat > "$STAGE/usr/lib/systemd/user/nodedeck-mesh.service" <<EOF
[Unit]
Description=NodeDeck User-Space Built-in EasyTier Mesh Daemon (Pure Rust, Zero-Sudo)
After=network-online.target

[Service]
Type=simple
ExecStart=${MESH_EXEC} --state-dir %h/.config/nodedeck daemon
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
EOF
if [[ -x "/usr/local/bin/easytier-core" ]]; then
  install -m 0755 "/usr/local/bin/easytier-core" "$STAGE/opt/nodedeck/easytier/easytier-core"
fi
if [[ -x "/usr/local/bin/easytier-cli" ]]; then
  install -m 0755 "/usr/local/bin/easytier-cli" "$STAGE/opt/nodedeck/easytier/easytier-cli"
fi
cat > "$STAGE/usr/local/bin/nodedeck-mesh" <<EOF
#!/usr/bin/env bash
exec ${MESH_EXEC} "\$@"
EOF
chmod 0755 "$STAGE/usr/local/bin/nodedeck-mesh"

if [[ -f "$ROOT/linux/nodedeck.png" ]]; then
  install -m 0644 "$ROOT/linux/nodedeck.png" "$STAGE/opt/nodedeck/nodedeck.png"
  install -m 0644 "$ROOT/linux/nodedeck.png" "$STAGE/usr/share/icons/hicolor/256x256/apps/nodedeck.png"
  install -m 0644 "$ROOT/linux/nodedeck.png" "$STAGE/usr/share/pixmaps/nodedeck.png"
fi

ensure_patchelf() {
  if command -v patchelf >/dev/null 2>&1; then
    command -v patchelf
    return 0
  fi
  local tools_dir="$ROOT/.build/host-tools"
  mkdir -p "$tools_dir"
  if [[ -x "$tools_dir/root/usr/bin/patchelf" ]]; then
    echo "$tools_dir/root/usr/bin/patchelf"
    return 0
  fi
  if command -v apt-get >/dev/null 2>&1 && command -v dpkg-deb >/dev/null 2>&1; then
    (cd "$tools_dir" && apt-get download patchelf >/dev/null 2>&1 && dpkg-deb -x patchelf_*.deb "$tools_dir/root") || true
    if [[ -x "$tools_dir/root/usr/bin/patchelf" ]]; then
      echo "$tools_dir/root/usr/bin/patchelf"
      return 0
    fi
  fi
  return 1
}

HOST_DEPENDS=""
BUNDLED_HOST=0
if [[ "$BUNDLE_HOST" == "1" ]]; then
  if [[ -x "$HOST_SRC_DIR/bin/nodedeck-host" ]]; then
    echo "=== [4/5] Bundling built-in nodedeck-host from $HOST_SRC_DIR ==="
    BUNDLED_HOST=1
    mkdir -p "$STAGE/opt/nodedeck/host/lib"
    cp -a "$HOST_SRC_DIR/." "$STAGE/opt/nodedeck/host/"
    chmod 0755 "$STAGE/opt/nodedeck/host/bin/nodedeck-host"

    # Bundle all non-default tiny runtime libs alongside nodedeck-host (~700 KB total)
    MINI_SONAME="$(readelf -d "$STAGE/opt/nodedeck/host/bin/nodedeck-host" 2>/dev/null \
      | grep -oE 'libminiupnpc\.so\.[0-9.]+' | head -n 1 || true)"
    [[ -n "$MINI_SONAME" ]] && bundle_so "$MINI_SONAME" "$STAGE/opt/nodedeck/host/lib"
    for extra_so in libopus.so.0 libnuma.so.1 libevdev.so.2 libva.so.2 libva-drm.so.2; do
      bundle_so "$extra_so" "$STAGE/opt/nodedeck/host/lib"
    done

    # Stamp absolute + relative RUNPATH so /opt/nodedeck/host/lib resolves even with cap_sys_admin+p (AT_SECURE=1)
    PATCHELF_BIN="$(ensure_patchelf || true)"
    if [[ -n "$PATCHELF_BIN" ]]; then
      "$PATCHELF_BIN" --set-rpath '/opt/nodedeck/host/lib:$ORIGIN/../lib' "$STAGE/opt/nodedeck/host/bin/nodedeck-host"
    else
      echo "ERROR: patchelf not found; cannot stamp RPATH on nodedeck-host" >&2
      exit 1
    fi

    # Only base libraries preinstalled on standard Ubuntu/Debian desktops
    HOST_DEPENDS=", libpulse0, libcurl4t64 | libcurl4, libcap2, libwayland-client0"

    cat > "$STAGE/opt/nodedeck/init-host-conf.sh" <<'EOF'
#!/usr/bin/env bash
set -e
CFG_DIR="$HOME/.config/nodedeck"
mkdir -p "$CFG_DIR"
if [[ ! -f "$CFG_DIR/apps.json" ]]; then
  printf '{\n  "env": {},\n  "apps": [{ "name": "Desktop", "image-path": "desktop.png" }]\n}\n' > "$CFG_DIR/apps.json"
fi
if [[ ! -f "$CFG_DIR/host.conf" ]] || grep -qE '= /bin/(ba|z|da)?sh/' "$CFG_DIR/host.conf"; then
  cat > "$CFG_DIR/host.conf" <<CONF
port = 47989
file_apps = $CFG_DIR/apps.json
file_state = $CFG_DIR/host_state.json
credentials_file = $CFG_DIR/credentials.json
pkey = $CFG_DIR/host.key
cert = $CFG_DIR/host.cert
CONF
fi
EOF
    chmod 0755 "$STAGE/opt/nodedeck/init-host-conf.sh"

    cat > "$STAGE/usr/lib/systemd/user/nodedeck-host.service" <<'EOF'
[Unit]
Description=NodeDeck Built-in Remote Desktop Host (Sunshine)
StartLimitIntervalSec=500
StartLimitBurst=5
After=graphical-session.target xdg-desktop-autostart.target xdg-desktop-portal.service pipewire-pulse.service

[Service]
Type=simple
PassEnvironment=DISPLAY WAYLAND_DISPLAY XAUTHORITY XDG_RUNTIME_DIR PULSE_SERVER
ExecStartPre=/opt/nodedeck/init-host-conf.sh
ExecStartPre=/bin/sleep 3
ExecStart=/opt/nodedeck/host/bin/nodedeck-host %h/.config/nodedeck/host.conf
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=graphical-session.target
EOF
  else
    echo "WARNING: BUNDLE_HOST=1 set, but $HOST_SRC_DIR/bin/nodedeck-host not found; building client-only .deb (existing host preserved on upgrade)."
  fi
fi

# Self-containment audit
echo "=== [5/5] Auditing dynamic library dependencies & v4.0 package layout ==="
if [[ "$STATIC_FFMPEG" == "1" ]]; then
  if readelf -d "$STAGE/opt/nodedeck/nodedeck-stream" | grep -qE 'libavcodec\.so|libavutil\.so|libswscale\.so'; then
    echo "ERROR: nodedeck-stream still dynamically links system FFmpeg!" >&2
    readelf -d "$STAGE/opt/nodedeck/nodedeck-stream" | grep NEEDED >&2
    exit 1
  fi
fi
if [[ "$STATIC_SDL2" == "1" ]]; then
  if readelf -d "$STAGE/opt/nodedeck/nodedeck-stream" | grep -qE 'libSDL2'; then
    echo "ERROR: nodedeck-stream still dynamically links libSDL2!" >&2
    readelf -d "$STAGE/opt/nodedeck/nodedeck-stream" | grep NEEDED >&2
    exit 1
  fi
fi
if [[ -x "$STAGE/opt/nodedeck/host/bin/nodedeck-host" ]]; then
  if ! readelf -d "$STAGE/opt/nodedeck/host/bin/nodedeck-host" | grep -q '/opt/nodedeck/host/lib'; then
    echo "ERROR: nodedeck-host is missing /opt/nodedeck/host/lib RPATH/RUNPATH!" >&2
    exit 1
  fi
  if ! ls "$STAGE/opt/nodedeck/host/lib/"libminiupnpc.so.* >/dev/null 2>&1; then
    echo "ERROR: bundled libminiupnpc.so.* missing from /opt/nodedeck/host/lib!" >&2
    exit 1
  fi
fi
if [[ "$USING_FLUTTER" == "1" ]]; then
  for req in \
    "$STAGE/opt/nodedeck/nodedeck_flutter" \
    "$STAGE/opt/nodedeck/nodedeck-ui" \
    "$STAGE/opt/nodedeck/lib/libflutter_linux_gtk.so" \
    "$STAGE/opt/nodedeck/lib/libapp.so" \
    "$STAGE/opt/nodedeck/data/icudtl.dat"; do
    if [[ ! -e "$req" ]]; then
      echo "ERROR: Flutter bundle missing required file: $req" >&2
      exit 1
    fi
  done
fi

cat > "$STAGE/usr/local/bin/nodedeck" <<'EOF'
#!/usr/bin/env bash
exec /opt/nodedeck/nodedeck-ui "$@"
EOF
chmod 0755 "$STAGE/usr/local/bin/nodedeck"

if [[ "$USING_FLUTTER" == "1" ]]; then
  # Must match APPLICATION_ID in flutter/apps/nodedeck_flutter/linux/CMakeLists.txt
  # and g_set_prgname(APPLICATION_ID) in my_application.cc so GNOME/KDE docks bind
  # running X11/Wayland windows to this single .desktop entry (no duplicate orange gear).
  DESKTOP_WM_CLASS="com.nodedeck.nodedeck_flutter"
else
  DESKTOP_WM_CLASS="nodedeck"
fi

cat > "$STAGE/usr/share/applications/nodedeck.desktop" <<EOF
[Desktop Entry]
Name=NodeDeck
Comment=All-in-One SSH Workstation Manager, Built-in Remote Desktop Client & Host
Exec=/opt/nodedeck/nodedeck-ui %u
Icon=nodedeck
Terminal=false
Type=Application
Categories=Network;System;Utility;
MimeType=x-scheme-handler/nodedeck;
StartupWMClass=${DESKTOP_WM_CLASS}
EOF

EXTRA_CLIENT_DEPENDS=""
if [[ "$STATIC_SDL2" != "1" ]]; then
  EXTRA_CLIENT_DEPENDS="${EXTRA_CLIENT_DEPENDS}, libsdl2-2.0-0"
fi
if [[ "$STATIC_FFMPEG" != "1" ]]; then
  EXTRA_CLIENT_DEPENDS="${EXTRA_CLIENT_DEPENDS}, libavcodec61 | libavcodec60 | libavcodec-extra60 | libavcodec59, libavutil59 | libavutil58 | libavutil57, libswscale8 | libswscale7 | libswscale6"
fi

if [[ "$USING_FLUTTER" == "1" ]]; then
  UI_DEPENDS="libgtk-3-0t64 | libgtk-3-0, libepoxy0, libfontconfig1, libgl1, libegl1, liblzma5"
else
  UI_DEPENDS="python3, python3-gi, gir1.2-gtk-3.0, gir1.2-webkit2-4.1 | gir1.2-webkit2-4.0"
fi

cat > "$STAGE/DEBIAN/control" <<EOF
Package: nodedeck
Version: ${VERSION}
Section: net
Priority: optional
Architecture: ${ARCH}
Maintainer: NodeDeck Contributors
Depends: ${UI_DEPENDS}, libssl3t64 | libssl3, libdrm2, libcap2-bin, libpulse0, openssh-client, openssl${EXTRA_CLIENT_DEPENDS}${HOST_DEPENDS}
Description: NodeDeck v4.0 All-in-One SSH Manager, Remote Desktop Client & Built-in Host
 Zero-cloud SSH workstation manager with Flutter desktop UI, unified Rust engine
 (nodedeck-engine + nodedeck-ctl), live CPU/GPU telemetry, port forwarding,
 self-contained hardware-accelerated Moonlight streaming client (static FFmpeg + SDL2 + Opus),
 built-in pure-Rust EasyTier mesh daemon, and optional Sunshine host (nodedeck-host).
EOF

# Preserve existing /opt/nodedeck/host (and host systemd unit) across client-only .deb upgrades.
# NEVER touches /etc/nodedeck or any user state under ~/.config/nodedeck.
cat > "$STAGE/DEBIAN/preinst" <<EOF
#!/usr/bin/env bash
set -e
BUNDLED_HOST="${BUNDLED_HOST}"
BACKUP_DIR="/var/lib/nodedeck-upgrade-host-backup"
if [ "\$1" = "upgrade" ] && [ "\$BUNDLED_HOST" = "0" ] && [ -x /opt/nodedeck/host/bin/nodedeck-host ]; then
  rm -rf "\$BACKUP_DIR"
  mkdir -p "\$BACKUP_DIR"
  cp -a /opt/nodedeck/host "\$BACKUP_DIR/host"
  [ -f /opt/nodedeck/init-host-conf.sh ] && cp -a /opt/nodedeck/init-host-conf.sh "\$BACKUP_DIR/init-host-conf.sh"
  [ -f /usr/lib/systemd/user/nodedeck-host.service ] && cp -a /usr/lib/systemd/user/nodedeck-host.service "\$BACKUP_DIR/nodedeck-host.service"
fi
EOF
chmod 0755 "$STAGE/DEBIAN/preinst"

cat > "$STAGE/DEBIAN/postinst" <<'EOF'
#!/usr/bin/env bash
set -e

# Restore previously installed /opt/nodedeck/host if this upgrade package did not bundle host binaries
BACKUP_DIR="/var/lib/nodedeck-upgrade-host-backup"
if [ -d "$BACKUP_DIR/host" ] && [ ! -x /opt/nodedeck/host/bin/nodedeck-host ]; then
  mkdir -p /opt/nodedeck /usr/lib/systemd/user
  cp -a "$BACKUP_DIR/host" /opt/nodedeck/host
  if [ -f "$BACKUP_DIR/init-host-conf.sh" ] && [ ! -f /opt/nodedeck/init-host-conf.sh ]; then
    cp -a "$BACKUP_DIR/init-host-conf.sh" /opt/nodedeck/init-host-conf.sh
  fi
  if [ -f "$BACKUP_DIR/nodedeck-host.service" ] && [ ! -f /usr/lib/systemd/user/nodedeck-host.service ]; then
    cp -a "$BACKUP_DIR/nodedeck-host.service" /usr/lib/systemd/user/nodedeck-host.service
  fi
fi
rm -rf "$BACKUP_DIR"

if command -v setcap >/dev/null 2>&1; then
  if [ -x /opt/nodedeck/host/bin/nodedeck-host ]; then
    setcap cap_sys_admin+p /opt/nodedeck/host/bin/nodedeck-host 2>/dev/null || true
  fi
  if [ -x /opt/nodedeck/easytier/easytier-core ]; then
    setcap cap_net_admin,cap_net_raw+ep /opt/nodedeck/easytier/easytier-core 2>/dev/null || true
  fi
fi
gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true
update-desktop-database /usr/share/applications 2>/dev/null || true

# Clean up obsolete pre-v4 legacy scripts, backups, and shadowing ~/.local shims
# (e.g. legacy nodedeck_linux.py / nodedeck-desktop) that otherwise spawn duplicate
# orange-gear dock icons or shadow /usr/local/bin/nodedeck in $PATH.
# NEVER touches /etc/nodedeck or any user config/certs under ~/.config/nodedeck.
pkill -f "nodedeck_linux\.py|nodedeck_linux_shell\.py" 2>/dev/null || true
rm -f /opt/nodedeck/nodedeck-desktop \
      /opt/nodedeck/nodedeck_linux_shell.py \
      /opt/nodedeck/nodedeck-mesh-daemon.bak.* \
      /usr/local/bin/nodedeck.bak.* 2>/dev/null || true

for uhome in /home/* /root; do
  [ -d "$uhome" ] || continue
  if [ -f "$uhome/.local/bin/nodedeck" ] && grep -qE "nodedeck_linux\.py|nodedeck_linux_shell\.py" "$uhome/.local/bin/nodedeck" 2>/dev/null; then
    rm -f "$uhome/.local/bin/nodedeck" 2>/dev/null || true
  fi
  rm -f "$uhome/.local/bin/nodedeck-desktop" \
        "$uhome/.local/bin/nodedeck-mesh-daemon" \
        "$uhome/.local/share/nodedeck/nodedeck_linux.py" \
        "$uhome/.local/share/nodedeck/nodedeck_mesh_agent.py" \
        "$uhome/.local/share/nodedeck/nodedeck-stream" \
        "$uhome/.local/share/nodedeck/nodedeck-mesh.service" 2>/dev/null || true
  rmdir "$uhome/.local/share/nodedeck" 2>/dev/null || true
  if [ -f "$uhome/.config/systemd/user/nodedeck-mesh.service" ] && grep -q "\.local/bin/nodedeck-mesh-daemon" "$uhome/.config/systemd/user/nodedeck-mesh.service" 2>/dev/null; then
    rm -f "$uhome/.config/systemd/user/nodedeck-mesh.service" \
          "$uhome/.config/systemd/user/default.target.wants/nodedeck-mesh.service" 2>/dev/null || true
  fi
  if [ -f "$uhome/.local/share/applications/nodedeck.desktop" ] && grep -qE "nodedeck_linux\.py|nodedeck_linux_shell\.py|StartupWMClass=nodedeck_flutter" "$uhome/.local/share/applications/nodedeck.desktop" 2>/dev/null; then
    rm -f "$uhome/.local/share/applications/nodedeck.desktop" 2>/dev/null || true
  fi
done

# Auto-reload & restart active system or user-space services on GUI/dpkg upgrade
# so users NEVER need to run terminal commands after installing a .deb update.
# Preserves /etc/nodedeck and all user state under ~/.config/nodedeck untouched.
if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload 2>/dev/null || true
  SYS_MESH_ACTIVE=0
  if systemctl is-active --quiet nodedeck-mesh.service 2>/dev/null; then
    SYS_MESH_ACTIVE=1
    systemctl restart nodedeck-mesh.service 2>/dev/null || true
  fi
  for uid_dir in /run/user/[0-9]*; do
    [ -d "$uid_dir" ] || continue
    uid="${uid_dir##*/}"
    uname="$(getent passwd "$uid" | cut -d: -f1)"
    uhome="$(getent passwd "$uid" | cut -d: -f6)"
    [ -n "$uname" ] && [ -n "$uhome" ] || continue
    bus="$uid_dir/bus"
    [ -S "$bus" ] || continue
    su -s /bin/bash "$uname" -c "
      export XDG_RUNTIME_DIR='$uid_dir' DBUS_SESSION_BUS_ADDRESS='unix:path=$bus'
      systemctl --user daemon-reload 2>/dev/null || true
      if [ '$SYS_MESH_ACTIVE' = '0' ]; then
        if [ -f '$uhome/.config/nodedeck/account.json' ]; then
          systemctl --user enable --now nodedeck-mesh.service 2>/dev/null || true
          systemctl --user restart nodedeck-mesh.service 2>/dev/null || true
        else
          systemctl --user try-restart nodedeck-mesh.service 2>/dev/null || true
        fi
      fi
      systemctl --user try-restart nodedeck-host.service 2>/dev/null || true
    " 2>/dev/null || true
  done
fi
EOF
chmod 0755 "$STAGE/DEBIAN/postinst"

dpkg-deb --root-owner-group -Zxz --build "$STAGE" "$DEB_PATH"
echo "Built self-contained NodeDeck v4.0 package: $DEB_PATH"
ls -lh "$DEB_PATH"
dpkg-deb -I "$DEB_PATH" | grep -E 'Package:|Version:|Architecture:|Depends:'

# Pre-release self-test gate
if [[ "${SKIP_E2E_TEST:-0}" != "1" ]]; then
  if [[ "$USING_FLUTTER" == "1" ]]; then
    echo "=== Running v4.0 .deb package smoke audit ==="
    AUDIT_TMP="$(mktemp -d /tmp/nodedeck-deb-v4-audit.XXXXXX)"
    trap 'rm -rf "$AUDIT_TMP"' EXIT
    dpkg-deb -x "$DEB_PATH" "$AUDIT_TMP"
    for rel in \
      opt/nodedeck/nodedeck-engine \
      opt/nodedeck/nodedeck-ctl \
      opt/nodedeck/nodedeck-mesh-daemon \
      opt/nodedeck/nodedeck-stream \
      opt/nodedeck/nodedeck-ui \
      opt/nodedeck/nodedeck_flutter \
      usr/local/bin/nodedeck \
      usr/local/bin/nodedeck-ctl \
      usr/local/bin/nodedeck-mesh \
      usr/lib/systemd/user/nodedeck-mesh.service \
      usr/share/applications/nodedeck.desktop; do
      [[ -e "$AUDIT_TMP/$rel" ]] || {
        echo "FAIL: Missing required v4.0 file in .deb: /$rel" >&2
        exit 1
      }
    done
    grep -q '^StartupWMClass=com\.nodedeck\.nodedeck_flutter$' "$AUDIT_TMP/usr/share/applications/nodedeck.desktop" || {
      echo "FAIL: nodedeck.desktop StartupWMClass does not match com.nodedeck.nodedeck_flutter!" >&2
      exit 1
    }
    if dpkg-deb -c "$DEB_PATH" | awk '{print $2}' | grep -qv '^root/root$'; then
      echo "FAIL: .deb contains non-root file ownership!" >&2
      dpkg-deb -c "$DEB_PATH" | head -n 10 >&2
      exit 1
    fi
    grep -q "MimeType=x-scheme-handler/nodedeck;" "$AUDIT_TMP/usr/share/applications/nodedeck.desktop" || {
      echo "FAIL: nodedeck.desktop missing x-scheme-handler/nodedeck MIME handler" >&2
      exit 1
    }
    "$AUDIT_TMP/opt/nodedeck/nodedeck-engine" --help >/dev/null
    "$AUDIT_TMP/opt/nodedeck/nodedeck-ctl" --help >/dev/null
    "$AUDIT_TMP/opt/nodedeck/nodedeck-mesh-daemon" --help >/dev/null
    echo "PASS: v4.0 .deb structure, MIME handler, and Rust binary smoke checks passed."
  fi
fi
