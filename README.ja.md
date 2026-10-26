# playa

*[English](README.md) / 日本語*

**[dotcl](https://github.com/dotcl/dotcl)（.NET 上の Common Lisp）+ [Avalonia](https://avaloniaui.net/) + [LibVLCSharp](https://code.videolan.org/videolan/LibVLCSharp) で書かれた、画面分割型の動画 / 音楽プレイヤー。**

Emacs のようにウィンドウを分割し、各ペインに別々の動画を置いて同時に再生する。ペインはそれぞれ独立したプレイリスト・音量・再生位置を持つ。

![4本の動画を 2x2 分割で同時再生](docs/screenshots/split.png)

<p align="center">
<img src="docs/screenshots/playlist.png" width="59%" alt="プレイリストパネル（キューと各トラックの長さ）">
<img src="docs/screenshots/keys.png" width="38%" alt="設定ウィンドウのキー割り当て">
</p>

<sub>スクリーンショット: <a href="https://studio.blender.org/films/">Blender Foundation のオープンムービー</a> — <em>Big Buck Bunny</em> / <em>Sintel</em> / <em>Tears of Steel</em> / <em>Caminandes 3: Llamigos</em>、(CC) Blender Foundation, CC-BY 3.0。</sub>

UI もアプリケーションロジックもほぼすべて Common Lisp で書かれている（`src/` 以下、機能ごとに分割）。C# 側が担当するのは起動処理と、ネイティブコールバックが必要なプラットフォーム固有部分だけ。同じコードが Windows / macOS / Linux で GUI として動く。

> このプロジェクトは **dotcl で実用的な GUI アプリをどこまで書けるか** の技術デモも兼ねている。「Common Lisp から Avalonia の `Window` を組み立て、ネイティブのメディアエンジンを駆動し、プラットフォーム依存部分を切り離して扱う」実例として読める。

## 特徴

- **プレイヤーの Emacs 風タイル分割。** ウィンドウは分割ツリー（`src/tree.lisp`）。`s` / `S` で選択ペインを左右 / 上下に分割、`x` で閉じ、`Tab` でペイン間を移動、`Shift+HJKL` でペインの位置を入れ替える。各リーフが独立したプレイリストを持つ完全なプレイヤー。
- **GUI が Common Lisp で書かれている** — `Avalonia.Application` のサブクラスすら `dotnet:define-class` で Lisp から生成している（`Playa.App`）。`Window` / `Grid` / `VideoView` の組み立て、イベント接続、Dispatcher へのポストまですべて Lisp 側。
- **C# は起動とプラットフォームシムのみ。** `Program.cs` はアセンブリを先読みし、事前コンパイル済み Lisp をマニフェストから読み込んで `RUN-PLAYA` を呼ぶだけ。C# に残っているのは OS に関数ポインタを渡す必要があるコード — Windows の低レベルマウスフックと DWM サムネイル、X11 の XI2 / XDND、macOS の `NSEvent` / `NSView` — で、これは libvlc のビデオ面が Avalonia に届くはずの入力を吸ってしまうため。
- **Lisp はビルド時に AOT コンパイルされる。** `DotCL.Runtime` の project-core ビルド（`<DotclProjectAsd>`）が ASDF システム（`src/playa.asd`）をビルド時にインプロセスで fasl 化し、依存 fasl とマニフェストを出力に置く。実行時にコンパイルは走らず、ソースも同梱されない。
- **メタデータはパスではなく内容に付く。** シーンのブックマークは内容 ID（サイズ + 先頭/末尾ハッシュ、OpenSubtitles 方式）をキーにしているので、ファイル名を変えても移動してもマークが残る（`src/meta.lisp`）。

## 機能

- 任意の数のペインによるタイル分割、それぞれ独立に再生。分割の形は次回起動時に復元される
- ペインごとのプレイリスト — ドラッグで並べ替え、リピート / シャッフル、カーソルでジャンプ、曲長はバックグラウンドで取得
- シーンブックマーク: 一点または A→B 区間をマークして行き来できる。内容 ID 単位で保存されるのでリネーム・移動しても残る
- A-B リピート、ペインごとの音量・ミュート、全ペイン一括の一時停止 / ミュート
- vi 風の数値プレフィックス — `3230g` で 32:30 へシーク、`30h` で 30 秒戻し、`5e` でシーン #5 へ
- 最近使ったファイルのパネルとメニュー（全ペイン共有）
- 操作していないとコントロール（トランスポート・選択枠・カーソル）が自動的に隠れ、入力で戻る
- ファイル / フォルダのドラッグ & ドロップ (フォルダは直下のメディアファイルをプレイリストに入れる)。特定のペインに落とすとそのペインで開く。プレイリストの行を別のペインに落とすとそのペインにコピーされる
- 設定ウィンドウでキー割り当てを変更可能（`keymap.lisp` に保存）
- Windows: シングルインスタンス（ファイルを開くと既存ウィンドウを再利用）、管理者権限不要のユーザー単位ファイル関連付け、DWM の iconic bitmap によるボケない Alt+Tab / タスクバーサムネイル
- macOS: ネイティブメニューバー、Finder の「このアプリケーションで開く」/ Dock へのドロップ、libvlc 同梱の自己完結 `.app`

## ビルドと実行

必要なもの: **.NET 10 SDK** と、各プラットフォームの libvlc。

| OS | libvlc |
|---|---|
| Windows | 自動的に同梱される（`VideoLAN.LibVLC.Windows`） |
| macOS | 実行時にバンドル内 / Homebrew（`brew install vlc`）/ インストール済み VLC.app から取得。arm64 で使える NuGet パッケージが存在しないため |
| Linux | システムのもの（`apt install vlc libvlc-dev` など） |

```sh
make build                          # または: dotnet build
make run                            # または: dotnet run
make run ARGS=/path/to/movie.mp4    # 起動時にファイルを開く
```

## キーバインド（既定）

| キー | 動作 |
|---|---|
| `Space` / `Shift+Space` | 選択ペインの再生 / 一時停止 — または全ペイン一括 |
| `H` `L` | 後方 / 前方シーク（既定 10 秒、`[数値]` で秒数指定） |
| `K` `J` | 音量 上 / 下（`[数値]` でその値に） |
| `N` / `P` | 次 / 前のトラック |
| `M` / `Shift+M` | ペインのミュート / 全体のミュート |
| `C` | ペインのコンプレッサー：小さい声を持ち上げ、大きい音を抑えて音量をならす（Windows） |
| `Shift+C` | ペインの雑音フィルタ：OFF → 低音カット（120Hz 以下）→ RNNoise（元の音を 25% 混ぜる）（Windows） |
| `[数値]g` | 時刻へジャンプ — `3230g` で 32:30 |
| `R` | A-B リピート |
| `Z` | ペインのプレイリストのシャッフル オン / オフ |
| `B` / `Shift+B` | ここにシーンをマーク / 区間をマーク（開始 → 終了） |
| `E` / `Shift+E` / `Control+B` | 次のシーン（`[数値]e` でシーン #n）/ 前 / 最寄りを削除 |
| `F` | 全画面 |
| `O` / `Shift+O` | プレイリストパネル / 最近使ったファイルのパネル |
| `Return` / `Delete` | リスト内: 選択を再生 / 削除 |
| `Tab` / `Shift+Tab` | 次 / 前のペイン |
| `S` / `Shift+S` / `X` | 左右分割 / 上下分割（`[count]s` で n 分割、最大 8）/ ペインを閉じる |
| `Shift+HJKL` | 選択ペインを隣と入れ替え（リスト内では行を移動） |
| `Control+O` / `Control+Shift+O` | ファイルを開く / フォルダを開く |
| `Q` | 終了 |

キーは設定ウィンドウで変更できる。一覧は ヘルプ → Key list にもある。

## 構成

Lisp 側（`src/`、ロード順。先のファイルの定義が後のファイルから見える）:

| | |
|---|---|
| `package.lisp` | パッケージ定義 |
| `util.lisp` | グローバル、ログ、設定ディレクトリとアトミックな S 式 I/O |
| `dnd.lisp` | ドラッグ & ドロップ |
| `pane.lisp` | ペイン: VideoView + MediaPlayer、専用トランスポート、右クリックメニュー、生成 |
| `playlist.lisp` | 共有プレイリストパネル、リピート / シャッフル / 並べ替え |
| `recent-panel.lisp` | 共有 Recent Files パネル |
| `meta.lisp` | 内容 ID 単位のメタデータとシーンブックマーク |
| `tree.lisp` | 分割ツリーと再配置 |
| `transport.lisp` | 選択ペイン用の下部トランスポートバー |
| `dialog.lisp` | ネイティブのファイル / フォルダピッカー |
| `command.lisp` | コマンドテーブル、キーマップ、全入力経路のキーディスパッチ |
| `config-io.lisp` | 永続化（Recent Files / 設定 / セッションの分割形状） |
| `assoc.lisp` | Windows のファイル関連付け（HKCU） |
| `about.lisp` | About / Key list ダイアログ |
| `settings-ui.lisp` | 設定ウィンドウ |
| `menu.lisp` | メニューバーと macOS のアプリケーションメニュー |
| `app.lisp` | `Avalonia.Application` サブクラス、メインウィンドウ、`run-playa` |

C# 側は起動処理と、ネイティブコールバックが必要なシムのみ: `Program.cs`（起動）、
`NativeVideoInput*.cs`（ビデオ面上の入力 — Windows フック / X11 XI2 / macOS NSEvent）、
`WindowThumbnail.cs`（DWM の Alt+Tab サムネイル）、`Mixer.cs`（ペインごとの音量）、
`FileId.cs`（内容 ID）、`SingleInstance.cs`。

設定はユーザーごとに一箇所にまとまっている — Windows は `%APPDATA%\playa\`、
Linux は `~/.config/playa/`、macOS は `~/Library/Application Support/playa/` —
中身は `prefs.lisp` / `keymap.lisp` / `session.lisp` / `recent.lisp` と `meta/`。
すべて可読な S 式で、書き込みはアトミック、読み込みは `*read-eval*` を無効にして行う。

## 依存

- [dotcl](https://github.com/dotcl/dotcl)（`DotCL.Runtime`）— .NET 上の Common Lisp
- [Avalonia](https://avaloniaui.net/) — クロスプラットフォーム UI
- [LibVLCSharp](https://code.videolan.org/videolan/LibVLCSharp) + libvlc — 再生
- [NAudio](https://github.com/naudio/NAudio) — ペインごとの音量ミキシング（Windows のみ）

## Linux (AppImage / tar.gz)

```sh
make appimage       # -> dist/playa-<version>-<arch>.AppImage
make tarball        # -> dist/playa-<version>-<arch>.tar.gz (install.sh 付き)
```

どちらも self-contained で publish するので .NET ランタイムは同梱される。**libvlc は同梱
されない** — Linux で使える NuGet パッケージが存在しないため、再生はディストリの VLC を使う
(`apt install vlc`)。両方のランチャが起動時に libvlc の有無を確認し、無ければ入れるべき
パッケージ名を出す。これが無いと `libvlc.so: cannot open shared object file` という
何も分からないエラーになる。libvlc が ldconfig のキャッシュ外にある場合は
`PLAYA_SKIP_LIBVLC_CHECK=1` で回避できる。

tarball の `install.sh` は `~/.local/` 以下（バイナリ・`.desktop`・アイコン）に root 権限
なしでインストールする。`uninstall.sh` はそれらだけを消す。

## Windows インストーラ

```sh
make win-installer                  # x64 と arm64 の両方
make win-installer ARCH=arm64       # 片方だけ
```

Inno Setup 6 が必要: `winget install --id JRSoftware.InnoSetup`。
`dist/playa-setup-<arch>.exe` ができる。`%LOCALAPPDATA%\Programs\playa` へのユーザー単位
インストールなので**管理者権限は不要**。.NET ランタイムは同梱される。ファイル関連付けは
インストーラでは触らない — 設定 → File association から登録する（HKCU のみ書き換え）。

インストーラには**そのアーキテクチャの libvlc だけ**が入る。NuGet パッケージは x86 / x64 /
arm64 を並べて持っている（合計 280MB ほど）ので、そのままでは何の得もなくダウンロードが
3倍になる。

## macOS の .app バンドル

リリースに含まれるのは Windows と Linux のビルドのみ。macOS ではソースからビルドしてほしい。
バンドルにはターゲットと同じアーキテクチャの VLC.app が要るが、リリース用ランナーでは両方を
用意できず、動作未確認のバンドルを配るのは避けたいため。実機で確認できるようになった時点で
macOS 版のリリースを追加する。

```sh
make app        # -> dist/playa.app
```

self-contained で publish し（.NET ランタイムを同梱するので Finder からの起動が
シェルの環境変数に依存しない）、インストール済み VLC.app から libvlc とプラグインを
バンドルする。

## ライセンス

MIT — [LICENSE](LICENSE) を参照。
