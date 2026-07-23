#!/usr/bin/env bash
# dist/playa.app を組み立てる (macOS)。libvlc (arm64) + plugins を同梱して自己完結させる。
# 通常は `make app` 経由で呼ばれる (self-contained publish 済みの出力を PUBLISH_DIR で受け取る)。
#
# 入力 (環境変数):
#   PUBLISH_DIR  publish の出力ディレクトリ (apphost を含む)
#   RID          ランタイム識別子 (osx-arm64 / osx-x64)
#   VLC_LIB_DIR  同梱する libvlc.dylib のあるディレクトリ
#                (既定: /Applications/VLC.app/Contents/MacOS/lib)
#   VLC_PLUGIN_DIR 同梱する plugins ディレクトリ (既定: VLC.app の plugins)
#
# 補足: macOS の Homebrew には libvlc formula が無く、VLC は cask (VLC.app) でのみ入る。
#       よって同梱元は VLC.app が既定。`brew install --cask vlc` で入れられる。
#
# 出力: dist/playa.app  (.NET ランタイム同梱・libvlc 同梱。ダブルクリックで起動可)

set -euo pipefail
cd "$(dirname "$0")/../.."   # リポジトリルートへ

APP_NAME="playa"
BUNDLE_ID="com.snmsts.playa"
# Single source of truth = src/playa.asd :version.
VERSION="$(sed -n 's/.*:version[[:space:]]*"\([^"]*\)".*/\1/p' src/playa.asd | head -1)"
: "${VERSION:?could not read :version from src/playa.asd}"
DIST="dist"
APP="$DIST/$APP_NAME.app"
CONTENTS="$APP/Contents"
PUBLISH_DIR="${PUBLISH_DIR:-$DIST/publish-osx-arm64}"
RID="${RID:-osx-arm64}"

# libvlc 同梱元 (VLC.app が既定。Homebrew には libvlc formula が無い)。
VLC_APP="/Applications/VLC.app/Contents/MacOS"
VLC_LIB_DIR="${VLC_LIB_DIR:-$VLC_APP/lib}"
VLC_PLUGIN_DIR="${VLC_PLUGIN_DIR:-$VLC_APP/plugins}"
if [ ! -f "$VLC_LIB_DIR/libvlc.dylib" ]; then
  echo "!! libvlc.dylib が $VLC_LIB_DIR に無い。VLC.app を入れる (brew install --cask vlc) か VLC_LIB_DIR を指定。" >&2
  exit 1
fi
if [ ! -d "$VLC_PLUGIN_DIR" ]; then
  echo "!! plugins ディレクトリが $VLC_PLUGIN_DIR に無い。VLC_PLUGIN_DIR を指定。" >&2
  exit 1
fi

if [ ! -x "$PUBLISH_DIR/$APP_NAME" ]; then
  echo "!! apphost ($PUBLISH_DIR/$APP_NAME) が見つからない。先に 'make publish' を実行。" >&2
  exit 1
fi

echo "==> .app ツリーを構築 ($RID)"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
# publish 出力 (apphost / dll / dotcl-fasl 等) を MacOS/ に置く。
# 実行ファイルからの相対 (AppContext.BaseDirectory) で dotcl-fasl/ 等を引くため同一階層に入れる。
cp -R "$PUBLISH_DIR/." "$CONTENTS/MacOS/"
# dotcl の contrib ソースに紛れるビルド中間物 (bin/ obj/) を除去 (codesign のネスト誤認防止)。
find "$CONTENTS/MacOS/contrib" -type d \( -name bin -o -name obj \) -prune -exec rm -rf {} + 2>/dev/null || true

echo "==> libvlc を同梱 ($VLC_LIB_DIR)"
# %macos-libvlc-dir は <BaseDirectory>/lib を最優先で探すので、そこに置く。
LIBDST="$CONTENTS/MacOS/lib"
mkdir -p "$LIBDST"
# libvlc.dylib / libvlccore.dylib はシンボリックリンクのことがあるので実体を辿ってコピー。
cp -L "$VLC_LIB_DIR/libvlc.dylib"     "$LIBDST/libvlc.dylib"
cp -L "$VLC_LIB_DIR/libvlccore.dylib" "$LIBDST/libvlccore.dylib"
# %macos-vlc-plugin-dir は <lib>/vlc/plugins を最優先で探す。
PLUGDST="$LIBDST/vlc/plugins"
mkdir -p "$PLUGDST"
cp -R "$VLC_PLUGIN_DIR/." "$PLUGDST/"
# 同梱した libvlc のバージョンを記録 (トレーサビリティ)。VLC.app なら Info.plist から、
# 無ければ libvlccore の中の埋め込み文字列から拾う。取れなければ unknown。
VLC_APP_PLIST="$(cd "$VLC_LIB_DIR/../.." 2>/dev/null && pwd)/Info.plist"
VLC_VERSION="$( { [ -f "$VLC_APP_PLIST" ] && /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$VLC_APP_PLIST"; } 2>/dev/null || true)"
[ -z "$VLC_VERSION" ] && VLC_VERSION="$(strings "$LIBDST/libvlccore.dylib" 2>/dev/null | grep -Eo '^3\.[0-9]+\.[0-9]+ [A-Za-z]+' | head -1 || true)"
[ -z "$VLC_VERSION" ] && VLC_VERSION="unknown"
# バンドルに刻む (実行時の About は libvlc から直接読むが、これはビルド時の記録用)。
printf '%s\n' "$VLC_VERSION" > "$LIBDST/VLC_VERSION.txt"
echo "    libvlc  : $(lipo -archs "$LIBDST/libvlc.dylib" 2>/dev/null || echo '?')  (v$VLC_VERSION)"

# 同梱した libvlc が RID と一致するか検証する。VLC.app は実行ホストのアーキで入るので、
# arm64 のマシンで RID=osx-x64 をクロス publish すると arm64 の libvlc を x64 の .app に
# 詰めることになり、配布して起動されるまで誰も気付かない。ここで落とす。
case "$RID" in
  osx-arm64) WANT_ARCH="arm64" ;;
  osx-x64)   WANT_ARCH="x86_64" ;;
  *) echo "!! 未知の RID: $RID" >&2; exit 1 ;;
esac
if ! lipo -archs "$LIBDST/libvlc.dylib" 2>/dev/null | tr ' ' '\n' | grep -qx "$WANT_ARCH"; then
  echo "!! 同梱した libvlc に $WANT_ARCH が無い ($RID 向けのビルドなのに)。" >&2
  echo "   VLC.app のアーキが目的と違う。$WANT_ARCH の VLC を用意し VLC_LIB_DIR / VLC_PLUGIN_DIR で指定する。" >&2
  exit 1
fi
echo "    plugins : $(find "$PLUGDST" -name '*.dylib' | wc -l | tr -d ' ') dylibs"

echo "==> アイコン (playa.ico -> AppIcon.icns)"
ICONSET="$DIST/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
sips -s format png playa.ico --out "$DIST/icon-src.png" >/dev/null
for sz in 16 32 64 128 256 512; do
  sips -z "$sz" "$sz"   "$DIST/icon-src.png" --out "$ICONSET/icon_${sz}x${sz}.png"    >/dev/null
  dbl=$((sz*2))
  sips -z "$dbl" "$dbl" "$DIST/icon-src.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/AppIcon.icns"
rm -rf "$ICONSET" "$DIST/icon-src.png"

echo "==> Info.plist"
sed -e "s/@APP_NAME@/$APP_NAME/g" \
    -e "s/@BUNDLE_ID@/$BUNDLE_ID/g" \
    -e "s/@VERSION@/$VERSION/g" \
    packaging/macos/Info.plist.in > "$CONTENTS/Info.plist"

# ad-hoc 署名: MacOS/ にファイルを足した後はバンドル署名を付け直さないと Finder/Gatekeeper が
# 起動を拒否する。バンドル全体を ad-hoc 署名する (contrib の bin/obj は上で除去済み)。
echo "==> ad-hoc 署名 (バンドル全体)"
codesign --remove-signature "$CONTENTS/MacOS/$APP_NAME" 2>/dev/null || true
codesign --force --deep --sign - "$APP"
codesign --verify --verbose "$APP" 2>&1 | tail -2 || true

echo
echo "完成: $APP"
echo "起動:  open $APP    (または Finder でダブルクリック)"
echo "注意:  他マシンへコピーした場合は quarantine 解除が要ることがある:"
echo "         xattr -dr com.apple.quarantine $APP"
