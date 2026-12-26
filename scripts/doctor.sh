#!/bin/bash
# Tendril のビルドと実行に必要なものを確認する。何も変更しない。
# 必須のものが足りなければ終了コード 1。gh は任意なので、無くても失敗にしない
set -u
cd "$(dirname "$0")/.."

failed=0
ok()   { echo "✓ $1"; }
warn() { echo "! $1"; echo "    → $2"; }
ng()   { echo "✗ $1"; echo "    → $2"; failed=1; }

# version_of <文字列>：最初に出てくる 1.2 / 1.2.3 形式の番号を取り出す
version_of() { grep -oE '[0-9]+(\.[0-9]+)+' <<< "$1" | head -1; }
# at_least <今の番号> <必要な番号>
at_least() { [ -n "$1" ] && [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }

echo "必須"

macos=$(sw_vers -productVersion)
if at_least "$macos" 15.0; then ok "macOS $macos"
else ng "macOS $macos は古すぎます（15 以上が必要）" "macOS を更新してください"; fi

# コマンドラインツールだけではアプリをビルドできないので、Xcode 本体を確認する
if out=$(xcodebuild -version 2>/dev/null); then
  xcode=$(version_of "$out")
  if at_least "$xcode" 27.3; then ok "Xcode $xcode"
  else ng "Xcode ${xcode:-（不明）} は古すぎます（27.3 以上が必要）" "Xcode を更新してください"; fi
else
  ng "Xcode が使えません" "Xcode を入れて一度起動し、設定の Locations で Command Line Tools に選んでください"
fi

# git は PATH ではなく、Tendril が実際に使うもの（設定の「git の場所」。初期値は /usr/bin/git）を調べる
git=${TENDRIL_GIT:-$(defaults read com.rakuishi.Tendril gitPath 2>/dev/null || echo /usr/bin/git)}
if out=$("$git" --version 2>/dev/null); then
  version=$(version_of "$out")
  if at_least "$version" 2.30; then ok "git $version（$git）"
  else ng "git ${version:-（不明）} は古すぎます（2.30 以上が必要、$git）" "git を更新するか、Tendril の設定で別の git を指定してください"; fi
else
  ng "git が使えません（$git）" "xcode-select --install を実行するか、Tendril の設定で git の場所を直してください"
fi

echo
echo "任意（GitHub の作者アイコン、PR と CI の表示）"

# Tendril が gh を探す場所と同じ（GitHubAvatars.swift）
gh=
for path in ${TENDRIL_GH:-/opt/homebrew/bin/gh /usr/local/bin/gh}; do
  if [ -x "$path" ]; then gh=$path; break; fi
done
if [ -z "$gh" ]; then
  warn "gh が見つかりません" "使うなら brew install gh"
else
  ok "gh $(version_of "$("$gh" --version 2>/dev/null)")（$gh）"
  # 出力にはアカウント名などが含まれるので、結果だけを見る
  if "$gh" auth status --hostname github.com > /dev/null 2>&1; then ok "gh は GitHub にログイン済み"
  else warn "gh のログインを確認できません（未ログイン、期限切れ、または通信エラー）" "使うなら gh auth login"; fi
fi

echo
if [ "$failed" = 0 ]; then echo "必須のものはそろっています"
else echo "足りないものがあります（✗ の項目）" >&2; exit 1; fi
