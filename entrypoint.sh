#!/bin/sh
set -eu

CONFIG_PATH="${PODSYNC_CONFIG_PATH:-/tmp/podsync.toml}"

python3 - <<'PY'
import json
import os
from pathlib import Path


def required(name: str) -> str:
    value = os.getenv(name, "").strip()
    if not value:
        raise SystemExit(f"missing required environment variable: {name}")
    return value


def optional(name: str, default: str = "") -> str:
    return os.getenv(name, default).strip()


def toml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def toml_bool(value: str, default: bool = False) -> str:
    if not value:
        return "true" if default else "false"
    return "true" if value.lower() in {"1", "true", "yes", "on"} else "false"


def toml_int(name: str, default: int) -> int:
    value = optional(name, str(default))
    try:
        parsed = int(value)
    except ValueError as exc:
        raise SystemExit(f"{name} must be an integer") from exc
    if parsed < 1:
        raise SystemExit(f"{name} must be >= 1")
    return parsed


config_path = Path(optional("PODSYNC_CONFIG_PATH", "/tmp/podsync.toml"))
feed_id = required("PODSYNC_FEED_ID")
feed_url = required("PODSYNC_FEED_URL")
public_base_url = required("PODSYNC_PUBLIC_BASE_URL").rstrip("/")
r2_account_id = required("R2_ACCOUNT_ID")
r2_bucket_name = required("R2_BUCKET_NAME")
r2_endpoint_url = optional(
    "R2_ENDPOINT_URL",
    f"https://{r2_account_id}.r2.cloudflarestorage.com",
)
r2_region = optional("R2_REGION", "auto")
r2_prefix = optional("R2_PREFIX").strip("/")

page_size = toml_int("PODSYNC_PAGE_SIZE", 20)
keep_last = toml_int("PODSYNC_KEEP_LAST", page_size)
download_timeout = toml_int("PODSYNC_DOWNLOAD_TIMEOUT_MINUTES", 30)

lines = [
    "[server]",
    "port = 8080",
    f"hostname = {toml_string(public_base_url)}",
    "no_index = true",
    "no_listing = true",
    "",
    "[storage]",
    'type = "s3"',
    "",
    "[storage.s3]",
    f"endpoint_url = {toml_string(r2_endpoint_url)}",
    f"region = {toml_string(r2_region)}",
    f"bucket = {toml_string(r2_bucket_name)}",
    f"prefix = {toml_string(r2_prefix)}",
    "",
    "[cleanup]",
    f"keep_last = {keep_last}",
    "",
    "[feeds]",
    f"[feeds.{toml_string(feed_id)}]",
    f"url = {toml_string(feed_url)}",
    f"page_size = {page_size}",
    f"update_period = {toml_string(optional('PODSYNC_UPDATE_PERIOD', '6h'))}",
    f"quality = {toml_string(optional('PODSYNC_QUALITY', 'high'))}",
    f"format = {toml_string(optional('PODSYNC_FORMAT', 'audio'))}",
    "opml = true",
    f"private_feed = {toml_bool(optional('PODSYNC_PRIVATE_FEED'), True)}",
    f"filename_template = {toml_string(optional('PODSYNC_FILENAME_TEMPLATE', '{{id}}'))}",
    f"clean = {{ keep_last = {keep_last} }}",
]

custom = {
    "title": optional("PODSYNC_CUSTOM_TITLE"),
    "description": optional("PODSYNC_CUSTOM_DESCRIPTION"),
    "author": optional("PODSYNC_CUSTOM_AUTHOR"),
    "cover_art": optional("PODSYNC_CUSTOM_COVER_ART"),
    "category": optional("PODSYNC_CUSTOM_CATEGORY"),
    "lang": optional("PODSYNC_CUSTOM_LANG", "ja"),
    "ownerName": optional("PODSYNC_OWNER_NAME"),
    "ownerEmail": optional("PODSYNC_OWNER_EMAIL"),
    "link": optional("PODSYNC_CUSTOM_LINK"),
}
if any(custom.values()) or optional("PODSYNC_EXPLICIT"):
    lines.extend(["", f"[feeds.{toml_string(feed_id)}.custom]"])
    for key, value in custom.items():
        if value:
            lines.append(f"{key} = {toml_string(value)}")
    lines.append(f"explicit = {toml_bool(optional('PODSYNC_EXPLICIT'), False)}")

lines.extend(
    [
        "",
        "[database]",
        "badger = { truncate = true, file_io = true }",
        "",
        "[downloader]",
        f"self_update = {toml_bool(optional('PODSYNC_YTDLP_SELF_UPDATE'), True)}",
        f"timeout = {download_timeout}",
        "",
        "[log]",
        f"debug = {toml_bool(optional('PODSYNC_DEBUG'), False)}",
        "",
    ]
)

config_path.parent.mkdir(parents=True, exist_ok=True)
config_path.write_text("\n".join(lines), encoding="utf-8")
print(f"wrote PodSync config to {config_path}")
PY

if [ "${PODSYNC_DRY_RUN_CONFIG:-false}" = "true" ]; then
  cat "$CONFIG_PATH"
  exit 0
fi

exec /app/podsync --config "$CONFIG_PATH" --headless --no-banner
