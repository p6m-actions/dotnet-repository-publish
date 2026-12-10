-- Proofs for scripts/publish.sh, the whole of the action's logic.
--
-- Each proof builds a scratch solution, puts a fake `dotnet` first on PATH, runs the script, and
-- reads what happened: the commands the fake recorded, the outputs the script wrote, its exit
-- code and its log. The fake packs by writing NAME.VERSION.nupkg and answers `nuget push` the way
-- NuGet does for the outcome a proof asks for, per source.
--
-- PUBLISH_SCRIPT points the suite at another copy of the script (to see a proof go red against
-- the version before a fix).

local SCRIPT = os.getenv("PUBLISH_SCRIPT") or (prova.root .. "/scripts/publish.sh")
local D = "docs/design/publishing.md#"
local KEY = "oy2-secret-key-8f3a"

-- The fake CLI. FAKE_PUSH sets every push's outcome; FAKE_PUSH_<SOURCE> overrides one source
-- (non-alphanumerics in the name become _). Outcomes: ok, dup, forbidden, fail.
local FAKE = [=[#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  msbuild)
    # dotnet msbuild PROJECT -getProperty:IsPackable: false for a web SDK project that doesn't set
    # IsPackable true, or any project that sets it false, as MSBuild evaluates; FAKE_MSBUILD_FAIL
    # makes the query itself fail.
    [ -n "${FAKE_MSBUILD_FAIL:-}" ] && { echo "error MSB1009: Project file does not exist."; exit 1; }
    if grep -q '<IsPackable>false' "$2" || { grep -q 'Sdk.Web' "$2" && ! grep -q '<IsPackable>true' "$2"; }; then
      echo false
    else
      echo true
    fi
    exit 0 ;;
  pack)
    project="$2"; out=""; version="${FAKE_PROJECT_VERSION:-1.0.0}"; symbols=no
    shift 2
    while [ $# -gt 0 ]; do
      case "$1" in
        --output) out="$2"; shift ;;
        -p:PackageVersion=*) version="${1#-p:PackageVersion=}" ;;
        --include-symbols) symbols=yes ;;
      esac
      shift
    done
    name=$(basename "$project" .csproj)
    case ",${FAKE_PACK_FAIL:-}," in *",$name,"*) echo "error: pack failed for $name"; exit 1 ;; esac
    case ",${FAKE_PACK_EMPTY:-}," in *",$name,"*) exit 0 ;; esac
    mkdir -p "$out"
    : > "$out/$name.$version.nupkg"
    [ "$symbols" = yes ] && : > "$out/$name.$version.symbols.nupkg"
    echo "Successfully created package '$out/$name.$version.nupkg'."
    exit 0 ;;
  package)
    # dotnet package search ID --exact-match ... --format json: FAKE_FEED_HAS lists id@version
    # pairs the feed holds; FAKE_SEARCH_FAIL makes the search itself fail.
    [ "$2" = search ] || exit 2
    [ -n "${FAKE_SEARCH_FAIL:-}" ] && { echo "error: unable to load the service index"; exit 1; }
    id="$3"
    echo '{ "version": 2, "problems": [], "searchResult": [ { "sourceName": "feed", "packages": ['
    sep=""
    for pair in ${FAKE_FEED_HAS:-}; do
      [ "${pair%@*}" = "$id" ] || continue
      printf '%s{ "id": "%s", "version": "%s" }' "$sep" "${pair%@*}" "${pair#*@}"
      sep=", "
    done
    echo '] } ] }'
    exit 0 ;;
  nuget)
    # dotnet nuget config get defaultPushSource: FAKE_DEFAULT_PUSH_SOURCE, or not found.
    if [ "$2" = config ] && [ "$3" = get ] && [ "$4" = defaultPushSource ]; then
      [ -n "${FAKE_DEFAULT_PUSH_SOURCE:-}" ] || { echo "error: Key 'defaultPushSource' not found."; exit 1; }
      echo "$FAKE_DEFAULT_PUSH_SOURCE"; exit 0
    fi
    [ "$2" = push ] || exit 2
    file="$3"; source=""; skip=no
    for ((i = 4; i <= $#; i++)); do
      a="${!i}"
      if [ "$a" = --source ]; then j=$((i + 1)); source="${!j}"; fi
      [ "$a" = --skip-duplicate ] && skip=yes
    done
    var="FAKE_PUSH_$(printf '%s' "$source" | tr -c 'A-Za-z0-9' '_')"
    mode="${!var:-${FAKE_PUSH:-ok}}"
    echo "Pushing $(basename "$file") to '${source:-https://default.example/v3/index.json}'..."
    case "$mode" in
      ok) echo "  Created https://feed.example/ 120ms"; echo "Your package was pushed."; exit 0 ;;
      dup)
        if [ "$skip" = yes ]; then
          echo "  Conflict https://feed.example/ 80ms"
          echo "Package '$(basename "$file")' already exists at feed '${source:-default}'."
          exit 0
        fi
        echo "Response status code does not indicate success: 409 (Conflict)."; exit 1 ;;
      forbidden)
        echo "  Forbidden https://feed.example/ 60ms"
        echo "Response status code does not indicate success: 403 (Forbidden)."; exit 1 ;;
      fail)
        # Some failures echo the request back, key and all; the script must still redact it.
        echo "error: request failed: dotnet nuget push $*"; exit 1 ;;
    esac ;;
esac
exit 0
]=]

local function lines(s)
  local out = {}
  for l in (s or ""):gmatch("[^\n]+") do out[#out + 1] = l end
  return out
end

-- A scratch solution. projects: list of { name, packable = bool, built = bool, dir = "src" }.
-- label: a second world in the same proof needs its own (t:tempdir returns one directory per
-- label per test).
local function world(t, projects, label)
  local root = t:tempdir(label or "world")
  local w = { root = root, sln = root .. "/sln", bin = root .. "/bin", calls_file = root .. "/calls" }
  fs.mkdir(w.sln)
  fs.mkdir(w.bin)
  fs.write(w.bin .. "/dotnet", FAKE)
  shell.run({ "chmod", "+x", w.bin .. "/dotnet" }, { check = true })
  fs.write(w.calls_file, "")

  for _, p in ipairs(projects or {}) do
    local dir = w.sln .. "/" .. (p.dir or "src") .. "/" .. p.name
    shell.run({ "mkdir", "-p", dir }, { check = true })
    -- packable = false marks nothing; package_id declares a PackageId instead of IsPackable;
    -- web = true uses the web SDK, which MSBuild evaluates as IsPackable false unless it is set.
    local props = p.package_id and ("    <PackageId>" .. p.package_id .. "</PackageId>\n")
      or (p.packable == false and "" or "    <IsPackable>true</IsPackable>\n")
    local sdk = p.web and "Microsoft.NET.Sdk.Web" or "Microsoft.NET.Sdk"
    fs.write(dir .. "/" .. p.name .. ".csproj",
      "<Project Sdk=\"" .. sdk .. "\">\n  <PropertyGroup>\n" .. props .. "  </PropertyGroup>\n</Project>\n")
    if p.built ~= false then shell.run({ "mkdir", "-p", dir .. "/bin/Release" }, { check = true }) end
  end

  function w.path(name, dir) return w.sln .. "/" .. (dir or "src") .. "/" .. name .. "/" .. name .. ".csproj" end

  -- Run the script. env: INPUT_* and FAKE_* overrides.
  function w.publish(env)
    local output = root .. "/github_output"
    fs.write(output, "")
    fs.write(w.calls_file, "")
    local e = {
      PATH = w.bin .. ":" .. os.getenv("PATH"),
      FAKE_LOG = w.calls_file,
      GITHUB_OUTPUT = output,
      INPUT_SOLUTION_PATH = w.sln,
      INPUT_API_KEY = KEY,
    }
    for k, v in pairs(env or {}) do e[k] = v end
    local r = shell.run({ "bash", SCRIPT }, { cwd = w.sln, env = e, merge_stderr = true, timeout = "60s" })
    local out = {}
    for _, l in ipairs(lines(fs.read(output))) do
      local k, v = l:match("^([%w%-_]+)=(.*)$")
      if k then out[k] = v end
    end
    return { code = r.code, log = r.stdout, out = out, calls = lines(fs.read(w.calls_file)) }
  end

  return w
end

local function calls_of(r, verb)
  local out = {}
  for _, c in ipairs(r.calls) do
    if c:sub(1, #verb) == verb then out[#out + 1] = c end
  end
  return out
end

-- ── Which projects ─────────────────────────────────────────────────────────────────────────────

prova.test("named projects are the ones published, and a missing one is left out", {
  covers = { D .. "named-projects" },
}, function(t)
  local w = world(t, { { name = "Acme" }, { name = "Other" } })
  local r = w.publish({
    INPUT_PROJECTS = w.path("Acme") .. "\n# a comment\n\n" .. w.sln .. "/src/Gone/Gone.csproj\n",
  })
  t:expect(r.code, r.log):equals(0)
  local packs = calls_of(r, "pack")
  t:expect(#packs):equals(1)
  t:expect(packs[1]):contains("Acme.csproj")
  t:expect(r.log):contains("project file not found")
end)

prova.test("discovery takes the packable projects only", {
  covers = { D .. "discovers-packable" },
}, function(t)
  local w = world(t, { { name = "Acme" }, { name = "Plain", packable = false } })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  local packs = calls_of(r, "pack")
  t:expect(#packs):equals(1)
  t:expect(packs[1]):contains("Acme.csproj")
end)

prova.test("with nothing packable, every non-test project is taken", {
  covers = { D .. "falls-back-to-non-test" },
}, function(t)
  local w = world(t, {
    { name = "Acme", packable = false },
    { name = "Acme.Tests", packable = false },
    { name = "Acme.IntegrationTest", packable = false },
  })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  local packs = calls_of(r, "pack")
  t:expect(#packs):equals(1)
  t:expect(packs[1]):contains("/Acme/Acme.csproj")
end)

prova.test("the fallback skips a project MSBuild won't pack", {
  covers = { D .. "falls-back-to-non-test", D .. "skips-unpackable" },
}, function(t)
  -- Nothing marked packable, so the fallback runs; the web SDK project in it has no package.
  local w = world(t, {
    { name = "Acme", packable = false },
    { name = "Acme.Server", web = true, packable = false },
  })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  local packs = calls_of(r, "pack")
  t:expect(#packs, "only the library is packed"):equals(1)
  t:expect(packs[1]):contains("/Acme/Acme.csproj")
  t:expect(r.log):contains("Skipping")
end)

prova.test("a fallback with only web SDK projects publishes nothing and passes", {
  covers = { D .. "falls-back-to-non-test", D .. "skips-unpackable", D .. "nothing-to-publish-fails" },
}, function(t)
  local w = world(t, {
    { name = "Acme.Server", web = true, packable = false },
    { name = "Acme.Server.Tests", packable = false },
  })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  t:expect(#calls_of(r, "pack")):equals(0)
  t:expect(r.out["published-count"]):equals("0")
end)

prova.test("discovery skips a project MSBuild won't pack, and publishes the rest", {
  covers = { D .. "skips-unpackable" },
}, function(t)
  -- The a1p-apps shape: a web SDK *.Server project that declares a PackageId, beside libraries.
  local w = world(t, {
    { name = "Acme.Server", web = true, package_id = "Acme.Server" },
    { name = "Acme.Client", package_id = "Acme.Client" },
    { name = "Acme.Api", web = true }, -- a web project that opts in with IsPackable true
  })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  local packs = table.concat(calls_of(r, "pack"), "\n")
  t:expect(packs):contains("Acme.Client.csproj")
  t:expect(packs):contains("Acme.Api.csproj")
  t:expect(packs, "the web project with no IsPackable is never packed"):never():contains("Acme.Server.csproj")
  t:expect(r.log):contains("Skipping " .. w.path("Acme.Server") .. ": MSBuild evaluates IsPackable as false")
  t:expect(r.out["published-count"]):equals("2")
end)

prova.test("when every discovered project is unpackable, nothing is published and the run passes", {
  covers = { D .. "skips-unpackable" },
}, function(t)
  local w = world(t, {
    { name = "Acme.Server", web = true, package_id = "Acme.Server" },
    { name = "Acme.Domain", packable = false },
  })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  t:expect(#calls_of(r, "pack"), "no fallback to projects nobody marked"):equals(0)
  t:expect(r.out["published-count"]):equals("0")
end)

prova.test("a failed IsPackable query leaves the project in, and an empty pack still fails", {
  covers = { D .. "skips-unpackable", D .. "pack-failure-fails" },
}, function(t)
  local w = world(t, { { name = "Acme.Server", web = true, package_id = "Acme.Server" } })
  local r = w.publish({ FAKE_MSBUILD_FAIL = "1", FAKE_PACK_EMPTY = "Acme.Server" })
  t:expect(#calls_of(r, "pack")):equals(1)
  t:expect(r.code, r.log):equals(1)
  t:expect(r.log):contains("produced no package")
end)

prova.test("nothing to publish fails the run", {
  covers = { D .. "nothing-to-publish-fails" },
}, function(t)
  local w = world(t, {})
  local r = w.publish()
  t:expect(r.code):equals(1)
  t:expect(r.log):contains("no projects found")
  t:expect(#r.calls):equals(0)
end)

prova.test("an unbuilt project fails the run, after the others are published", {
  covers = { D .. "unbuilt-project-fails" },
}, function(t)
  local w = world(t, { { name = "Built" }, { name = "Unbuilt", built = false } })
  local r = w.publish()
  t:expect(r.code):equals(1)
  t:expect(r.out["published-packages"]):equals("Built.1.0.0.nupkg")
  t:expect(r.log):contains("Unbuilt has no bin/Release")
end)

-- ── Packing ────────────────────────────────────────────────────────────────────────────────────

prova.test("pack runs in the configuration, with no build, the version and symbols", {
  covers = { D .. "pack-arguments" },
}, function(t)
  local w = world(t, { { name = "Acme" } })
  fs.mkdir(w.sln .. "/src/Acme/bin/Debug")
  local r = w.publish({
    INPUT_CONFIGURATION = "Debug",
    INPUT_PACKAGE_VERSION = "2.3.4",
    INPUT_INCLUDE_SYMBOLS = "true",
    INPUT_VERBOSITY = "detailed",
  })
  t:expect(r.code, r.log):equals(0)
  local pack = calls_of(r, "pack")[1]
  t:expect(pack):contains("--configuration Debug")
  t:expect(pack):contains("--no-build")
  t:expect(pack):contains("--verbosity detailed")
  t:expect(pack):contains("-p:PackageVersion=2.3.4 -p:Version=2.3.4")
  t:expect(pack):contains("--include-symbols --include-source")
  -- The version reached the package, and only the package (not its symbols twin) was pushed.
  local pushes = calls_of(r, "nuget push")
  t:expect(#pushes):equals(1)
  t:expect(pushes[1]):contains("Acme.2.3.4.nupkg")

  local plain = w.publish()
  t:expect(calls_of(plain, "pack")[1]):never():contains("PackageVersion")
  t:expect(calls_of(plain, "pack")[1]):never():contains("--include-symbols")
end)

prova.test("a project pushes only its own packages, never another's it prefixes", {
  covers = { D .. "own-packages-only" },
}, function(t)
  local w = world(t, { { name = "Acme" }, { name = "Acme.Client" } })
  local r = w.publish()
  t:expect(r.code, r.log):equals(0)
  local pushes = calls_of(r, "nuget push")
  -- Two projects, one package each: two pushes. A prefix match would push Acme.Client's twice.
  t:expect(#pushes):equals(2)
  t:expect(r.out["published-count"]):equals("2")
end)

prova.test("a failed or empty pack fails the run", {
  covers = { D .. "pack-failure-fails" },
}, function(t)
  local w = world(t, { { name = "Broken" }, { name = "Empty" }, { name = "Good" } })
  local r = w.publish({ FAKE_PACK_FAIL = "Broken", FAKE_PACK_EMPTY = "Empty" })
  t:expect(r.code):equals(1)
  t:expect(r.out["published-packages"]):equals("Good.1.0.0.nupkg")
  t:expect(r.log):contains("Failed to pack Broken")
  t:expect(r.log):contains("Packing Empty produced no package")
end)

-- ── Pushing ────────────────────────────────────────────────────────────────────────────────────

prova.test("the key comes from the input, else NUGET_API_KEY, else the run fails", {
  covers = { D .. "api-key-required" },
}, function(t)
  local w = world(t, { { name = "Acme" } })

  local from_env = w.publish({ INPUT_API_KEY = "", NUGET_API_KEY = "env-key-123" })
  t:expect(from_env.code, from_env.log):equals(0)
  t:expect(calls_of(from_env, "nuget push")[1]):contains("--api-key env-key-123")

  local from_input = w.publish({ NUGET_API_KEY = "env-key-123" })
  t:expect(calls_of(from_input, "nuget push")[1]):contains("--api-key " .. KEY)

  local none = w.publish({ INPUT_API_KEY = "", NUGET_API_KEY = "" })
  t:expect(none.code):equals(1)
  t:expect(none.log):contains("no API key")
  t:expect(#none.calls, "nothing packed without a key"):equals(0)
end)

prova.test("each package goes to each named source, or once to the default push source", {
  covers = { D .. "push-to-each-source" },
}, function(t)
  local w = world(t, { { name = "Acme" } })
  local named = w.publish({ INPUT_REPOSITORIES = "github\n# skip me\nartifactory\n" })
  t:expect(named.code, named.log):equals(0)
  local pushes = calls_of(named, "nuget push")
  t:expect(#pushes):equals(2)
  t:expect(pushes[1]):contains("--source github")
  t:expect(pushes[2]):contains("--source artifactory")
  t:expect(named.out["published-packages"]):equals("Acme.1.0.0.nupkg@github,Acme.1.0.0.nupkg@artifactory")

  local all = w.publish()
  local once = calls_of(all, "nuget push")
  t:expect(#once):equals(1)
  t:expect(once[1]):never():contains("--source")
  t:expect(all.out["published-packages"]):equals("Acme.1.0.0.nupkg")
end)

prova.test("a failed push fails the run, even with skip-duplicate on, and a 403 is a failure", {
  covers = { D .. "failed-push-fails" },
}, function(t)
  local w = world(t, { { name = "Acme" } })
  for _, mode in ipairs({ "fail", "forbidden" }) do
    local r = w.publish({
      INPUT_REPOSITORIES = "broken\ngood",
      FAKE_PUSH_broken = mode,
      INPUT_SKIP_DUPLICATE = "true",
    })
    t:expect(r.code, mode .. ": " .. r.log):equals(1)
    -- The other source was still pushed to.
    t:expect(r.out["published-packages"], mode):equals("Acme.1.0.0.nupkg@good")
    t:expect(r.out["skipped-packages"], mode .. ": a failure is not a skip"):equals("")
    t:expect(r.log, mode):contains("Failed to publish Acme.1.0.0.nupkg@broken")
  end
end)

prova.test("a 403 is a duplicate only when the feed holds that exact version", {
  covers = { D .. "forbidden-checked-by-value" },
}, function(t)
  local w = world(t, { { name = "Acme.Client" } })
  local base = { FAKE_PUSH = "forbidden", INPUT_PACKAGE_VERSION = "1.2.3", FAKE_DEFAULT_PUSH_SOURCE = "push-feed" }
  local function with(extra)
    local e = {}
    for k, v in pairs(base) do e[k] = v end
    for k, v in pairs(extra) do e[k] = v end
    return w.publish(e)
  end

  -- The feed holds Acme.Client 1.2.3: the refusal was a duplicate.
  local dup = with({ FAKE_FEED_HAS = "Acme.Client@1.2.3" })
  t:expect(dup.code, dup.log):equals(0)
  t:expect(dup.out["skipped-packages"]):equals("Acme.Client.1.2.3.nupkg")
  local search = calls_of(dup, "package search")[1]
  t:expect(search):contains("package search Acme.Client --exact-match")
  -- Only the feed that refused the push is asked: with no repositories named, the default push source.
  t:expect(search):contains("--source push-feed")

  -- No default push source configured: there's no feed to ask, so the 403 is a failure.
  local nodefault = with({ FAKE_FEED_HAS = "Acme.Client@1.2.3", FAKE_DEFAULT_PUSH_SOURCE = "" })
  t:expect(nodefault.code, nodefault.log):equals(1)
  t:expect(#calls_of(nodefault, "package search")):equals(0)

  -- A named repository is the feed asked.
  local named = with({ FAKE_FEED_HAS = "Acme.Client@1.2.3", INPUT_REPOSITORIES = "artifactory" })
  t:expect(named.code, named.log):equals(0)
  t:expect(calls_of(named, "package search")[1]):contains("--source artifactory")

  -- It holds another version, or nothing: the refusal was a refusal.
  for _, has in ipairs({ "Acme.Client@1.2.2 Acme@1.2.3", "" }) do
    local r = with({ FAKE_FEED_HAS = has })
    t:expect(r.code, "feed has [" .. has .. "]"):equals(1)
    t:expect(r.out["skipped-packages"]):equals("")
  end

  -- The feed can't be asked: fail closed.
  local blind = with({ FAKE_FEED_HAS = "Acme.Client@1.2.3", FAKE_SEARCH_FAIL = "1" })
  t:expect(blind.code):equals(1)
  -- ...and the log says the search can't use the API key, the usual reason a feed can't be asked.
  t:expect(blind.log):contains("not the API key")

  -- A plain failure, not a 403, carries no such hint.
  local plain = with({ FAKE_PUSH = "fail" })
  t:expect(plain.code):equals(1)
  t:expect(plain.log):never():contains("not the API key")

  -- An id part that starts with a digit is still the id: Acme.2D at 1.2.3, not Acme at 2D.1.2.3.
  local w2 = world(t, { { name = "Acme.2D" } }, "digits")
  local digits = w2.publish({ FAKE_PUSH = "forbidden", INPUT_PACKAGE_VERSION = "1.2.3",
    FAKE_FEED_HAS = "Acme.2D@1.2.3", FAKE_DEFAULT_PUSH_SOURCE = "push-feed" })
  t:expect(digits.code, digits.log):equals(0)
  t:expect(calls_of(digits, "package search")[1]):contains("package search Acme.2D --exact-match")

  -- With skip-duplicate off, a 403 is never second-guessed.
  local strict = with({ FAKE_FEED_HAS = "Acme.Client@1.2.3", INPUT_SKIP_DUPLICATE = "false" })
  t:expect(strict.code):equals(1)
  t:expect(#calls_of(strict, "package search")):equals(0)
end)

prova.test("a version the feed already holds is skipped, not published, and not a failure", {
  covers = { D .. "duplicate-skipped" },
}, function(t)
  local w = world(t, { { name = "Acme" } })
  local r = w.publish({ INPUT_REPOSITORIES = "old\nnew", FAKE_PUSH_old = "dup" })
  t:expect(r.code, r.log):equals(0)
  t:expect(calls_of(r, "nuget push")[1]):contains("--skip-duplicate")
  t:expect(r.out["skipped-packages"]):equals("Acme.1.0.0.nupkg@old")
  t:expect(r.out["published-packages"]):equals("Acme.1.0.0.nupkg@new")
  t:expect(r.out["published-count"]):equals("1")

  -- With skip-duplicate off, NuGet fails a duplicate, and so does the run.
  local strict = w.publish({ INPUT_SKIP_DUPLICATE = "false", FAKE_PUSH = "dup" })
  t:expect(calls_of(strict, "nuget push")[1]):never():contains("--skip-duplicate")
  t:expect(strict.code):equals(1)
end)

prova.test("the API key never reaches the log, and is registered as a mask", {
  covers = { D .. "key-never-logged" },
}, function(t)
  local w = world(t, { { name = "Acme" } })
  for _, env in ipairs({
    { FAKE_PUSH = "ok" },
    { FAKE_PUSH = "fail" },
    { FAKE_PUSH = "forbidden" },
    { INPUT_DRY_RUN = "true" },
  }) do
    local r = w.publish(env)
    local label = env.FAKE_PUSH or "dry run"
    -- The mask line is the one place the key appears, and the runner consumes it.
    local unmasked = r.log:gsub("::add%-mask::[^\n]*", "")
    t:expect(unmasked, label):never():contains(KEY)
    t:expect(r.log, label):contains("::add-mask::" .. KEY)
  end
end)

-- ── Dry runs and outputs ───────────────────────────────────────────────────────────────────────

prova.test("a dry run packs and pushes nothing, and logs what it would run", {
  covers = { D .. "dry-run" },
}, function(t)
  local w = world(t, { { name = "Acme" } })
  local r = w.publish({ INPUT_DRY_RUN = "true", INPUT_REPOSITORIES = "github", INPUT_PACKAGE_VERSION = "9.9.9" })
  t:expect(r.code, r.log):equals(0)
  -- Discovery's read-only IsPackable query may run; nothing is packed or pushed.
  t:expect(#calls_of(r, "pack"), "nothing packed"):equals(0)
  t:expect(#calls_of(r, "nuget"), "nothing pushed"):equals(0)
  for _, c in ipairs(r.calls) do t:expect(c, "only the IsPackable query ran"):matches("^msbuild .*%-getProperty:IsPackable") end
  t:expect(r.log):contains("DRY RUN: would run: dotnet pack")
  t:expect(r.log):contains("DRY RUN: would run: dotnet nuget push")
  t:expect(r.out["published-packages"]):equals("Acme.9.9.9.nupkg@github")
  t:expect(r.out["published-count"]):equals("1")
end)

prova.test("outputs list FILE@SOURCE, comma-separated, with a matching count", {
  covers = { D .. "outputs" },
}, function(t)
  local w = world(t, { { name = "A" }, { name = "B" } })
  local r = w.publish({ INPUT_REPOSITORIES = "one\ntwo", FAKE_PUSH_two = "dup" })
  t:expect(r.code, r.log):equals(0)
  t:expect(r.out["published-packages"]):equals("A.1.0.0.nupkg@one,B.1.0.0.nupkg@one")
  t:expect(r.out["skipped-packages"]):equals("A.1.0.0.nupkg@two,B.1.0.0.nupkg@two")
  t:expect(r.out["published-count"]):equals("2")
end)
