#!/usr/bin/env bash
# Build a patched working copy outside the pinned upstream submodule.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" != --locked ]]; then
    mkdir -p build
    exec /usr/bin/lockf -k build/.sentlu-build.lock ./script/prepare_core.sh --locked
fi
source_dir=vendor/mailflare-core
destination=build/sentlu-core
patch=patches/sentlu-core.patch
if [[ ! -f "$source_dir/Cargo.toml" ]]; then
    git submodule update --init -- "$source_dir"
fi
revision="$(git ls-files --stage -- "$source_dir" | awk '{print $2}')"
stamp="1 $revision $(shasum -a 256 "$patch" | cut -d' ' -f1)"
if [[ -f "$destination/.sentlu-source" && "$(cat "$destination/.sentlu-source")" == "$stamp" ]]; then
    exit 0
fi
mkdir -p build
stage="$(mktemp -d "$PWD/build/core-prepare.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
git -C "$source_dir" archive "$revision" | tar -x -C "$stage"
patch_path="$PWD/$patch"
(cd "$stage" && GIT_CEILING_DIRECTORIES="$(dirname "$stage")" git apply "$patch_path")
mkdir -p "$destination"
# The canonical build generates these bindings together with the native framework.
# Keep the last matching pair when preparing Rust-only tests.
rsync -a --delete --exclude=/build --exclude=/target \
    --exclude=/swift/Sources/MailflareCore/mailflare_core.swift "$stage/" "$destination/"
printf '%s\n' "$stamp" > "$destination/.sentlu-source"
