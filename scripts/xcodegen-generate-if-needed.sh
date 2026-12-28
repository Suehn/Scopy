#!/bin/bash
set -euo pipefail

STAMP_FILE=".xcodegen.signature"
PBXPROJ_FILE="Scopy.xcodeproj/project.pbxproj"

compute_signature() {
    local project_hashes
    local source_paths_hash
    local generator_version

    project_hashes=$(
        shasum project.yml Package.swift 2>/dev/null \
            | awk '{print $1}' \
            | tr '\n' ' '
    )

    # XcodeGen also discovers resources and asset catalogs. Their addition/removal
    # changes the project even when the set of Swift sources stays the same.
    source_paths_hash=$(
        find Scopy ScopyTests ScopyTestHost \
            -name .DS_Store -prune -o \
            -print 2>/dev/null \
            | LC_ALL=C sort \
            | shasum \
            | awk '{print $1}'
    )

    generator_version="$(xcodegen --version)"
    echo "${project_hashes}|${source_paths_hash}|${generator_version}" | shasum | awk '{print $1}'
}

# XcodeGen names the local ScopyKit package reference (`path: .`) after the checkout directory;
# pin it to the repository name so a worktree's directory name never reaches the project.
generate() {
    xcodegen generate
    local checkout
    checkout="$(basename "$PWD")"
    if [[ "$checkout" != "Scopy" ]]; then
        # Rename that one reference by its identifier: a checkout may be called "Release" or "Debug".
        CHECKOUT="$checkout" perl -0777 -pi -e '
            my $name = quotemeta $ENV{CHECKOUT};
            for my $id (m{^\s*(\w+) /\* $name \*/ = \{isa = PBXFileReference;[^\n]* path = \.;}mg) {
                s{\b$id /\* $name \*/}{$id /* Scopy */}g;
                s{^(\s*$id /\* Scopy \*/ = [^\n]* name = )"?$name"?;}{$1Scopy;}mg;
            }' "$PBXPROJ_FILE"
    fi
}

main() {
    local sig
    sig="$(compute_signature)"

    if [[ "${FORCE_XCODEGEN:-}" == "1" ]]; then
        echo "FORCE_XCODEGEN=1 set; generating Xcode project..."
        generate
        echo "$sig" > "$STAMP_FILE"
        return 0
    fi

    if [[ -f "$PBXPROJ_FILE" ]] && [[ -f "$STAMP_FILE" ]] && [[ "$(cat "$STAMP_FILE")" == "$sig" ]]; then
        echo "Xcode project up-to-date; skipping xcodegen"
        return 0
    fi

    echo "Generating Xcode project..."
    generate
    echo "$sig" > "$STAMP_FILE"
}

main "$@"
