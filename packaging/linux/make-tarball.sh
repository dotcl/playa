#!/usr/bin/env bash
# Assemble dist/playa-<version>-<arch>.tar.gz (Linux).
# After extracting, install.sh puts it under ~/.local/ following XDG conventions.
#
# Input (environment variables):
#   PUBLISH_DIR  output dir of the self-contained publish
#   RID          runtime identifier (linux-x64 / linux-arm64)
#
# Output: dist/playa-<version>-<arch>.tar.gz
#
# libvlc is NOT bundled: VideoLAN ships no usable Linux NuGet package, so playback
# uses whatever libvlc the distro provides. install.sh says so if it is missing.

set -euo pipefail
cd "$(dirname "$0")/../.."   # to the repo root

APP_NAME="playa"
VERSION="$(sed -n 's/.*:version[[:space:]]*"\([^"]*\)".*/\1/p' src/playa.asd | head -1)"
: "${VERSION:?could not read :version from src/playa.asd}"
PUBLISH_DIR="${PUBLISH_DIR:-dist/publish-linux-x64}"
RID="${RID:-linux-x64}"
DIST="dist"

case "$RID" in
  linux-x64)   ARCH="x86_64" ;;
  linux-arm64) ARCH="aarch64" ;;
  *) echo "Unknown RID: $RID" >&2; exit 1 ;;
esac

STAGE="$DIST/tarball-${ARCH}"
OUTPUT="$DIST/${APP_NAME}-${VERSION}-${ARCH}.tar.gz"

if [ ! -x "$PUBLISH_DIR/$APP_NAME" ]; then
  echo "!! apphost ($PUBLISH_DIR/$APP_NAME) not found. Run 'make publish SELF_CONTAINED=true' first." >&2
  exit 1
fi

echo "==> Building staging directory ($RID)"
rm -rf "$STAGE"
mkdir -p "$STAGE/bin"
cp -R "$PUBLISH_DIR/." "$STAGE/bin/"

# The icon is a committed PNG (packaging/linux/playa.png), not converted from the
# .ico at build time: that would put python3 + Pillow on every build host for a
# file that never changes.
echo "==> Icon"
cp packaging/linux/playa.png "$STAGE/$APP_NAME.png"

echo "==> .desktop file"
cat > "$STAGE/$APP_NAME.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=playa
Exec=playa %f
Icon=playa
Comment=Split-tiling video / music player
Categories=AudioVideo;Player;Video;
MimeType=video/mp4;video/x-matroska;video/webm;video/x-msvideo;video/quicktime;video/mpeg;video/x-flv;video/x-ms-wmv;audio/mpeg;audio/flac;audio/x-wav;audio/mp4;audio/aac;audio/ogg;audio/opus;
StartupNotify=true
EOF

echo "==> install.sh"
cat > "$STAGE/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
HERE="$(dirname "$(readlink -f "${0}")")"
APP="playa"
SHARE="$HOME/.local/share/$APP"
BIN_DIR="$HOME/.local/bin"
APPS_DIR="$HOME/.local/share/applications"
ICONS_DIR="$HOME/.local/share/icons/hicolor/256x256/apps"

mkdir -p "$SHARE" "$BIN_DIR" "$APPS_DIR" "$ICONS_DIR"
cp -R "$HERE/bin/." "$SHARE/"

# A launcher rather than a symlink to the apphost: without libvlc the runtime dies
# with "libvlc.so: cannot open shared object file", which tells a user nothing.
cat > "$BIN_DIR/$APP" <<'LAUNCHER'
#!/usr/bin/env bash
APP_DIR="$HOME/.local/share/playa"
if [ -z "${PLAYA_SKIP_LIBVLC_CHECK:-}" ] && ! "$(command -v ldconfig || echo /sbin/ldconfig)" -p 2>/dev/null | grep 'libvlc\.so' >/dev/null; then
  echo "playa: libvlc not found -- playback needs the system VLC." >&2
  echo "  sudo apt install vlc     (Debian/Ubuntu)" >&2
  echo "  sudo dnf install vlc     (Fedora)" >&2
  echo "  Set PLAYA_SKIP_LIBVLC_CHECK=1 if libvlc lives outside the ldconfig cache." >&2
  exit 1
fi
exec "$APP_DIR/playa" "$@"
LAUNCHER
chmod +x "$BIN_DIR/$APP"

# Exec as an absolute path: the desktop session's PATH need not include
# ~/.local/bin (Debian's lightdm session does not read ~/.profile).
sed "s|^Exec=$APP |Exec=$BIN_DIR/$APP |" "$HERE/$APP.desktop" > "$APPS_DIR/$APP.desktop"
cp "$HERE/$APP.png" "$ICONS_DIR/"
update-desktop-database "$APPS_DIR" 2>/dev/null || true

echo "Installed"
echo "  launcher : $BIN_DIR/$APP"
echo "  data   : $SHARE"
echo "  If ~/.local/bin is not in PATH, add it to your shell config."

# playback needs the system libvlc; say so now rather than at first launch.
if ! "$(command -v ldconfig || echo /sbin/ldconfig)" -p 2>/dev/null | grep 'libvlc\.so' >/dev/null; then
  echo
  echo "  NOTE: libvlc was not found. playa plays through the system VLC:"
  echo "        sudo apt install vlc     (Debian/Ubuntu)"
  echo "        sudo dnf install vlc     (Fedora)"
fi
EOF
chmod +x "$STAGE/install.sh"

echo "==> uninstall.sh"
cat > "$STAGE/uninstall.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
APP="playa"
rm -rf "$HOME/.local/share/$APP"
rm -f  "$HOME/.local/bin/$APP"
rm -f  "$HOME/.local/share/applications/$APP.desktop"
rm -f  "$HOME/.local/share/icons/hicolor/256x256/apps/$APP.png"
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
echo "Uninstalled"
EOF
chmod +x "$STAGE/uninstall.sh"

echo "==> Packaging tar.gz ($OUTPUT)"
DIRNAME="${APP_NAME}-${VERSION}-${ARCH}"
(cd "$DIST" && mv "tarball-${ARCH}" "$DIRNAME" && tar czf "${APP_NAME}-${VERSION}-${ARCH}.tar.gz" "$DIRNAME" && mv "$DIRNAME" "tarball-${ARCH}")

echo
echo "Done: $OUTPUT"
echo "Usage:"
echo "  tar xzf $OUTPUT"
echo "  cd ${APP_NAME}-${VERSION}-${ARCH}"
echo "  ./install.sh"
