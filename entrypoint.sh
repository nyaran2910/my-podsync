#!/bin/sh
set -eu

CONFIG_PATH="${PODSYNC_CONFIG_PATH:-/tmp/podsync.toml}"

python3 - <<'PY'
import json
import os
import shlex
import base64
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
youtube_api_key = optional("PODSYNC_YOUTUBE_API_KEY")

page_size = toml_int("PODSYNC_PAGE_SIZE", 20)
keep_last = toml_int("PODSYNC_KEEP_LAST", page_size)
download_timeout = toml_int("PODSYNC_DOWNLOAD_TIMEOUT_MINUTES", 30)
youtube_dl_args = shlex.split(
    optional("PODSYNC_YOUTUBE_DL_ARGS", "--js-runtimes deno:/usr/bin/deno")
)
youtube_cookies_b64 = optional("PODSYNC_YOUTUBE_COOKIES_B64")
if youtube_cookies_b64:
    cookies_path = Path("/tmp/youtube-cookies.txt")
    cookies_path.write_bytes(base64.b64decode(youtube_cookies_b64))
    youtube_dl_args.extend(["--cookies", str(cookies_path)])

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
]

if youtube_api_key:
    lines.extend(
        [
            "[tokens]",
            f"youtube = {toml_string(youtube_api_key)}",
            "",
        ]
    )

lines.extend(
    [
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
        "youtube_dl_args = [" + ", ".join(toml_string(arg) for arg in youtube_dl_args) + "]",
        f"clean = {{ keep_last = {keep_last} }}",
    ]
)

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

/app/podsync --config "$CONFIG_PATH" --headless --no-banner

if [ "${PODSYNC_ENABLE_EMPTY_FEED_FALLBACK:-true}" != "true" ]; then
  exit 0
fi

endpoint_url="${R2_ENDPOINT_URL:-https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com}"
prefix="${R2_PREFIX:-}"
prefix="${prefix#/}"
prefix="${prefix%/}"
if [ -n "$prefix" ]; then
  rss_key="${prefix}/${PODSYNC_FEED_ID}.xml"
  placeholder_key="${prefix}/${PODSYNC_FEED_ID}/podcast-setup.mp3"
else
  rss_key="${PODSYNC_FEED_ID}.xml"
  placeholder_key="${PODSYNC_FEED_ID}/podcast-setup.mp3"
fi

current_rss_path="/tmp/podsync-current.xml"
rm -f "$current_rss_path"
set +e
AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint_url" s3 cp \
  "s3://${R2_BUCKET_NAME}/${rss_key}" "$current_rss_path" >/dev/null 2>&1
current_rss_status=$?
if [ -z "${PODSYNC_PLACEHOLDER_AUDIO_LENGTH:-}" ]; then
  placeholder_length="$(AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint_url" s3api head-object \
    --bucket "$R2_BUCKET_NAME" \
    --key "$placeholder_key" \
    --query ContentLength \
    --output text 2>/dev/null)"
  case "$placeholder_length" in
    ''|*[!0-9]*) placeholder_length="" ;;
  esac
  export PODSYNC_PLACEHOLDER_AUDIO_LENGTH="$placeholder_length"
fi
set -e

if [ "$current_rss_status" -eq 0 ]; then
  export PODSYNC_CURRENT_RSS_PATH="$current_rss_path"
else
  echo "fallback: failed to read current RSS from R2 key ${rss_key}" >&2
fi

set +e
python3 - <<'PY'
import email.utils
import html
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from xml.etree import ElementTree as ET


def env(name: str, default: str = "") -> str:
    return os.getenv(name, default).strip()


feed_id = env("PODSYNC_FEED_ID", "youtube")
public_base_url = env("PODSYNC_PUBLIC_BASE_URL").rstrip("/")
rss_url = f"{public_base_url}/{feed_id}.xml"
placeholder_audio_url = env(
    "PODSYNC_PLACEHOLDER_AUDIO_URL",
    f"{public_base_url}/{feed_id}/podcast-setup.mp3",
)

current = ""
current_path = env("PODSYNC_CURRENT_RSS_PATH")
if current_path:
    try:
        current = Path(current_path).read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        print(f"fallback: failed to read current RSS file: {exc}", file=sys.stderr)
if not current:
    try:
        with urllib.request.urlopen(rss_url, timeout=20) as response:
            current = response.read().decode("utf-8", errors="replace")
    except urllib.error.URLError as exc:
        print(f"fallback: failed to read current RSS URL: {exc}", file=sys.stderr)


def has_items(xml: str) -> bool:
    if not xml.strip():
        return False
    try:
        root = ET.fromstring(xml.encode("utf-8"))
    except ET.ParseError:
        return "<item" in xml
    channel = root.find("channel")
    return channel is not None and bool(channel.findall("item"))


if has_items(current):
    print("fallback: RSS already has items")
    raise SystemExit(0)

title = env("PODSYNC_CUSTOM_TITLE", "YouTube Podcast")
description = env(
    "PODSYNC_CUSTOM_DESCRIPTION",
    "This podcast feed is being prepared. YouTube authentication is required before episodes can be downloaded.",
)
author = env("PODSYNC_CUSTOM_AUTHOR") or env("PODSYNC_OWNER_NAME") or title
feed_url = env("PODSYNC_FEED_URL", public_base_url)
cover = env("PODSYNC_CUSTOM_COVER_ART")
language = env("PODSYNC_CUSTOM_LANG", "ja")
category = env("PODSYNC_CUSTOM_CATEGORY", "TV & Film")
owner_name = env("PODSYNC_OWNER_NAME", author)
owner_email = env("PODSYNC_OWNER_EMAIL")
now = datetime.now(timezone.utc)
pub_date = email.utils.format_datetime(now)

length = env("PODSYNC_PLACEHOLDER_AUDIO_LENGTH")
if not length:
    length = "4387"
    try:
        request = urllib.request.Request(placeholder_audio_url, method="HEAD")
        with urllib.request.urlopen(request, timeout=20) as response:
            length = response.headers.get("Content-Length", length)
    except urllib.error.URLError:
        pass

ET.register_namespace("itunes", "http://www.itunes.com/dtds/podcast-1.0.dtd")
ET.register_namespace("atom", "http://www.w3.org/2005/Atom")
rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
for tag, value in [
    ("title", title),
    ("link", feed_url),
    ("description", description),
    ("language", language),
    ("lastBuildDate", pub_date),
    ("pubDate", pub_date),
]:
    ET.SubElement(channel, tag).text = value

ET.SubElement(
    channel,
    "{http://www.w3.org/2005/Atom}link",
    {"href": rss_url, "rel": "self", "type": "application/rss+xml"},
)

if cover:
    image = ET.SubElement(channel, "image")
    ET.SubElement(image, "url").text = cover
    ET.SubElement(image, "title").text = title
    ET.SubElement(image, "link").text = feed_url
    ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}image", {"href": cover})

ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}author").text = author
owner = ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}owner")
ET.SubElement(owner, "{http://www.itunes.com/dtds/podcast-1.0.dtd}name").text = owner_name
if owner_email:
    ET.SubElement(owner, "{http://www.itunes.com/dtds/podcast-1.0.dtd}email").text = owner_email
ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}subtitle").text = title
ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}summary").text = description
ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}explicit").text = "no"
ET.SubElement(channel, "{http://www.itunes.com/dtds/podcast-1.0.dtd}category", {"text": category})

item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = "Podcast feed setup"
ET.SubElement(item, "description").text = (
    "Temporary setup item. Real YouTube episodes will appear here after YouTube cookies are configured."
)
ET.SubElement(item, "pubDate").text = pub_date
ET.SubElement(item, "guid", {"isPermaLink": "false"}).text = "podsync-placeholder"
ET.SubElement(item, "{http://www.itunes.com/dtds/podcast-1.0.dtd}duration").text = "00:00:01"
ET.SubElement(item, "{http://www.itunes.com/dtds/podcast-1.0.dtd}explicit").text = "no"
ET.SubElement(
    item,
    "enclosure",
    {
        "url": placeholder_audio_url,
        "length": length,
        "type": "audio/mpeg",
    },
)

out = Path("/tmp/podsync-fallback.xml")
body = ET.tostring(rss, encoding="utf-8", xml_declaration=True)
out.write_bytes(body)
print(f"fallback: wrote fallback RSS to {out}")
raise SystemExit(2)
PY
fallback_status=$?
set -e

if [ "$fallback_status" -eq 2 ]; then
  endpoint_url="${R2_ENDPOINT_URL:-https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com}"
  prefix="${R2_PREFIX:-}"
  prefix="${prefix#/}"
  prefix="${prefix%/}"
  if [ -n "$prefix" ]; then
    rss_key="${prefix}/${PODSYNC_FEED_ID}.xml"
  else
    rss_key="${PODSYNC_FEED_ID}.xml"
  fi

  AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint_url" s3 cp \
    /tmp/podsync-fallback.xml "s3://${R2_BUCKET_NAME}/${rss_key}" \
    --content-type "application/rss+xml" \
    --cache-control "public, max-age=60"
elif [ "$fallback_status" -ne 0 ]; then
  exit "$fallback_status"
fi
