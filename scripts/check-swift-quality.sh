#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v swiftlint >/dev/null; then
    echo "Install SwiftLint 0.65.1 (verified with Homebrew)." >&2
    exit 1
fi

swiftlint lint --no-cache --config .swiftlint.yml

if [[ $# -eq 0 ]]; then
    exit 0
fi

swift_format="${SWIFT_FORMAT:-$(xcrun --find swift-format)}"
formatted=$(mktemp)
trap 'rm -f "$formatted"' EXIT
status=0

for file in "$@"; do
    "$swift_format" format --configuration .swift-format "$file" > "$formatted"
    if ! cmp -s "$file" "$formatted"; then
        printf 'Formatting differs in %s\n' "$file" >&2
        status=1
    fi
done

exit "$status"
