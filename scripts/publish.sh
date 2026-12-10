#!/usr/bin/env bash
# Packs .NET projects and pushes the packages to NuGet sources. The whole of the action's logic;
# action.yml only maps its inputs onto these variables. docs/design/publishing.md is the spec.
#
# Inputs (environment):
#   INPUT_SOLUTION_PATH    where to discover projects (default: .)
#   INPUT_CONFIGURATION    build configuration the projects were built in (default: Release)
#   INPUT_PROJECTS         project paths, one per line; empty: discover packable projects
#   INPUT_PACKAGE_VERSION  version to pack with; empty: each project's own version
#   INPUT_REPOSITORIES     NuGet source names, one per line; empty: NuGet's defaultPushSource
#   INPUT_SKIP_DUPLICATE   true: a version the feed already holds is skipped, not an error
#   INPUT_INCLUDE_SYMBOLS  true: also pack symbols and sources
#   INPUT_DRY_RUN          true: pack and push nothing; log what would run
#   INPUT_VERBOSITY        MSBuild verbosity (default: minimal)
#   INPUT_API_KEY          the key to push with; empty: NUGET_API_KEY
#   GITHUB_OUTPUT          where outputs are written
set -uo pipefail

solution_path="${INPUT_SOLUTION_PATH:-.}"
configuration="${INPUT_CONFIGURATION:-Release}"
projects_input="${INPUT_PROJECTS:-}"
package_version="${INPUT_PACKAGE_VERSION:-}"
repositories_input="${INPUT_REPOSITORIES:-}"
skip_duplicate="${INPUT_SKIP_DUPLICATE:-true}"
include_symbols="${INPUT_INCLUDE_SYMBOLS:-false}"
dry_run="${INPUT_DRY_RUN:-false}"
verbosity="${INPUT_VERBOSITY:-minimal}"
output="${GITHUB_OUTPUT:-/dev/null}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"; }

api_key="${INPUT_API_KEY:-}"
[ -n "$api_key" ] || api_key="${NUGET_API_KEY:-}"
if [ -z "$api_key" ]; then
  log "Error: no API key. Set the api-key input or the NUGET_API_KEY environment variable."
  exit 1
fi
# The key may arrive as a plain input rather than a secret, so GitHub would not mask it on its own.
echo "::add-mask::$api_key"

# Everything the script prints about a command passes through here, so the key never reaches the
# log, whether the push succeeds, fails or is only a dry run.
redact() {
  local s="$1"
  printf '%s' "${s//"$api_key"/***}"
}

# ── Which projects ─────────────────────────────────────────────────────────────────────────────
projects=()
if [ -n "$projects_input" ]; then
  log "Using the projects named in the input"
  while IFS= read -r project; do
    [ -n "$project" ] && [[ "$project" != \#* ]] || continue
    if [ -f "$project" ]; then
      projects+=("$project")
      log "Added project: $project"
    else
      log "Warning: project file not found: $project"
    fi
  done <<< "$projects_input"
else
  # Whether MSBuild would pack a project: its evaluated IsPackable, which the web SDK sets to false
  # (an ASP.NET Core *.Server project), as Directory.Build.props may too. Discovery skips such a
  # project with a warning, since `dotnet pack` would write no package for it. An answer other than
  # "false", or a failed query, leaves the project in, and a pack that writes nothing still fails.
  packable() {
    local answer
    answer=$(dotnet msbuild "$1" -getProperty:IsPackable -p:Configuration="$configuration" 2>/dev/null) || return 0
    answer=$(printf '%s' "$answer" | tr -d '[:space:]')
    if [ "$answer" = "false" ]; then
      log "⚠ Skipping $1: MSBuild evaluates IsPackable as false (for example, the web SDK default), so it has no package to publish"
      unpackable=$((unpackable + 1))
      return 1
    fi
    return 0
  }

  unpackable=0
  matched=0
  log "Discovering packable projects under $solution_path"
  while IFS= read -r -d '' project; do
    grep -q -E "(IsPackable.*true|PackageId)" "$project" 2>/dev/null || continue
    matched=$((matched + 1))
    if packable "$project"; then
      projects+=("$project")
      log "Found packable project: $project"
    fi
  done < <(find "$solution_path" -name "*.csproj" -print0 | sort -z)

  # The fallback is for a solution that marks nothing packable, never for one whose marked projects
  # MSBuild says can't be packed: that would publish projects nobody asked for.
  if [ "$matched" -eq 0 ]; then
    log "No explicitly packable projects; taking every project that isn't a test project"
    while IFS= read -r -d '' project; do
      if [[ ! "$project" =~ \.(Test|Tests|IntegrationTest|UnitTest|PerformanceTest) ]] && packable "$project"; then
        projects+=("$project")
        log "Added project: $project"
      fi
    done < <(find "$solution_path" -name "*.csproj" -print0 | sort -z)
  fi
fi

if [ ${#projects[@]} -eq 0 ]; then
  if [ "${unpackable:-0}" -gt 0 ]; then
    # Every project discovery found is one MSBuild won't pack: nothing to publish, and nothing wrong.
    log "⚠ Every discovered project has IsPackable false; nothing to publish"
    { echo "published-packages="; echo "published-count=0"; echo "skipped-packages="; } >> "$output"
    exit 0
  fi
  log "Error: no projects found to publish"
  exit 1
fi
log "Found ${#projects[@]} projects to publish"

# ── Where to ───────────────────────────────────────────────────────────────────────────────────
sources=()
if [ -n "$repositories_input" ]; then
  while IFS= read -r repo; do
    [ -n "$repo" ] && [[ "$repo" != \#* ]] || continue
    sources+=("$repo")
    log "Will publish to repository: $repo"
  done <<< "$repositories_input"
else
  log "No repositories named; pushing to NuGet's default push source (defaultPushSource)"
fi

published=""
published_count=0
skipped=""
failed=""

# NuGet's own words for a version the feed already holds. With --skip-duplicate, `dotnet nuget
# push` answers a 409 Conflict with a warning carrying one of these and exits 0. Nothing else
# counts as a duplicate: a 403 is a refusal, and any non-zero exit is a failure.
is_duplicate() {
  grep -qiE "already exists|already contains|Conflict" <<< "$1"
}

# A feed that refuses a push with 403 may be saying "you can't overwrite that version":
# Artifactory answers a duplicate that way when the publisher lacks overwrite permission, where
# NuGet's --skip-duplicate only recognizes 409. A 403 alone can't tell a duplicate from a refusal,
# so the action asks the feed: if it holds exactly this package's id and version, the push was a
# duplicate. If it doesn't, or the feed can't be asked, the push failed.
feed_holds() {
  local file="$1" source="$2" base id version search out rest
  base=$(basename "$file" .nupkg)
  # NAME.VERSION: the version starts at the first dot-separated part that begins a semver, so
  # Acme.Client.1.2.3 is Acme.Client at 1.2.3, and Acme.1.2.3.4 is Acme at 1.2.3.4.
  id=""
  rest="$base"
  while [[ "$rest" == *.* ]]; do
    id="${id:+$id.}${rest%%.*}"
    rest="${rest#*.}"
    if [[ "$rest" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
      version="$rest"
      break
    fi
  done
  [ -n "${version:-}" ] || return 1

  # Ask the source the push went to, and no other: a mirror that holds the version says nothing
  # about the feed that refused it. With no source named, NuGet pushed to its defaultPushSource;
  # when none is configured, there is no feed to ask, and the push failed.
  #
  # The search authenticates with the credentials stored for that source in NuGet config (what
  # dotnet-repository-login writes), never with the push's --api-key: `dotnet package search` takes
  # no key. A source the job reaches only through NUGET_API_KEY can't be searched, so a re-run's
  # duplicate 403 there stays a failure; the push() log says so.
  if [ -z "$source" ]; then
    source=$(DOTNET_NOLOGO=1 dotnet nuget config get defaultPushSource 2>/dev/null | tail -n 1) || return 1
    [ -n "$source" ] || return 1
  fi
  search=(dotnet package search "$id" --exact-match --prerelease --format json --source "$source")
  out=$("${search[@]}" 2>&1) || return 1
  grep -qiF "\"id\": \"$id\"" <<< "$out" && grep -qF "\"version\": \"$version\"" <<< "$out"
}

# Pushes one package to one source ("" = NuGet's defaultPushSource) and records the outcome.
push() {
  local file="$1" source="$2"
  local name label cmd out code
  name=$(basename "$file")
  label="$name${source:+@$source}"
  cmd=(dotnet nuget push "$file" --api-key "$api_key")
  [ -n "$source" ] && cmd+=(--source "$source")
  [ "$skip_duplicate" = "true" ] && cmd+=(--skip-duplicate)

  if [ "$dry_run" = "true" ]; then
    log "DRY RUN: would run: $(redact "${cmd[*]}")"
    published="${published}${label},"
    published_count=$((published_count + 1))
    return
  fi

  log "Publishing $name${source:+ to $source}"
  out=$("${cmd[@]}" 2>&1)
  code=$?
  redact "$out"
  echo

  local forbidden=false
  [ "$code" -ne 0 ] && [ "$skip_duplicate" = "true" ] && grep -q "403" <<< "$out" && forbidden=true
  if [ "$forbidden" = "true" ] && feed_holds "$file" "$source"; then
    log "⚠ $label was refused (403), and the feed already holds that version (skipped)"
    skipped="${skipped}${label},"
  elif [ "$code" -ne 0 ]; then
    log "✗ Failed to publish $label (exit $code)"
    if [ "$forbidden" = "true" ]; then
      log "  The feed didn't confirm it holds this version. The check searches with the source's"
      log "  stored NuGet credentials (dotnet-repository-login), not the API key; a source reached"
      log "  only through the API key can't be searched, so a duplicate there still fails."
    fi
    failed="${failed}${label},"
  elif [ "$skip_duplicate" = "true" ] && is_duplicate "$out"; then
    log "⚠ $label is already on the feed (skipped)"
    skipped="${skipped}${label},"
  else
    log "✓ Published $label"
    published="${published}${label},"
    published_count=$((published_count + 1))
  fi
}

# ── Pack and push each project ─────────────────────────────────────────────────────────────────
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for project in "${projects[@]}"; do
  project_name=$(basename "$project" .csproj)
  project_dir=$(dirname "$project")
  log "Processing project: $project"

  if [ ! -d "$project_dir/bin/$configuration" ]; then
    log "Error: $project_name has no bin/$configuration; build it before publishing."
    failed="${failed}${project_name},"
    continue
  fi

  # Each project packs into its own directory, so its packages are exactly what it produced:
  # never another project's whose name it prefixes (Acme and Acme.Client), never a stale file.
  pack_dir="$work/$project_name"
  mkdir -p "$pack_dir"
  pack=(dotnet pack "$project" --configuration "$configuration" --no-build --output "$pack_dir"
    --verbosity "$verbosity")
  [ -n "$package_version" ] && pack+=("-p:PackageVersion=$package_version" "-p:Version=$package_version")
  [ "$include_symbols" = "true" ] && pack+=(--include-symbols --include-source)

  if [ "$dry_run" = "true" ]; then
    log "DRY RUN: would run: ${pack[*]}"
    packages=("$pack_dir/$project_name.${package_version:-<version>}.nupkg")
  else
    log "Packing $project_name"
    if ! "${pack[@]}"; then
      log "✗ Failed to pack $project_name"
      failed="${failed}${project_name},"
      continue
    fi
    packages=()
    while IFS= read -r -d '' f; do packages+=("$f"); done \
      < <(find "$pack_dir" -name "*.nupkg" -not -name "*.symbols.nupkg" -print0 | sort -z)
    if [ ${#packages[@]} -eq 0 ]; then
      log "✗ Packing $project_name produced no package"
      failed="${failed}${project_name},"
      continue
    fi
  fi

  for package in "${packages[@]}"; do
    if [ ${#sources[@]} -gt 0 ]; then
      for source in "${sources[@]}"; do push "$package" "$source"; done
    else
      push "$package" ""
    fi
  done
done

published=${published%,}
skipped=${skipped%,}
failed=${failed%,}

{
  echo "published-packages=$published"
  echo "published-count=$published_count"
  echo "skipped-packages=$skipped"
} >> "$output"

log "Published: ${published:-none} ($published_count)"
log "Skipped: ${skipped:-none}"

if [ -n "$failed" ]; then
  log "✗ Failed: $failed"
  exit 1
fi
log "✓ Every project published"
