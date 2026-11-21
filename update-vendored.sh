#!/usr/bin/env bash
# Refreshes every vendored skill listed in vendored-sources.txt from its
# upstream repository tip. Review the resulting git diff before committing.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="$REPO_ROOT/vendored-sources.txt"
TEMP_ROOT="$(mktemp -d)"

cleanup() {
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

clone_once() {
    local url="$1"
    local clone_dir="$TEMP_ROOT/$(printf '%s' "$url" | tr '/:' '__')"
    if [[ ! -d "$clone_dir" ]]; then
        git clone --quiet --depth 1 "$url" "$clone_dir"
    fi
    printf '%s' "$clone_dir"
}

# Portable in-place sed: BSD sed (macOS) needs the backup extension too.
sed_in_place() {
    local file="$1"
    local expression="$2"
    sed -i.bak "$expression" "$file"
    rm -f "$file.bak"
}

# Reads the `name:` field from a SKILL.md frontmatter, without quotes.
frontmatter_name() {
    local skill_md="$1"
    local value
    value="$(sed -n 's/^name:[[:space:]]*//p' "$skill_md" | head -1)"
    value="${value%\"}"
    value="${value#\"}"
    value="${value%\'}"
    value="${value#\'}"
    printf '%s' "$value"
}

updated=0
skipped=0

while IFS='|' read -r destination url source_path extra; do
    # Skip blank lines and comments.
    [[ -z "$destination" || "$destination" == \#* ]] && continue

    if [[ ! -f "$REPO_ROOT/skills/$destination/SKILL.md" ]]; then
        printf 'Missing destination, skipped: skills/%s\n' "$destination" >&2
        skipped=$((skipped + 1))
        continue
    fi

    clone_dir="$(clone_once "$url")"

    if [[ ! -d "$clone_dir/$source_path" ]]; then
        printf 'Upstream path gone, skipped: %s (%s)\n' "$destination" "$url" >&2
        skipped=$((skipped + 1))
        continue
    fi

    rm -rf "$REPO_ROOT/skills/$destination"
    cp -r "$clone_dir/$source_path" "$REPO_ROOT/skills/$destination"

    # Refresh the upstream license/notice files.
    find "$clone_dir" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'NOTICE*' \) \
        -exec cp {} "$REPO_ROOT/skills/$destination/" \;

    # Copy optional extra repo files/folders into the skill. Upstream keeps a
    # plugin runtime (scripts, agents, manifests) beside its skills; the hub
    # skill carries it so `${CLAUDE_PLUGIN_ROOT}` resolves after install.
    if [[ -n "${extra:-}" ]]; then
        for rel in $extra; do
            if [[ ! -e "$clone_dir/$rel" ]]; then
                printf 'Upstream extra path gone, skipped: %s (%s)\n' "$rel" "$destination" >&2
                continue
            fi
            rm -rf "$REPO_ROOT/skills/$destination/$rel"
            mkdir -p "$(dirname "$REPO_ROOT/skills/$destination/$rel")"
            cp -r "$clone_dir/$rel" "$REPO_ROOT/skills/$destination/$rel"
        done
    fi

    # Rename support: when the destination name differs from the upstream
    # skill's frontmatter name, write the new name into the frontmatter. The
    # cross-references are updated in a second pass below so the result does
    # not depend on manifest order.
    upstream_name="$(frontmatter_name "$clone_dir/$source_path/SKILL.md")"
    dest_name="$(basename "$destination")"
    if [[ -n "$upstream_name" && "$upstream_name" != "$dest_name" ]]; then
        sed_in_place "$REPO_ROOT/skills/$destination/SKILL.md" "s/^name:.*/name: $dest_name/"
    fi

    printf 'Updated: skills/%s\n' "$destination"
    updated=$((updated + 1))
done < "$MANIFEST"

# Second pass: update references to a renamed skill's old name in the rest of
# its category. The old-name folder is left untouched so an unrelated skill
# that happens to share it (for example a different `seo-audit`) is not
# modified. The placeholder keeps the replacement idempotent.
while IFS='|' read -r destination url source_path extra; do
    [[ -z "$destination" || "$destination" == \#* ]] && continue
    clone_dir="$(clone_once "$url")"
    upstream_name="$(frontmatter_name "$clone_dir/$source_path/SKILL.md")"
    dest_name="$(basename "$destination")"
    [[ -z "$upstream_name" || "$upstream_name" == "$dest_name" ]] && continue
    category_dir="$REPO_ROOT/skills/$(dirname "$destination")"
    while IFS= read -r md_file; do
        [[ -z "$md_file" ]] && continue
        sed_in_place "$md_file" "s/$dest_name/__SKILL_RENAMED__/g; s/$upstream_name/$dest_name/g; s/__SKILL_RENAMED__/$dest_name/g"
    done < <(find "$category_dir" -type f -name '*.md' -not -path "$category_dir/$upstream_name/*")
done < "$MANIFEST"

printf '\nUpdated: %d, Skipped: %d\n' "$updated" "$skipped"
if git -C "$REPO_ROOT" diff --quiet -- skills; then
    printf 'No upstream changes detected.\n'
else
    printf 'Changes detected. Review with: git diff -- skills\n'
fi
