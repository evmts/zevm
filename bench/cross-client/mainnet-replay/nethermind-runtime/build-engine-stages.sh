#!/usr/bin/env bash
# Build the diagnostic Nethermind release on a Linux x86-64 benchmark builder.
set -euo pipefail
recipe=$(dirname "$(realpath "$0")")
work=$(realpath -m "${1:?provide a new build directory}")
sdk=${DOTNET:-dotnet}
commit=8b187c8ce01590ea60cfae0aa6cc0665bb70c74e
checksum=aca343bbdb408c94e6372487ff2a4f3abbec84b0b5df5c85983503ff460c38e6
test "$(uname -sm)" = "Linux x86_64"
test "$("$sdk" --version)" = 11.0.100
mkdir "$work"
mkdir "$work/source" "$work/package"
curl -fsSL "https://codeload.github.com/NethermindEth/nethermind/tar.gz/$commit" -o "$work/source.tar.gz"
echo "$checksum  $work/source.tar.gz" | sha256sum -c -
tar --extract --gzip --file="$work/source.tar.gz" --strip-components=1 --directory="$work/source"
patch -d "$work/source" -p1 --fuzz=0 --forward < "$recipe/engine-stages.patch"
export SOURCE_DATE_EPOCH=1796089761 DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
runner=$work/source/src/Nethermind/Nethermind.Runner/Nethermind.Runner.csproj
"$sdk" restore "$runner" --locked-mode -p:NuGetAudit=false
"$sdk" publish "$runner" -c Release -r linux-x64 --sc --no-restore \
    -p:DebugType=embedded -p:IncludeAllContentForSelfExtract=true \
    -p:PublishSingleFile=true -p:SourceRevisionId="$commit" -o "$work/package"
mkdir -p "$work/package/keystore"
(
    cd "$work/package"
    find . -type f -print0 | sort -z | xargs -0 sha256sum
) > "$work/package-sha256.txt"
"$work/package/nethermind" --version
