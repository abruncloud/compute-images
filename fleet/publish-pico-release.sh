#!/usr/bin/env bash
set -euo pipefail

build=${1:?build directory required}
signed=${2:?signed directory required}
repo=abruncloud/compute-images
: "${GH_TOKEN:?Configure the scoped workflow GITHUB_TOKEN}"
[[ $RELEASE_TAG =~ ^fleet-debian13-amd64-[0-9]{4}-[0-9]{2}-[0-9]{2}-pico-template(-r[1-9][0-9]*)?$ ]]
[[ $BUILD_RUN =~ ^[1-9][0-9]*$ && $PICO_RECIPE_SHA =~ ^[0-9a-f]{40}$ ]]
[[ $IMAGE_NAME == debian13-systemd-native-zsh-pico-template ]]
assets=(
    "$build/root.ext4.gz" "$build/Image" "$build/kernel-builtin-metadata.tar.gz"
    "$build/packages.tsv" "$build/build-inputs.tsv" "$build/filesystem-evidence.txt"
    "$build/SHA256SUMS" "$build/RELEASE-SHA256SUMS"
    "$signed/$IMAGE_NAME.manifest" "$signed/$IMAGE_NAME.manifest.sig"
    "$signed/$IMAGE_NAME.provenance.json" "$signed/$IMAGE_NAME.provenance.json.sig"
    "$signed/pico-release-public.pem"
)
manifest_sha=$(sha256sum "$signed/$IMAGE_NAME.manifest" | cut -d ' ' -f 1)
notes="Verified Pico image from staging run $BUILD_RUN attempt $BUILD_ATTEMPT. Manifest SHA-256 $manifest_sha."

release() {
    gh api --paginate --slurp "repos/$repo/releases?per_page=100" |
        jq -c --arg tag "$RELEASE_TAG" 'map(.[]) | map(select(.tag_name == $tag)) |
            if length > 1 then error("duplicate release tag") else .[0] end'
}

# A failed upload may leave this workflow's draft. Retain verified assets
# and resume only under the same run, signed manifest and recipe.
record=$(release)
if [[ $record == null ]]; then
    record=$(gh api --method POST "repos/$repo/releases" \
        -f tag_name="$RELEASE_TAG" -f target_commitish="$PICO_RECIPE_SHA" \
        -f name="Fleet AMD64 Debian 13 Pico" -f body="$notes" -F draft=true -f make_latest=false)
fi
verify_tag() {
    local commit
    commit=$(gh api "repos/$repo/git/ref/tags/$RELEASE_TAG" --jq '.object | select(.type == "commit") | .sha')
    [[ $commit == "$PICO_RECIPE_SHA" ]]
}
if ! jq -e --arg notes "$notes" '.body == $notes' <<< "$record" >/dev/null; then
    echo "Existing release differs from the verified build or manifest" >&2
    exit 1
fi
if ! jq -e --arg recipe "$PICO_RECIPE_SHA" '.target_commitish == $recipe' <<< "$record" >/dev/null; then
    # GitHub records a branch in target_commitish for drafts based on an existing ref.
    verify_tag
fi
release_id=$(jq -er .id <<< "$record")
draft=$(jq -er '.draft|tostring' <<< "$record")

check_asset() {
    local filename=$1 digest=$2 length=$3 json=$4
    jq -e --arg name "$filename" --arg sha "sha256:$digest" --argjson bytes "$length" \
        '[.assets[] | select(.name == $name and .state == "uploaded" and .digest == $sha and .size == $bytes)] | length == 1' \
        <<< "$json" >/dev/null
}

for asset in "${assets[@]}"; do
    filename=$(basename "$asset")
    digest=$(sha256sum "$asset" | cut -d ' ' -f 1)
    length=$(stat -c %s "$asset")
    if check_asset "$filename" "$digest" "$length" "$record"; then
        continue
    fi
    [[ $draft == true ]]
    if jq -e --arg name "$filename" 'any(.assets[]; .name == $name)' <<< "$record" >/dev/null; then
        # Only an unfinished upload in our matching draft can be replaced.
        jq -e --arg name "$filename" '[.assets[] | select(.name == $name and .state == "starter")] | length == 1' \
            <<< "$record" >/dev/null
        gh release upload "$RELEASE_TAG" "$asset" --repo "$repo" --clobber
    else
        gh release upload "$RELEASE_TAG" "$asset" --repo "$repo"
    fi
done

record=$(gh api "repos/$repo/releases/$release_id")
for asset in "${assets[@]}"; do
    check_asset "$(basename "$asset")" "$(sha256sum "$asset" | cut -d ' ' -f 1)" "$(stat -c %s "$asset")" "$record"
done
[[ $(jq '.assets|length' <<< "$record") == "${#assets[@]}" ]]
if [[ $draft == true ]]; then
    gh api --method PATCH "repos/$repo/releases/$release_id" -F draft=false -f make_latest=false >/dev/null
fi
verify_tag
gh release view "$RELEASE_TAG" --repo "$repo" --json url,tagName,isDraft
