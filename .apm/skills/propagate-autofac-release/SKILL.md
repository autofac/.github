---
name: propagate-autofac-release
description: >-
  Carries a released Autofac package through every repository that depends on
  it, level by level, out to Examples: updates references, releases each
  library that has been released before, and lands reference updates in the
  ones that have not. Use when a maintainer asks to propagate, cascade, or
  roll out a release of core Autofac or any integration package across the
  other repositories, or to update everything that depends on a package.
argument-hint: "<package> [<version>]"
---

# Propagate Autofac Release

## Intent

A release of one package, most often core Autofac, ripples through the libraries that reference it and out to Examples. This skill works out which repositories that touches and in what order, then releases them one level at a time, so each library is built against packages that are already on NuGet.

It runs in `autofac/.github`, with every Autofac repository cloned side by side. Releasing each library follows the `release-autofac-library` skill, so read that first. This skill decides order, versions, and when a level is ready.

## Workflow

### 1. Release the Root

If the package itself is not released yet, release it with `release-autofac-library`. Do not start the next level until its `nuget` job has succeeded.

### 2. Plan

Run the plan from this repository's root:

```powershell
./tools/Get-AutofacReleasePlan.ps1 -Package <package> | Format-Table -AutoSize
```

It reads every clone at its remote default branch and returns each repository the release reaches, with a level, its last tag, the packages it produces, and its references to packages in the cascade. A repository's level is one more than the highest level of anything it references, test projects included, so a level can start once every lower level is on NuGet. Examples, which produces no packages, comes last.

The plan sees only what is cloned. Read its warnings before trusting it:

- **Not cloned**: a repository in the organization has no clone in the workspace, so it and everything that depends on it are missing from the plan. Stop, tell the maintainer, and clone it beside the others before going on.
- **Could not fetch**: the plan used that repository's last fetched state. Fix the fetch or confirm with the maintainer that the old state is current.
- **Behind**: a clone's local default branch is behind the remote. The plan reads the remote, so it is still right, but work in a worktree from the remote branch rather than in that clone.

Then sort each repository into one of three kinds:

| Kind | How to tell | What it gets |
| --- | --- | --- |
| Released library | Has a `LastTag` | A release: dependency updates, a version bump, a tag, and notes |
| Unreleased library | No `LastTag` | A reference update on `develop`, with no version change |
| Examples | Produces no packages | A reference update on `main`, with no tag |

Ask the maintainer about a repository whose `develop` build already fails. Treat it as unreleased unless they say otherwise.

Show the maintainer the plan, the version for each released library, and anything unusual, such as a repository whose `main` has commits `develop` lacks. Get their agreement before tagging anything.

### 3. Release Each Level

For each level in order:

1. Prepare every repository at the level in parallel, following steps 1 through 4 of `release-autofac-library`. Set each Autofac reference to the version released at a lower level, test projects included, and update everything else the way that skill says.
2. Do the same thing the same way in every repository: one script for the edits, the same commit messages, and the same pull request text. Before opening pull requests, diff the changed files across repositories and check that each difference has a reason.
3. Open the pull requests and wait for CI. A restore failure with `NU1102` for a package released minutes ago is NuGet indexing. Rerun the failed jobs every ten minutes until the package resolves, instead of changing anything.
4. Release each green library with `scripts/Publish-AutofacRelease.ps1` from `release-autofac-library`, with its notes. For an unreleased library, fast-forward `develop` to the pull request tip instead.
5. Start the next level when every release at this one has finished its `nuget` job.

A dependency-only release gets a patch bump and one bullet of notes, as `release-notes.md` describes. A library with its own consumer-visible changes since its last tag gets notes for those too, and the version they call for.

### 4. Update Examples

Examples has no `develop` branch, so branch from `origin/main` and open the pull request against `main`. Set every Autofac reference to the newly released versions. In the .NET Framework web projects, also update each `bindingRedirect` for an assembly whose version moved, Autofac and any Microsoft package raised to match it. The assembly version is the package version with a fourth part of `0`, such as `9.3.5.0` for Autofac 9.3.5, and `10.0.0.15` for the `Microsoft.Bcl.AsyncInterfaces` 10.0.15 package. Once CI is green, fast-forward `main` to the pull request tip.

### 5. Report

Give one table: each repository, what it got, its version and pull request, and its release link. Follow it with anything left for the maintainer.

## Inputs and Outputs

Inputs come from the invoking text:

- **Package**: the package ID that was released, or is about to be, such as `Autofac` or `Autofac.Owin`.
- **Version**: its version. Without it, use the latest tag of the repository that produces it.

Outputs are the releases, pull requests, and final report. Keep scratch files and per-repository worktrees outside every clone, and remove the worktrees and pull request branches when the cascade is done.

## Safety

Everything in the `release-autofac-library` safety list applies to every repository in the cascade. In addition:

- Never start a level before the one below it is on NuGet.
- Stop the cascade when a release fails, and report it. A level built on a package that did not ship has to be redone.
- Tag nothing until the maintainer has agreed to the plan and the versions.
