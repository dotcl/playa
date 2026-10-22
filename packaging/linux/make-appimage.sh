#!/usr/bin/env bash
# Assemble dist/playa-<version>-<arch>.AppImage (Linux).
# Normally invoked via `make appimage` (receives the published output via PUBLISH_DIR).
#
# Input (environment variables):
#   PUBLISH_DIR  output dir of the self-contained publish
#   RID          runtime identifier (linux-x64 / linux-arm64)
#
# Output: dist/playa-<version>-<arch>.AppImage
#
# The .NET runtime is bundled, libvlc is not: VideoLAN publishes no usable Linux
# NuGet package, so playback uses the distro's own VLC. AppRun checks for it and
# says what to install instead of dying inside LibVLCSharp's initializer.

set -euo pipefail
cd "$(dirname "$0")/../.."   # to the repo root

APP_NAME="playa"
VERSION="$(sed -n 's/.*:version[[:space:]]*"\([^"]*\)".*/\1/p' src/playa.asd | head -1)"
: "${VERSION:?could not read :version from src/playa.asd}"
PUBLISH_DIR="${PUBLISH_DIR:-dist/publish-linux-x64}"
RID="${RID:-linux-x64}"
DIST="dist"
APPDIR="$DIST/AppDir"

case "$RID" in
  linux-x64)   ARCH="x86_64" ;;
  linux-arm64) ARCH="aarch64" ;;
  *) echo "Unknown RID: $RID" >&2; exit 1 ;;
esac

OUTPUT="$DIST/${APP_NAME}-${VERSION}-${ARCH}.AppImage"

if [ ! -x "$PUBLISH_DIR/$APP_NAME" ]; then
  echo "!! apphost ($PUBLISH_DIR/$APP_NAME) not found. Run 'make publish SELF_CONTAINED=true' first." >&2
  exit 1
fi

# Cache appimagetool under dist/; download from GitHub if missing.
APPIMAGETOOL="$DIST/appimagetool-${ARCH}.AppImage"
if [ ! -x "$APPIMAGETOOL" ]; then
  echo "==> Fetching appimagetool"
  mkdir -p "$DIST"
  URL="https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-${ARCH}.AppImage"
  curl -fsSL -o "$APPIMAGETOOL" "$URL"
  chmod +x "$APPIMAGETOOL"
fi

echo "==> Building AppDir ($RID)"
rm -rf "$APPDIR"
mkdir -p "$APPDIR"
cp -R "$PUBLISH_DIR/." "$APPDIR/"

# Committed PNG rather than converting the .ico here: that would require python3 +
# Pillow on every build host for a file that never changes.
echo "==> Icon"
cp packaging/linux/playa.png "$APPDIR/$APP_NAME.png"

echo "==> .desktop file"
cat > "$APPDIR/$APP_NAME.desktop" <<EOF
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

echo "==> AppRun"
cat > "$APPDIR/AppRun" <<'EOF'
#!/usr/bin/env bash
HERE="$(dirname "$(readlink -f "${0}")")"
# Keep .NET's single-file extraction out of /tmp.
export DOTNET_BUNDLE_EXTRACT_BASE_DIR="${HOME}/.cache/playa"

# Playback needs the distro's libvlc. Without this check the failure surfaces as a
# TypeInitializationException from LibVLCSharp, which tells a user nothing.
if [ -z "${PLAYA_SKIP_LIBVLC_CHECK:-}" ] && ! "$(command -v ldconfig || echo /sbin/ldconfig)" -p 2>/dev/null | grep 'libvlc\.so' >/dev/null; then
  echo "playa: libvlc not found -- playback needs the system VLC." >&2
  echo "  sudo apt install vlc     (Debian/Ubuntu)" >&2
  echo "  sudo dnf install vlc     (Fedora)" >&2
  echo "  Set PLAYA_SKIP_LIBVLC_CHECK=1 if libvlc lives outside the ldconfig cache." >&2
  exit 1
fi

exec "$HERE/playa" "$@"
EOF
chmod +x "$APPDIR/AppRun"

echo "==> Packaging AppImage ($OUTPUT)"
# --appimage-extract-and-run avoids requiring FUSE on the build host.
ARCH="$ARCH" "$APPIMAGETOOL" --appimage-extract-and-run "$APPDIR" "$OUTPUT"

echo
echo "Done: $OUTPUT"
echo "Run:  ./$OUTPUT"
echo "      or ./$OUTPUT /path/to/movie.mp4"
