# Publishing

This document describes how `dotnet-repository-publish` chooses projects, packs them, pushes the
packages to NuGet sources, and decides whether the run succeeded. Authenticating to the sources is
[`dotnet-repository-login`](https://github.com/p6m-actions/dotnet-repository-login)'s job.

Each normative statement carries a `<!-- claim: id -->` anchor, discharged by the proofs in
`proofs/publish.prova.lua`. The proofs run `scripts/publish.sh` against a fake `dotnet` that
records every command and answers as the real CLI does.

## Which projects

<!-- claim: named-projects -->
When `projects` names project files, one per line, the action publishes exactly those. A named file
that doesn't exist is logged as a warning and left out. Blank lines and lines starting with `#` are
ignored.

<!-- claim: discovers-packable -->
When `projects` is empty, the action publishes every `.csproj` under `solution-path` that sets
`IsPackable` to `true` or declares a `PackageId`.

<!-- claim: skips-unpackable -->
Discovery asks MSBuild for each project's evaluated `IsPackable` (`dotnet msbuild -getProperty`).
A project it evaluates as `false`, such as a web SDK project that doesn't set `IsPackable` to
`true`, is skipped with a warning, because `dotnet pack` would write no package for it. When every
project discovery found is skipped this way, nothing is published and the run passes. A failed
query leaves the project in, so a pack that writes nothing still fails the run.

Before this rule, v1.6 failed every run for a solution with a web SDK `*.Server` project that
declares a `PackageId`, after publishing the other projects' packages.

<!-- claim: falls-back-to-non-test -->
When no project under `solution-path` sets `IsPackable` to `true` or declares a `PackageId`, the
action publishes every project whose path doesn't mark it as a test project (`.Test`, `.Tests`,
`.IntegrationTest`, `.UnitTest`, `.PerformanceTest`) and that MSBuild would pack. The fallback skips
a project MSBuild evaluates as `IsPackable` false, as `skips-unpackable` describes, so a solution
whose only non-test projects are web SDK projects publishes nothing and passes.

<!-- claim: nothing-to-publish-fails -->
When no project is left to publish and none was skipped because MSBuild won't pack it, the run
fails: no project was named or found, or every named project is missing.

<!-- claim: unbuilt-project-fails -->
The action packs with `--no-build`, so each project must already be built in `configuration`. A
project without a `bin/CONFIGURATION` directory is recorded as a failure: the action carries on with
the other projects, and the run fails at the end.

## Packing

<!-- claim: pack-arguments -->
Each project is packed with `dotnet pack` in `configuration`, with `--no-build` and `verbosity`.
When `package-version` is set, it's passed as both `PackageVersion` and `Version`. When
`include-symbols` is `true`, symbols and sources are packed too.

<!-- claim: own-packages-only -->
Each project packs into a directory of its own, and only the packages it produced are pushed for it.
A project whose name prefixes another's (`Acme` and `Acme.Client`) never pushes the other's package.

<!-- claim: pack-failure-fails -->
When `dotnet pack` fails, or produces no package, that project is recorded as a failure and the run
fails at the end.

## Pushing

<!-- claim: api-key-required -->
The action pushes with the `api-key` input, or with `NUGET_API_KEY` when the input is empty. With
neither, the run fails before it packs anything.

<!-- claim: push-to-each-source -->
When `repositories` names NuGet sources, one per line, each package is pushed to each of them with
`--source`. When it's empty, each package is pushed once, without `--source`, which sends it to
NuGet's default push source (`defaultPushSource` in NuGet config) and nowhere else. NuGet fails the
push when no default push source is set.

<!-- claim: failed-push-fails -->
A push is judged by the exit code of `dotnet nuget push`. When it exits non-zero, the package is
recorded as failed, the action carries on with the remaining pushes, and the run fails at the end.
The one exception is a `403` that the feed confirms is a duplicate, below.

Before this rule, a push that failed while `skip-duplicate` was `true` (the default) was logged as
"skipped", and the run succeeded with nothing published. Every `403` counted as success.

<!-- claim: duplicate-skipped -->
When `skip-duplicate` is `true`, the action passes `--skip-duplicate`, and NuGet exits 0 when the
feed already holds the version. A push that exits 0 and reports that the package already exists is
listed in `skipped-packages`, not `published-packages`, and doesn't fail the run.

<!-- claim: forbidden-checked-by-value -->
Some feeds answer a duplicate with `403 Forbidden` rather than `409 Conflict`: Artifactory does when
the publisher lacks overwrite permission, so re-running a job that already published gets a `403`.
A `403` alone can't tell a duplicate from a refusal, so when `skip-duplicate` is `true` and a push
is refused with `403`, the action asks the feed with `dotnet package search ID --exact-match`,
scoped with `--source` to the feed that refused the push: the named repository, or with none named,
`defaultPushSource`. Another configured feed, such as a read-only mirror, is never asked, so a copy
there can't hide a refusal. If the feed holds exactly that package id and version, the package is
listed in `skipped-packages`. If it doesn't, the search fails, or no default push source is
configured, the push failed. With `skip-duplicate` set to `false`, a `403` is
always a failure. The search needs .NET SDK 8.0.200 or later.

The search signs in with the credentials NuGet has stored for that source, the ones
`dotnet-repository-login` writes, never with the push's API key: `dotnet package search` takes no
key. A source the job reaches only through the API key can't be searched, so a duplicate `403` there
stays a failure, and the failure's log says why.

<!-- claim: key-never-logged -->
The API key never appears in the action's log: not in the commands it logs for a dry run, and not
in the output of a push, whether the push succeeds or fails. The action also registers the key as a
mask, because it may arrive as a plain input rather than a secret.

## Dry runs

<!-- claim: dry-run -->
When `dry-run` is `true`, the action packs nothing and pushes nothing. It logs each command it would
run, and counts each push it would make as published. Discovery's `IsPackable` query still runs,
since it only reads the project.

## Outputs

<!-- claim: outputs -->
`published-packages` and `skipped-packages` list packages as `FILE@SOURCE` (or `FILE` when no
source was named), separated by commas. `published-count` is the number of packages in
`published-packages`.
