# プロジェクト文脈: news-listen ios（単独リポとして takt の作業ルートにする）

user-wide 既定（`~/.takt/facets/knowledge/project-context.md`）を上書きする project-scope の facet。
このリポは製品リポ news-listen のサブモジュールだが、takt はこのリポだけを作業ルートにする
（1 ゴール = このリポ = 1 PR。2026-12-07 決定。経緯は agent-rig の ADR 0034 の改訂）。

## リモート
- origin URL: git@github.com:examinare000/news-listen-ios.git
  （コマンドへ渡す値。バッククォートや引用符は値に含めず、同じ行に書く。bootstrap は `^- origin URL:` の同一行だけを読む）

## git 追跡外の資産
`.takt/worktree-assets` に列挙した資産は、bootstrap が配備元の checkout から作業ツリーへ配る。
配備元は端末ごとに違うので、ここには書かず、takt を起動する環境変数 `TAKT_BOOTSTRAP_ASSET_SOURCE` で渡す。

## 読み取り用に配るリポ
- companion checkout: docs git@github.com:examinare000/news-listen-docs.git
  （bootstrap が作業ツリーの `docs/` に clone する。order・Spec・決定台帳はここから読む。値は同じ行に、装飾なしで書く）

`docs/` は読み取り用で、このリポの commit にも PR にも入らない（ローカル除外に入る）。

- 設計書（`docs/design/`）・計画表（`docs/plan/`）・決定台帳（`docs/decisions/`）を書き換えない。更新が要ると分かったら、
  書き換えずに報告（レポート）へ「docs へ反映してほしい内容」として書く。run の外で Main が docs の PR にする。
- `docs/trial-log/` への記録（record_trial_log の段）は `docs/trial-log/` へ書いてよい。ただし作業ツリーは run の後に片付けられるので、
  書いた記録の全文を run のレポートにも必ず残す。run の外で Main がレポートから docs の PR にする。

## 検証
- verify: none（iOS のビルドとテストは受入コマンドで別に検査する）
- 上の行は workflow の検証スクリプト（`verify.sh`）への宣言で、これが無いと検査対象 0 件は失敗になる。

## push と PR
- このリポだけを対象にする。親リポ news-listen と他のサブモジュールには push も PR も作らない
  （親のポインタを進める PR は、このリポの PR がマージされた後に Main が作る）。
- draft PR は作らない。マージは行わない。

## git 実行時の注意
- `git -c core.excludesFile=/dev/null ...` の形で実行する（この環境のグローバル excludes を作業ツリーへ持ち込まないため）。
