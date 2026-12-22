---
name: review-flow
description: |
    PR作成後に自律的に実行する必要があるフロースキルです。
    Trigger: review, pr created, pr open
argument-hint: [url]
model: opus
---

## Description
PR $1 について理解しPR authorの身になってペアプロセッションを開始します。
レビュワーにわかりやすいように解説をしてください。

## Setup
PR の base リポジトリ `~/ghq/github.com/{owner}/{repo}` に移動し、origin がそのリポジトリであることを確認します。
fork の PR も base の pull ref から取得します。head のリポジトリ名とブランチ名は書き込み先の確認に使います。

```sh
set -eu
pr=$(gh pr view "$1" --json number,headRepository,headRepositoryOwner,headRefName,headRefOid)
printf '%s\n' "$pr" | jq -e '[.headRepositoryOwner.login, .headRepository.name, .headRefName]'
number=$(printf '%s\n' "$pr" | jq -er '.number')
sha=$(printf '%s\n' "$pr" | jq -er '.headRefOid')
git fetch --no-tags origin "refs/pull/$number/head"
test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "$sha"
branch="review/pr-$number-$sha"
if ! git show-ref --verify --quiet "refs/heads/$branch"; then
  git branch --no-track "$branch" "$sha"
fi
test "$(git rev-parse "refs/heads/$branch")" = "$sha"
gh wt add "$branch"
```

取得中に head が変わった場合は PR 情報を取り直します。出力された worktree
（既に checkout 済みならそのパス）で HEAD が上記 SHA と一致し、未コミットの変更がないことを確認します。
以下の担当にも head の情報を渡し、push は本人の書き込み対象に限り、
更新前の SHA を再確認して元の head リポジトリの `HEAD:refs/heads/<headRefName>` に行います。
他人のブランチには push せず、修正案を報告します。

## Process
parallelに以下のsubagentsを実行します
- QA subagent を使用して実際のユースケースを想定した動作確認を行います。
- deslop subagent を使用して不要なコードを除去し、pushします
- fixci subagent を使用してCIの問題を修正し、pushします

## Output
以下の項目を報告し、ペアプロセッションを開始してください。
- codemap: コードの解説
- try: 動作確認手順、Shell+Expect
- session: コード理解を促進する幾つかの代理質問  
    - 〇〇のような入力があった場合、どのような挙動になりますか？
    - この処理のパフォーマンスが気になりますが、どの程度の負荷がかかりますか？
