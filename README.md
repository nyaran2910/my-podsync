# YouTube to Podcast with PodSync, Cloud Run Jobs, and Cloudflare R2

このディレクトリは、YouTube チャンネルを PodSync で音声 Podcast RSS に変換し、Cloud Run Jobs で定期実行し、Cloudflare R2 の公開バケットから RSS と音声ファイルを配信する構成です。

## 構成

- Cloud Run Jobs: PodSync を `--headless` で起動し、1 回分の更新処理だけ実行して終了します。
- Cloud Scheduler: Cloud Run Job を cron で定期実行します。
- Cloudflare R2: PodSync の S3 互換ストレージとして使います。RSS XML と音声ファイルは R2 に保存されます。
- GCP Secret Manager: YouTube API key と R2 S3 credentials を Cloud Run Job に安全に渡します。

PodSync は S3 互換ストレージをサポートしているため、R2 には直接アップロードできます。Cloud Run Jobs は永続ディスクを持たないので、ファイル名は `{{id}}` に固定して、前回生成済みの音声ファイルを R2 の `HEAD` で再利用できるようにしています。

## 必要なもの

- Google Cloud project
- `gcloud` CLI にログイン済みの状態
- Cloudflare account ID
- Cloudflare API token: R2 bucket 作成、R2 public/custom domain 設定ができるもの
- Cloudflare R2 S3 credentials: Access Key ID / Secret Access Key
- YouTube Data API key
- `jq`, `curl`

このマシンでは現時点で `gcloud` / `docker` / `wrangler` は見つかっていません。`scripts/deploy.sh` はローカル Docker ではなく Cloud Build でイメージをビルドするので、ローカルに Docker は不要です。

## 設定

```bash
cd ~/Workspace/myapp/podsync
cp .env.example .env
```

`.env` を編集します。最低限必要なのは次です。

```bash
PROJECT_ID="your-gcp-project-id"
BILLING_ACCOUNT_ID="your-open-billing-account-id"
PODSYNC_FEED_ID="youtube"
PODSYNC_FEED_URL="https://www.youtube.com/channel/CHANNEL_ID"
YOUTUBE_API_KEY="..."

CLOUDFLARE_ACCOUNT_ID="..."
CLOUDFLARE_API_TOKEN="..."
R2_BUCKET_NAME="podsync-youtube"
R2_ACCESS_KEY_ID="..."
R2_SECRET_ACCESS_KEY="..."
```

本番では `R2_CUSTOM_DOMAIN` と `CLOUDFLARE_ZONE_ID` を設定してください。カスタムドメインなしで試す場合だけ、`R2_ENABLE_MANAGED_DOMAIN="true"` にすると Cloudflare の `r2.dev` 公開 URL を使います。

`YOUTUBE_API_KEY` が空の場合、`scripts/deploy.sh` は `PROJECT_ID` の中に `PodSync YouTube Data API` という API key を作成または再利用し、YouTube Data API v3 のみに制限して Secret Manager に保存します。

Cloud Run / Cloud Build / Secret Manager を有効化するには GCP project の billing が有効である必要があります。billing が未有効の場合、`BILLING_ACCOUNT_ID` を設定していると `scripts/deploy.sh` がその billing account に project を紐づけます。

`R2_PREFIX` を使う場合、`PODSYNC_PUBLIC_BASE_URL` を手動指定するときは prefix まで含めてください。例:

```bash
R2_PREFIX="podsync"
PODSYNC_PUBLIC_BASE_URL="https://podcast.example.com/podsync"
```

## デプロイ

```bash
cd ~/Workspace/myapp/podsync
./scripts/deploy.sh
```

このスクリプトが行うこと:

- R2 bucket を作成
- 指定があれば R2 custom domain を接続、または r2.dev public URL を有効化
- Google Cloud APIs を有効化
- Cloud Run Job 用 service account を作成
- Secret Manager に YouTube / R2 credentials を保存
- Artifact Registry repository を作成
- Cloud Build で PodSync ラッパーイメージをビルド
- Cloud Run Job を作成または更新
- Cloud Scheduler job を作成または更新
- `EXECUTE_NOW="true"` の場合、初回更新を実行

成功すると RSS URL が表示されます。

```text
https://<public-base>/<feed-id>.xml
```

Apple Podcasts アプリでは「ライブラリ」から「URLで番組をフォロー」にこの RSS URL を入れます。

## ローカル実行

Docker がある場合だけ使えます。

```bash
./scripts/run-local.sh
```

## 参照

- [PodSync](https://github.com/mxpv/podsync)
- [Cloud Run Jobs](https://cloud.google.com/run/docs/create-jobs)
- [Cloud Run Jobs をスケジュール実行](https://cloud.google.com/run/docs/execute/jobs-on-schedule)
- [Cloudflare R2 public buckets](https://developers.cloudflare.com/r2/buckets/public-buckets/)
- [Cloudflare R2 S3 API](https://developers.cloudflare.com/r2/api/s3/api/)
