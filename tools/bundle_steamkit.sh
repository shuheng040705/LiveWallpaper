#!/bin/bash
# Build the GPL helper separately from the Swift application. No runtime install.
set -eu
root="$PWD"
cache="$root/.build/steamkit/worker"
contents="$root/$1/Contents"
base=https://github.com/SteamRE/DepotDownloader
rev=c553ef4d60c00a4f5fd16c9fe017f569001589ff
sdk=9.0.321
case "$(uname -m)" in
  arm64) arch=arm64; sha=2b4fff5a872ce214ffbe1c001b889ab91a37c8c54959adb37d7f20f6cb2c4c30316e3926bcfbb95e56cdc541ab0393ecc55b9f0700b24f243056cc186f380812 ;;
  x86_64) arch=x64; sha=74246a2243ba975a98ae19a95de86b9a31e654d7d6dfc2be7464ecf1151d3bdd2fc925add4e1e35bdc829acaff952912c2ca813275e3c52c9f013bb575b85e5a ;;
  *) echo "Unsupported macOS architecture" >&2; exit 1 ;;
esac
mkdir -p "$cache" "$contents/Helpers" "$contents/Resources/DepotDownloader"
export DOTNET_ROOT="$cache/sdk" NUGET_PACKAGES="$cache/nuget" DOTNET_CLI_HOME="$cache/dotnet-home"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
if [ ! -x "$DOTNET_ROOT/dotnet" ]; then
  curl -fsSL --retry 2 --max-time 420 "https://builds.dotnet.microsoft.com/dotnet/Sdk/$sdk/dotnet-sdk-$sdk-osx-$arch.tar.gz" -o "$cache/sdk.tgz"
  printf '%s  %s\n' "$sha" "$cache/sdk.tgz" | shasum -a 512 -c -
  mkdir -p "$DOTNET_ROOT"
  tar xzf "$cache/sdk.tgz" -C "$DOTNET_ROOT"
fi
if [ ! -d "$cache/src/.git" ]; then
  git clone --depth 1 --branch DepotDownloader_3.4.0 "$base.git" "$cache/src"
fi
test "$(git -C "$cache/src" rev-parse HEAD)" = "$rev"
# Use an unmodified export so that applying the patch is deterministic on every build.
work=$(mktemp -d "$cache/export.XXXXXX")
trap 'rm -rf "$work"' EXIT
git -C "$cache/src" archive "$rev" | tar -xf - -C "$work"
cd "$work"
patch -s -p1 < "$root/tools/DepotDownloader-worker.patch"
grep -q LW_READY DepotDownloader/Program.cs
"$DOTNET_ROOT/dotnet" publish DepotDownloader/DepotDownloader.csproj -c Release -r "osx-$arch" \
  -p:SourceRevisionId="$rev" -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
  --self-contained true -o "$work/bin"
install -m 755 "$work/bin/DepotDownloader" "$contents/Helpers/DepotDownloader"
res="$contents/Resources/DepotDownloader"
cp LICENSE "$root/tools/DepotDownloader-worker.patch" "$root/tools/bundle_steamkit.sh" "$res/"
printf 'DepotDownloader 3.4.0 (LiveWallpaper worker changes, 2026-12). Source: %s/tree/%s\n' "$base" "$rev" > "$res/SOURCE.txt"
git -C "$cache/src" archive --format=tar.gz "$rev" > "$res/DepotDownloader-source.tar.gz"
