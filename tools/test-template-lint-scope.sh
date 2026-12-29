#!/usr/bin/env bash
# Prove that the template gate uses the shared rules only on the starter.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"
cp "$root/.swiftlint.yml" "$root/.swiftlint-template.yml" .
mkdir -p Sources SuperApp/Sources AppTemplate/Sources
for file in Sources/SDK.swift SuperApp/Sources/Host.swift AppTemplate/Sources/Starter.swift; do
    echo 'let color = UIColor.secondaryLabel' > "$file"
done

swiftlint lint --no-cache --quiet --config .swiftlint.yml --reporter xcode > project.log
swiftlint lint --no-cache --quiet --config .swiftlint-template.yml --reporter xcode AppTemplate/Sources/ > starter.log
for file in SDK.swift Host.swift Starter.swift; do
    grep -F "$file:" project.log | grep -F '(no_system_labels)' > /dev/null
done
grep -F 'Starter.swift:' starter.log | grep -F '(no_system_labels)' > /dev/null
if grep -E '(SDK|Host)\.swift:' starter.log; then
    echo "Template lint included files outside AppTemplate/Sources" >&2
    exit 1
fi
echo "PASS: shared rule covers all three targets, template lint covers only the starter"
