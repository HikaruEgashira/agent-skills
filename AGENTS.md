# AGENTS.md

## 品質検査と記録

CI はシェルスクリプトを検査しない。シェルスクリプトや `agentops/scripts/tests/` を変更したら、次を実行する。

```bash
bash scripts/local-quality.sh
```

このスクリプトは追跡中の `*.sh` すべてに対して `bash -n` と `shellcheck -S warning` を実行し、続けて `agentops/scripts/tests/dream-worker-test.sh` を実行する。

`.github/local-runs/quality` の記録を再生成するときは、他の変更をすべて stage してから最後に次を実行する。

```bash
bash scripts/local-quality.sh record
```

記録は `quality-v1 <tree>` の形式であり、`<tree>` は記録ファイル自身を除いた staged tree の hash である。スクリプトは記録を書き換えて stage する。記録後にソースを変更した場合は再度実行する。
