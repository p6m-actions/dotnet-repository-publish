# Dotnet Repository Publish

![Latest Release](https://img.shields.io/github/v/release/p6m-actions/dotnet-repository-publish?style=flat-square&label=Latest%20Release&color=blue)

## Description

A GitHub Action that packages and publishes .NET libraries to configured NuGet repositories. This action works in conjunction with the `dotnet-repository-login` action to authenticate with and publish to multiple NuGet sources including private repositories and NuGet.org.

### Key Features

- **Multi-project support**: Automatically discovers packable projects or accepts specific project paths
- **Multiple repository publishing**: Publishes to one or more configured NuGet repositories
- **Smart project discovery**: Identifies packable projects based on `IsPackable` or `PackageId` properties, and skips with a warning any project that MSBuild evaluates as `IsPackable` false, such as a web SDK project
- **Version management**: Supports custom package versioning or uses project-defined versions
- **Symbol package support**: Optionally includes symbol packages (.snupkg) for debugging
- **Dry run capability**: Test publishing workflow without actually publishing packages
- **Duplicate handling**: Configurable behavior for handling existing package versions
- **Comprehensive logging**: Detailed output with timestamps and status indicators

## Usage

This action should be used after building your .NET solution and configuring repository authentication with `dotnet-repository-login`.

```yaml
- name: Login to the private feed
  uses: p6m-actions/dotnet-repository-login@v1
  with:
    repository: private-repo
    repository-url: https://nuget.example.com/v3/index.json
    username: ${{ secrets.PRIVATE_REPO_USER }}
    password: ${{ secrets.PRIVATE_REPO_TOKEN }}

- name: Publish packages
  uses: p6m-actions/dotnet-repository-publish@v1
  with:
    solution-path: './src'
    configuration: 'Release'
    package-version: '1.2.3'
    repositories: private-repo
    api-key: ${{ secrets.PRIVATE_REPO_TOKEN }}
```

## Inputs

| Input | Description | Required | Default |
|-------|-------------|----------|---------|
| `solution-path` | Path to the solution file or directory containing projects to publish | No | `.` |
| `configuration` | Build configuration (Debug or Release) | No | `Release` |
| `projects` | Specific project paths to publish (one per line). If not specified, all packable projects will be published | No | _(empty)_ |
| `package-version` | Version to assign to the packages. If not specified, uses project version | No | _(empty)_ |
| `repositories` | Repository names to publish to (one per line). Must match names configured in dotnet-repository-login. If not specified, NuGet pushes to its `defaultPushSource` only | No | _(empty)_ |
| `skip-duplicate` | Skip publishing if package version already exists | No | `true` |
| `include-symbols` | Include symbol packages (.snupkg) | No | `false` |
| `dry-run` | Perform a dry run without actually publishing | No | `false` |
| `verbosity` | MSBuild verbosity level | No | `minimal` |
| `api-key` | API key to push with. If empty, the `NUGET_API_KEY` environment variable is used; with neither, the run fails | No | _(empty)_ |

## Outputs

| Output | Description |
|--------|-------------|
| `published-packages` | List of successfully published packages with their versions |
| `published-count` | Number of packages successfully published |
| `skipped-packages` | List of packages that were skipped (e.g., due to duplicates) |

## Examples

### Basic Usage

Publish all packable projects to NuGet's `defaultPushSource`:

```yaml
- name: Publish NuGet packages
  uses: p6m-actions/dotnet-repository-publish@v1
  with:
    solution-path: './src'
    configuration: 'Release'
```

### Publish Specific Projects

Publish only specific projects:

```yaml
- name: Publish specific packages
  uses: p6m-actions/dotnet-repository-publish@v1
  with:
    projects: |
      ./src/MyLibrary.Core/MyLibrary.Core.csproj
      ./src/MyLibrary.Client/MyLibrary.Client.csproj
    package-version: '2.1.0'
```

### Publish to Specific Repositories

Publish to only specific repositories (must be configured via `dotnet-repository-login`):

```yaml
- name: Publish to private repository only
  uses: p6m-actions/dotnet-repository-publish@v1
  with:
    repositories: |
      private-repo
    configuration: 'Release'
```

### Complete Workflow Example

A complete workflow showing build, login, and publish:

```yaml
name: Publish NuGet Packages

on:
  push:
    tags:
      - 'v*'

jobs:
  publish:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout code
        uses: actions/checkout@v5

      - name: Build solution
        uses: p6m-actions/dotnet-build@v1
        with:
          solution-path: './src'
          configuration: 'Release'
          run-tests: true

      - name: Login to the private feed
        uses: p6m-actions/dotnet-repository-login@v1
        with:
          repository: private-repo
          repository-url: https://nuget.example.com/v3/index.json
          username: ${{ secrets.PRIVATE_REPO_USER }}
          password: ${{ secrets.PRIVATE_REPO_TOKEN }}

      - name: Publish packages
        uses: p6m-actions/dotnet-repository-publish@v1
        with:
          solution-path: './src'
          configuration: 'Release'
          package-version: ${{ github.ref_name }}
          include-symbols: true
          skip-duplicate: true
          repositories: private-repo
          api-key: ${{ secrets.PRIVATE_REPO_TOKEN }}
        id: publish

      - name: Summary
        run: |
          echo "Published ${{ steps.publish.outputs.published-count }} packages"
          echo "Packages: ${{ steps.publish.outputs.published-packages }}"
```

### Dry Run Example

Test the publishing process without actually publishing:

```yaml
- name: Test publish process
  uses: p6m-actions/dotnet-repository-publish@v1
  with:
    solution-path: './src'
    dry-run: true
    verbosity: 'detailed'
```

### Symbol Packages Example

Publish packages with symbol packages for debugging:

```yaml
- name: Publish with symbols
  uses: p6m-actions/dotnet-repository-publish@v1
  with:
    solution-path: './src'
    include-symbols: true
    configuration: 'Release'
```

## Prerequisites

1. **Repository Authentication**: Use `dotnet-repository-login` action first to configure authentication
2. **Built Solution**: Ensure your solution is built before running this action
3. **Packable Projects**: Projects must have packaging metadata (PackageId, Version, etc.) or be explicitly marked as packable
4. **.NET SDK 8.0.100 or later**: discovery asks MSBuild for each project's evaluated `IsPackable` with `dotnet msbuild -getProperty`, which needs 8.0.100. If the query fails on an older SDK, the project stays in, as it did before this check.

## Project Configuration

For projects to be automatically discovered, they should have one of the following in their `.csproj` file:

```xml
<PropertyGroup>
  <IsPackable>true</IsPackable>
  <PackageId>MyLibrary.Core</PackageId>
  <Description>My library description</Description>
  <Authors>Your Name</Authors>
</PropertyGroup>
```

Discovery then asks MSBuild whether it would pack the project. A project it evaluates as `IsPackable`
false is skipped with a warning (`⚠ Skipping …: MSBuild evaluates IsPackable as false`) and isn't
published. A web SDK project (`Microsoft.NET.Sdk.Web`, such as an ASP.NET Core `*.Server` project)
is `IsPackable` false by default, even when it declares a `PackageId`. To publish one, set
`<IsPackable>true</IsPackable>` in it. The same skip happens when `Directory.Build.props` sets
`IsPackable` to false. Projects you name in `projects` aren't checked.

Or use a `Directory.Build.props` file in your solution root:

```xml
<Project>
  <PropertyGroup>
    <PackageAuthor>Your Name</PackageAuthor>
    <PackageLicenseExpression>MIT</PackageLicenseExpression>
    <RepositoryUrl>https://github.com/yourusername/yourrepo</RepositoryUrl>
  </PropertyGroup>
</Project>
```

## How a push is judged

- A push succeeds when `dotnet nuget push` exits 0.
- With `skip-duplicate` on, NuGet exits 0 when the feed already holds the version. The action lists
  that package in `skipped-packages`, and the run still succeeds.
- Any push that exits non-zero fails the run. The action finishes the remaining pushes first, so
  the log shows every outcome.
- Artifactory answers a duplicate with `403 Forbidden` when the publisher can't overwrite, so a
  re-run of a job that already published gets a `403`. With `skip-duplicate` on, the action then
  asks the feed (`dotnet package search --exact-match`, .NET SDK 8.0.200 or later) whether it holds
  that exact version. If it does, the package is skipped; if not, or the feed can't be asked, the
  run fails. The search signs in with the credentials NuGet has stored for that source (what
  `dotnet-repository-login` writes), not with `api-key`, so a source the job reaches only through
  `api-key` or `NUGET_API_KEY` can't be asked, and a duplicate re-run there fails. Log in to the
  source with `dotnet-repository-login` to have duplicates skipped.
- The API key never appears in the log. The action registers it as a mask, and redacts it from every
  command and every push output it prints.

## Design

The action's behavior is specified in [docs/design/publishing.md](docs/design/publishing.md): which
projects it publishes, how it packs them, how each push is judged, and what it logs and outputs. Each
rule there carries a claim that a proof in [proofs/](proofs/) discharges.

## Development

The action's logic lives in [scripts/publish.sh](scripts/publish.sh); `action.yml` passes its inputs
as environment variables. Changes follow the chain from the design docs to the proofs:

1. State the behavior in `docs/design/`, with a `<!-- claim: id -->` anchor.
2. Prove it in `proofs/`, naming the claim with `covers`.
3. Change the script.

```shell
prova                  # run the proofs (they use a fake dotnet, so no SDK or feed is needed)
prova attest           # every claim is evidenced by a proof that passed
prova specs backfill   # every proof is backed by a claim
```

CI runs all three on every pull request.
