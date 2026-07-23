# playa — build / run / package
#   make build              デバッグビルド
#   make run                起動 (引数は ARGS で: make run ARGS=/path/to/movie.mp4)
#   make publish            publish (RID 自動判定。既定は self-contained=false)
#   make app                macOS: dist/playa.app を作る (ランタイム + libvlc 同梱で自己完結)
#   make appimage           Linux: dist/playa-<version>-<arch>.AppImage を作る
#   make tarball            Linux: dist/playa-<version>-<arch>.tar.gz を作る (install.sh 付き)
#   make win-installer      Windows: dist/playa-setup-<arch>.exe を作る (Inno Setup)
#   make clean              bin/ obj/ dist/ を消す
#
# fasl 化は DotCL.Runtime の build target が in-process で行う(外部 lisp 不要)。
# RID はホストから自動判定。明示するなら: make publish RID=osx-x64

CONFIG     ?= Debug
ARGS       ?=
UNAME_S    := $(shell uname -s)
UNAME_M    := $(shell uname -m)

ifeq ($(UNAME_S),Darwin)
  ifeq ($(UNAME_M),arm64)
    RID ?= osx-arm64
  else
    RID ?= osx-x64
  endif
else ifeq ($(UNAME_S),Linux)
  ifeq ($(UNAME_M),aarch64)
    RID ?= linux-arm64
  else
    RID ?= linux-x64
  endif
endif

PUBLISH_DIR := dist/publish-$(RID)

.PHONY: build run publish app appimage tarball win-installer clean

build:
	dotnet build -c $(CONFIG)

run:
	dotnet run -c $(CONFIG) -- $(ARGS)

# publish。SELF_CONTAINED=true で .NET ランタイムを同梱。
# 既定は framework-dependent (軽い)。`make app` は self-contained を使う:
# Finder ダブルクリック起動はシェル環境変数を引き継がず、framework-dependent だと
# (特に Homebrew 等の非標準パスの dotnet では) ランタイムを発見できず起動に失敗する。
SELF_CONTAINED ?= false
CONFIG_REL     ?= Release
publish:
	rm -rf $(PUBLISH_DIR)
	dotnet publish -c $(CONFIG_REL) -r $(RID) --self-contained $(SELF_CONTAINED) -o $(PUBLISH_DIR)

# macOS の .app バンドル。ランタイム同梱 (self-contained) で publish して make-app.sh に委譲。
# make-app.sh が libvlc + plugins を VLC.app から同梱して自己完結させる。
app:
ifneq ($(UNAME_S),Darwin)
	@echo "make app は macOS 専用です (現在: $(UNAME_S))。"
	@exit 1
endif
	$(MAKE) publish SELF_CONTAINED=true
	PUBLISH_DIR="$(PUBLISH_DIR)" RID="$(RID)" packaging/macos/make-app.sh

# Linux AppImage。ランタイム同梱で publish して make-appimage.sh に委譲。
# libvlc は同梱しない (Linux 版の NuGet が無い)。実行にはディストリの vlc が要る。
appimage:
ifneq ($(UNAME_S),Linux)
	@echo "make appimage は Linux 専用です (現在: $(UNAME_S))。macOS では make app を使ってください。"
	@exit 1
endif
	$(MAKE) publish SELF_CONTAINED=true
	PUBLISH_DIR="$(PUBLISH_DIR)" RID="$(RID)" packaging/linux/make-appimage.sh

# Linux tar.gz (XDG 準拠の install.sh / uninstall.sh 付き)。
tarball:
ifneq ($(UNAME_S),Linux)
	@echo "make tarball は Linux 専用です (現在: $(UNAME_S))。"
	@exit 1
endif
	$(MAKE) publish SELF_CONTAINED=true
	PUBLISH_DIR="$(PUBLISH_DIR)" RID="$(RID)" packaging/linux/make-tarball.sh

# Windows インストーラ (Inno Setup)。Windows 専用。
# self-contained publish -> packaging/windows/build.ps1 が ISCC を両 RID で回す。
# 特定アーキだけなら: make win-installer ARCH=arm64
win-installer:
	powershell -ExecutionPolicy Bypass -File packaging/windows/build.ps1 $(if $(ARCH),-Arch $(ARCH))

clean:
	rm -rf bin obj dist
