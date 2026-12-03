#!/usr/bin/env bash
#
# Publish the versionless "latest" download aliases for a release.
#
# Why this exists
# ---------------
# The release channel publishes versioned assets
# (Alloomi_<version>_macOS_aarch64.dmg and friends) because the desktop
# updater constructs exactly that name from the version it reads out of the
# channel manifest (apps/web/src-tauri/src/update.rs
# get_platform_download_filename). That naming is right for the updater and
# wrong for the website: a page that was rendered before a release keeps
# pointing at the old file, so a visitor with an open tab downloads the
# previous build and only a refresh (plus a site redeploy) fixes it.
#
# The aliases below close that gap. Each versioned asset is copied to a
# name without the version segment (Alloomi_macOS_aarch64.dmg), and the
# website links to that name forever. The alias is refreshed at the end of
# every publish, so "the link on the page" and "the build the updater
# offers" are the same build -- without the website being redeployed.
#
# The copy happens inside the bucket (a server-side copy), so it costs no
# egress and no runner bandwidth, only storage for one extra copy of the
# release set.
#
# The alias is deliberately a *different key* from the versioned asset: the
# updater never asks for it, and the versioned assets stay in place so old
# emails, old pages and in-flight downloads keep working.
#
# Usage:
#   scripts/publish-latest-aliases.sh --bucket BUCKET --prefix Alloomi \
#       [--alias-prefix Alloomi] [--version 0.6.17] [--endpoint-url URL] \
#       [--region REGION] [--manifest release.json] [--require-all]
#
#   --version       the release to alias. Defaults to the version in the
#                   channel manifest (--manifest), which is what the client
#                   would be offered.
#   --prefix        asset name prefix of the distribution, without the
#                   trailing separator ("Alloomi" or "Alloomi_outlook_china").
#                   The separator is added here. Two distributions never
#                   share an alias: the customer variant keeps its own.
#   --alias-prefix  name prefix of the aliases. Defaults to --prefix. The
#                   channel is folded in here, because one bucket carries
#                   several channels (stable, beta, nightly) and each of them
#                   has to keep its own alias: Alloomi_<suffix> for the
#                   stable build, Alloomi_nightly_<suffix> for the nightly
#                   one. Without this, a nightly publish would move the
#                   stable alias and every website visitor would be offered
#                   a nightly build.
#   --require-all   fail when any platform asset is missing. Off by default
#                   because the customer variant ships a partial set.

set -euo pipefail

BUCKET=""
PREFIX=""
ALIAS_PREFIX=""
VERSION=""
ENDPOINT=""
REGION=""
MANIFEST="release.json"
REQUIRE_ALL="false"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --bucket)      BUCKET="$2"; shift 2 ;;
    --prefix)      PREFIX="$2"; shift 2 ;;
    --alias-prefix) ALIAS_PREFIX="$2"; shift 2 ;;
    --version)     VERSION="$2"; shift 2 ;;
    --endpoint-url) ENDPOINT="$2"; shift 2 ;;
    --region)      REGION="$2"; shift 2 ;;
    --manifest)    MANIFEST="$2"; shift 2 ;;
    --require-all) REQUIRE_ALL="true"; shift ;;
    -h|--help)     sed -n '2,50p' "$0"; exit 0 ;;
    *) echo "ERROR: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

if [ -z "$BUCKET" ] || [ -z "$PREFIX" ]; then
  echo "ERROR: --bucket and --prefix are required" >&2
  exit 1
fi

case "$PREFIX" in
  *_ ) ;;
  *  ) PREFIX="${PREFIX}_" ;;
esac

[ -z "$ALIAS_PREFIX" ] && ALIAS_PREFIX="$PREFIX"
case "$ALIAS_PREFIX" in
  *_ ) ;;
  *  ) ALIAS_PREFIX="${ALIAS_PREFIX}_" ;;
esac

# The version becomes part of an object key, and the workflow passes it in
# from a manual input. Anything that is not a release number is refused
# rather than pasted into a key. (Checked after the version is resolved from
# the manifest below.)
case "$PREFIX" in
  *[!A-Za-z0-9._-]*)
    echo "ERROR: '$PREFIX' is not a valid asset prefix" >&2
    exit 1
    ;;
esac
case "$ALIAS_PREFIX" in
  *[!A-Za-z0-9._-]*)
    echo "ERROR: '$ALIAS_PREFIX' is not a valid alias prefix" >&2
    exit 1
    ;;
esac

aws_args=()
if [ -n "$ENDPOINT" ]; then
  aws_args+=(--endpoint-url "$ENDPOINT")
fi
if [ -n "$REGION" ]; then
  aws_args+=(--region "$REGION")
fi

# `set -u` treats "${aws_args[@]}" on an empty array as unbound in bash
# below 4.4, so the expansion goes through this guard.
aws_s3() {
  aws "$@" ${aws_args[@]+"${aws_args[@]}"}
}

# The platform suffixes are fixed by the updater's naming scheme
# (get_platform_download_filename): macOS aarch64/amd64, linux aarch64/amd64,
# windows amd64.
PLATFORMS=(
  "macOS_aarch64.dmg"
  "macOS_amd64.dmg"
  "linux_amd64.deb"
  "linux_aarch64.deb"
  "windows_amd64.exe"
)

if [ -z "$VERSION" ]; then
  echo "[aliases] reading version from s3://$BUCKET/$MANIFEST"
  MANIFEST_FILE=$(mktemp)
  trap 'rm -f "$MANIFEST_FILE"' EXIT
  if ! aws_s3 s3 cp "s3://$BUCKET/$MANIFEST" "$MANIFEST_FILE"; then
    echo "ERROR: could not read the channel manifest s3://$BUCKET/$MANIFEST" >&2
    exit 1
  fi
  VERSION=$(sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$MANIFEST_FILE")
  if [ -z "$VERSION" ]; then
    echo "ERROR: no version in $MANIFEST" >&2
    exit 1
  fi
fi

case "$VERSION" in
  *[!A-Za-z0-9._-]*|"")
    echo "ERROR: '$VERSION' is not a release number" >&2
    exit 1
    ;;
esac
echo "[aliases] version $VERSION, prefix $PREFIX, alias $ALIAS_PREFIX, bucket $BUCKET"

COPIED=0
SKIPPED=""
for suffix in "${PLATFORMS[@]}"; do
  SRC="${PREFIX}${VERSION}_${suffix}"
  DST="${ALIAS_PREFIX}${suffix}"

  if ! aws_s3 s3api head-object --bucket "$BUCKET" --key "$SRC" >/dev/null 2>&1; then
    echo "[aliases] MISSING source $SRC -- skipped"
    SKIPPED="${SKIPPED} ${SRC}"
    continue
  fi

  # Server-side copy inside the bucket: no data leaves the bucket, so this
  # is fast and free of egress cost. --metadata-directive COPY keeps the
  # content type and the cache headers of the source object.
  if ! aws_s3 s3api copy-object \
      --bucket "$BUCKET" \
      --copy-source "$BUCKET/$SRC" \
      --key "$DST" \
      --metadata-directive COPY >/dev/null; then
    echo "ERROR: failed to copy $SRC -> $DST" >&2
    exit 1
  fi

  # Prove the alias serves the same bytes as the versioned asset: a copy that
  # silently landed empty would turn every download on the website into a
  # 0-byte file.
  SRC_SIZE=$(aws_s3 s3api head-object --bucket "$BUCKET" --key "$SRC" \
    --query 'ContentLength' --output text)
  DST_SIZE=$(aws_s3 s3api head-object --bucket "$BUCKET" --key "$DST" \
    --query 'ContentLength' --output text)
  if [ "$SRC_SIZE" != "$DST_SIZE" ]; then
    echo "ERROR: alias $DST is $DST_SIZE bytes, source $SRC is $SRC_SIZE bytes" >&2
    exit 1
  fi
  echo "[aliases] $SRC -> $DST ($DST_SIZE bytes)"
  COPIED=$((COPIED + 1))
done

if [ "$COPIED" -lt 1 ]; then
  echo "ERROR: no alias was published" >&2
  exit 1
fi
if [ "$REQUIRE_ALL" = "true" ] && [ "$COPIED" -ne "${#PLATFORMS[@]}" ]; then
  echo "ERROR: only $COPIED of ${#PLATFORMS[@]} aliases were published; missing:$SKIPPED" >&2
  exit 1
fi
echo "[aliases] published $COPIED alias(es)"
