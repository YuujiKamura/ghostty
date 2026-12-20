# WinUI3 Contract-Check Usage

この仕組みの目的は、推測デバッグをやめて「契約が満たされているか」を一発判定すること。

## 1. 一発チェック

```powershell
pwsh -File .\scripts\winui3-contract-check.ps1 -Build
```

通常は Ghostty 単体でビルド、必須ファイル、COM の宣言と呼び出し、初期化順を検査する。
結果は `tmp/winui3-contract-report.md` に出力する。ビルド失敗時は検査前に終了するため、終了コードも確認する。

## 参照プロジェクトとの比較（任意）

```powershell
pwsh -File .\scripts\winui3-contract-check.ps1 -Build -RefRoot ..\winui3-reference
```

`-RefRoot` を指定したときだけ、ビルド済みの参照先に必須の winmd が揃っているか検査し、
`tmp/winui3-artifact-diff.md` を更新する。指定先や必須ファイルがなければ失敗する。
通常の検査では過去の差分レポートを更新しない。

## 2. ログからIIDを機械抽出

```powershell
pwsh -File .\scripts\winui3-extract-iids.ps1
```

出力:
- `tmp/winui3-iids.json`

## 2.5 Delegate IID 補助スクリプト（パス指定）

`winui3-sync-delegate-iids.ps1` / `winui3-delegate-iid-check.ps1` は、固定絶対パスなしで使える。

- `-RepoRoot`: 対象リポジトリルート（省略時はスクリプト位置から自動解決）
- `-ToolDir`: `winmd2zig` 実体ディレクトリ（`sync` と `inspect` で利用）
- `-ComPath`: 対象 `com.zig` のパス（`sync` で利用）

例:

```powershell
pwsh -File .\scripts\winui3-sync-delegate-iids.ps1 -Check `
  -RepoRoot C:\work\ghostty-win `
  -ToolDir C:\work\win-zig-bindgen `
  -ComPath C:\work\ghostty-win\src\apprt\winui3\com.zig
```

## 3. 契約の編集場所

- 契約定義: `contracts/winui-contract.json`
  - `required_artifact_filenames` と `artifact_paths`
  - `required_reference_filenames`
  - `source_must_contain`
  - `line_order_checks`

## 4. 運用ルール

- `OVERALL=FAIL` の間は個別パッチを入れない。
- 失敗項目を契約単位で潰す。
- 新しいチェックを追加したら、まず契約に反映してから修正する。
