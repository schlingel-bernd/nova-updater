#!/usr/bin/env bash
# set-org.sh — change where nova lives on GitHub, in every file that says so.
#
#   tools/set-org.sh <organisation>
#
# The scripts carry one constant each (NOVA_ORG, ORG), because each is used on
# its own; links in the documentation are rewritten. tests/check-version.sh
# fails while they disagree. Not changed: the history (CHANGELOG, FIXPLAN*),
# the shared kit (it comes from nova-template) and the name in the release
# key's line, which is a label and not an address.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
new="${1:-}"
[[ $new =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || { echo "usage: $0 <github organisation>" >&2; exit 1; }
old="$(sed -n 's/^NOVA_ORG="\([^"]*\)".*/\1/p' bin/nova)"
[[ $old != "$new" ]] || { echo "set-org: it is $new already"; exit 0; }
sed -i "s/^NOVA_ORG=\"$old\"/NOVA_ORG=\"$new\"/" bin/nova install.sh get-nova.sh
sed -i "s/^ORG = \"$old\"/ORG = \"$new\"/" src/nova_apps/__init__.py
git grep -lE "(github\.com|githubusercontent\.com)/$old/" -- README.md docs nova.manifest data get-nova.sh install.sh bin src templates tools |
    grep -v '^src/nova_apps/kit/' | while IFS= read -r f; do
        sed -i -E "s#(github\.com|githubusercontent\.com)/$old/#\\1/$new/#g; s#\[$old/#[$new/#g" "$f"; echo "set-org: $f"
    done
bash tools/build-system.sh
echo "set-org: $old -> $new. Now: git diff, tests/check-version.sh"
