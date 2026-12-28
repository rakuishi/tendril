# <img src=".github/icon.png" width="40" height="40" alt="" align="top"> Tendril

Worktree をリポジトリと同じように扱える、macOS 用のシンプルな Git クライアント。

## 機能

- Workspaces、ブランチ、コミット、差分の 4 ペインで見渡せる
- Worktree はリポジトリのすぐ下に並び、同じように操作できる
- ファイル、ハンク（変更のまとまり）、行の単位で Stage、Unstage、Discard できる
- Commit、Amend、Stash、Cherry-pick、Revert ができる。これらの操作は ⌘Z で取り消せる
- Fetch、Pull（Rebase）、Push、Force push ができる。Force push は、取り込んでいない変更を上書きしない
- 普段の操作はキーボードだけでできる
- 日本語と英語に対応

Mac に入っている `git` を呼び出すので、設定、フック、認証はそのまま使えます。

リポジトリは `~/Projects` から探します。場所は設定画面（⌘,）で変えられます。

## キーボード

| キー | 操作 |
|---|---|
| ↑ ↓ ← → | 行とペインの移動、フォルダの開閉 |
| ⌘1 | Workspaces へ移動 |
| ⌘2 | Branches へ移動 |
| ⌘3 | Commits へ移動（Changes を選んでいるときは、変更したファイルへ） |
| ⌘4 | Diff へ移動 |
| Return | 選んだ Branch に切り替える |
| Return / Space | 選んだファイルを Stage / Unstage |
| Space | Diff で選んだ行を Stage / Unstage |
| ⌘A | ファイルをすべて選ぶ |
| ⌘Return | Commit |
| ⌘Z / ⇧⌘Z | 取り消す / やり直す |
| ⌘R | 再読み込みと Fetch |

## 開発・ビルド

必要なもの：macOS 15 以降、Xcode 27.3 以降、Git 2.30 以降

```sh
make doctor   # 必要なものがそろっているか確認する
make run      # ビルドして開く
make install  # ビルドして /Applications に入れる
make test     # 自動テストを実行する
```
