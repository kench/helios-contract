#!/bin/sh
# Writes sbom.cdx.json: the CycloneDX SBOM of helios-contract. The repository ships no code (its
# releases are the Smithy model's OpenAPI files and the test vectors), so every component is a
# build or test tool, with scope "excluded": the Smithy CLI (SMITHY_VERSION in
# .github/workflows/ci.yml), the Maven packages in smithy-build.json, and the Python requirements
# of scripts/ (scripts/requirements.txt; a range there is kept as a property, not a version).
# Run it from the repository's root after changing any of those, and commit the result; the SBOM
# workflow checks it is current. Needs jq. The output is reproducible: no serial number or
# timestamp.
set -eu

smithy_version=$(sed -n 's/^ *SMITHY_VERSION: *"\([^"]*\)".*/\1/p' .github/workflows/ci.yml)
if [ -z "$smithy_version" ]; then
    echo "SMITHY_VERSION not found in .github/workflows/ci.yml" >&2
    exit 1
fi

grep -v '^[[:space:]]*\(#\|$\)' scripts/requirements.txt |
    jq -R -s --arg smithy "$smithy_version" --slurpfile build smithy-build.json '
    def maven($group; $name; $version): {
        type: "library",
        "bom-ref": "pkg:maven/\($group)/\($name)@\($version)",
        group: $group, name: $name, version: $version,
        purl: "pkg:maven/\($group)/\($name)@\($version)",
        scope: "excluded"
    };
    def python($line): ($line | capture("^(?<name>[A-Za-z0-9._-]+)\\s*(?<spec>.*)$")) as $r | {
        type: "library",
        "bom-ref": "pkg:pypi/\($r.name | ascii_downcase)",
        name: $r.name,
        purl: "pkg:pypi/\($r.name | ascii_downcase)",
        scope: "excluded",
        properties: [{name: "helios:requirement", value: $line}]
    };
    ([maven("software.amazon.smithy"; "smithy-cli"; $smithy)]
     + [$build[0].maven.dependencies[] | split(":") | maven(.[0]; .[1]; .[2])]
     + [split("\n")[] | select(length > 0) | python(.)]) as $components
    | {
        bomFormat: "CycloneDX",
        specVersion: "1.6",
        version: 1,
        metadata: {
            component: {
                type: "library",
                "bom-ref": "helios-contract",
                name: "helios-contract",
                description: "Smithy model of the Helios APIs and device commands, with test vectors",
                externalReferences: [{type: "vcs", url: "https://github.com/kench/helios-contract"}]
            }
        },
        components: ($components | sort_by(."bom-ref")),
        dependencies: [{ref: "helios-contract", dependsOn: ($components | map(."bom-ref") | sort)}]
    }' >sbom.cdx.json
