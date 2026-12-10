# ヒット＆ブロー / Bulls and Cows

相手の秘密の数字を、数字と位置が合う「ヒット」と数字だけが合う「ブロー」を手掛かりに推理する対戦ゲームです。ルーム対戦・ランダム対戦・観戦・ランキングを備えています。[ゲームを開く](https://built-by-nori.github.io/hit-and-blow-source/)

## フロントエンドの確認

`package.json` の `engines` で指定されたNode.jsとnpmを使用します。

```sh
npm ci
node tests/verify-public.mjs source
npm run verify
node tests/verify-public.mjs artifact
npm run preview
```

プレビューは `http://localhost:4173/hit-and-blow-source/#/` で開けます。オンライン機能に接続する場合は、専用の検証環境の公開用 `VITE_SUPABASE_URL`、`VITE_SUPABASE_PUBLISHABLE_KEY`、必要に応じて `VITE_TURNSTILE_SITE_KEY` を設定します。

`SOURCE_COMMIT` は公開ソースの同期元コミットを示します。同期されたコミットのPublic CIは依存関係・ソース・単体テスト・ビルド成果物を検証します。本番配備は所有者が別の手動ワークフローで実行します。
