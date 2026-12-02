# AL-Go Customer Solutions Coverage Demo

This repository exercises AL-Go multi-project builds, separate test actions, and repository-level code coverage summaries.

## Project topology

Aurora Retail and Evergreen Logistics are independent customer solutions. Regular apps and test apps only reference apps in the same project, and AL-Go project dependency discovery is disabled so the projects can build and test in parallel.

| Project | Regular app | Test app | Intended coverage |
|---------|-------------|----------|-------------------|
| Aurora Retail | `Aurora Commerce` | `Aurora Commerce Tests` | Full coverage of all executable sample paths |
| Aurora Retail | `Aurora Customer Service` | `Aurora Customer Service Tests` | Partial coverage with priority branches and owner-label logic intentionally untested |
| Evergreen Logistics | `Evergreen Inventory` | `Evergreen Inventory Tests` | Full coverage of all executable sample paths |
| Evergreen Logistics | `Evergreen Fulfillment` | `Evergreen Fulfillment Tests` | Partial coverage with shipment branches, package edge cases, and route formatting intentionally untested |

Each regular app contains deterministic codeunit procedures with multiple statements and branches. The full-coverage tests call every path in their target apps. The partial-coverage tests call only representative happy paths, leaving valid executable lines uncovered so the repository summary receives clearly different coverage data from both projects.

Aurora Retail skips upgrade validation because this synthetic fixture intentionally removed its historical cross-project dependency, making the old coupled release unsuitable as an upgrade baseline. Evergreen Logistics explicitly enables app publishing so AL-Go creates a test container and runs its discovered test apps instead of inheriting the organization-level compile-only setting.

Page scripting recordings remain configured independently for each project.

## Multiple-codeunit separate-test reproduction

`AuroraRetail\AuroraCommerce.Test` contains test codeunits 50000, 50001, and 50002 in the same app (ID `be11fd2f-8f16-40b7-bd82-47a87db3534b`). They exercise the same calculation, classification, and formatting paths as before. Aurora Retail explicitly selects `powershell`, and the reusable build workflow forwards that shell to the separate `Run Tests` action. Keep `useSeparateTestAction.enabled` enabled in `.github\AL-Go-Settings.json`. PowerShell 7 (`pwsh`) can mask the array-enumeration bug in microsoft/AL-Go#2454.

To prepare a local fixture, use Windows PowerShell 5.1 on a Windows machine with Docker running Windows containers and access to the configured BC insider artifacts. From the repository root:

```powershell
powershell.exe -NoProfile
$credential = Get-Credential
Push-Location .\AuroraRetail
.\.AL-Go\localDevEnv.ps1 -containerName aurora-repro -auth UserPassword -credential $credential -licenseFileUrl none -accept_insiderEula
Pop-Location
```

The existing setup script downloads the configured AL-Go helpers, creates the container, and compiles/publishes the apps and test apps. It does not by itself exercise the separate `RunTests` action. Use the resulting container to debug the per-app discovery and execution loop in your local AL-Go checkout's `Actions\RunTests` implementation, selecting the Aurora Commerce Tests app ID above.

In the unfixed implementation, `$codeunits = Get-TestsFromBcContainer @getTestsParams` can capture the non-enumerated array as a single element under Windows PowerShell 5.1. The subsequent test run then receives a combined codeunit ID such as `50000 50001 50002` (order can vary), rather than individual integers. In the fixed implementation, use:

```powershell
$codeunits = @(Get-TestsFromBcContainer @getTestsParams | ForEach-Object { $_ })
```

Confirm that discovery yields three individual codeunits and that the loop runs each separately. For the end-to-end separate-action path, run CI/CD with Aurora Retail selected and `powershell` as its runner shell; use an unfixed AL-Go action ref to reproduce and the fixed ref to verify the correction. The configured remote action ref does not include uncommitted changes from a local AL-Go checkout. AL-Go system-file updates can overwrite the workflow shell forwarding, so check the `Run Tests` step after updating.

No Business Central container run has been verified for this fixture change.

## Shared-host cleanup isolation test

This branch selects only `AuroraRetail` and builds it twice in a single manually
dispatched **CI/CD** workflow. `SharedHostContainer` builds and publishes apps and
runs the existing test folders in a Windows container. `SharedHostCompiler` uses
the compiler folder with publishing and tests disabled. Mode-specific settings
protect these three flags from the project's normal container-build settings.
Evergreen Logistics and the existing app dependencies are unchanged.

Register two Windows X64 runners for this repository on the same host, with
separate installation/work directories and access to the same Windows Docker
daemon. Give one the custom label `al-go-shared-host-primary` and the other
`al-go-shared-host-peer`, in addition to `self-hosted`, `Windows`, and `X64`.
Only build jobs use these labels; initialization and postprocessing still use
GitHub-hosted Windows runners. CI/CD has no `max-parallel` or concurrency limit
serializing the matrix, and project dependency discovery remains disabled.

The test needs artifact access for `bcinsider//30/us/latest` and any required
`licenseFileUrl` secret, plus access to the selected dev AL-Go action ref.
Check organization/repository settings variables for protected runner, project,
mode, or build settings that could override this file. Runner, secret-name, and
settings-variable metadata could not be verified with the current token
(HTTP 403). No runner registrations or secrets were changed.

After updating AL-Go system files to the deployed dev branch, preserve these
settings and verify that the generated build workflow still forwards
`inputs.buildMode` to the build actions and uses the matrix runner labels.
The checked-in workflows and action/template refs were deliberately not updated.
Commit and push the test branch yourself before dispatching it.

To establish overlap without relying on matrix ordering:

1. Leave the peer runner stopped and the primary runner online. Dispatch CI/CD
   once on this branch. Confirm both Aurora Retail modes appear in that run.
2. Wait until the primary job creates its container, then start the peer runner.
   The compiler job cannot take the primary runner's label. The container-mode
   test `P1 Calculation Tests.CalculatesTotal` includes a five-minute `Sleep`
   under `SHARED_HOST_CLEANUP_TEST`, which only the container modes define.
   Start the peer promptly; do not wait until that test has finished.
3. Confirm the compiler job reaches `Pipeline Cleanup` while the primary
   container is still running. Correlate timestamps from both jobs and the
   read-only Docker inventory below. If cleanup happens after the container
   exits, the run is inconclusive, not a pass; repeat with warm artifacts or a
   longer fixture delay.
4. With the fix, the compiler job must not remove the primary container, and
   the container job must finish its tests successfully. Confirm distinct
   persisted `_ALGoBuildId` values in the job logs and a 15-character `bc`-prefixed
   container name whose `al-go.build-id` label matches its owning build.

Run this read-only command on the shared host while the primary container is
alive and again immediately after the peer's cleanup:

```powershell
Get-Date -Format o
docker ps --filter "label=creator=AL-Go" --format 'table {{.ID}}\t{{.Names}}\t{{.Status}}\t{{.Label "al-go.build-id"}}'
```

Match the container to the current job's logged identity; unrelated AL-Go
containers are not test evidence and must not be changed.

For the two-container variant, replace `SharedHostCompiler` in `buildModes` with
`SharedHostContainer2`. That mode already selects the peer runner, disables the
compiler folder, publishes apps, and runs the same delayed tests. Start the peer
as soon as the primary container exists and verify two distinct, correctly
labeled containers coexist in the same workflow run. Each job's cleanup must
remove only its own container, with the other job's tests remaining successful.
Two separate workflow runs do not reproduce the original same-run naming defect.

`cacheKeepDays` remains `3`. `cacheImageName` is explicitly empty for the initial
isolation test so shared image creation/maintenance does not confound container
ownership. To cover cache-enabled maintenance separately, prewarm a dedicated
image prefix in a non-overlapping run, then set `cacheImageName` to that prefix
and repeat the same-run test with `cacheKeepDays: 3`. Do not use zero-day cache
flushing, prune shared Docker state, or remove unrelated containers.

The delay does not affect modes without `SHARED_HOST_CLEANUP_TEST`. No workflow,
Docker workload, or runner installation was started while preparing this branch.

## Isolated cache-maintenance A/B validation

The current settings select only `SharedHostContainer`, with
`cacheImageName: "sharedhost-pruning-test"`, `cacheKeepDays: 3`, and
`githubRunner: "self-hosted,Windows,X64"`. The earlier shared-host recipes
describe alternative scenarios, not the current active mode or runner labels.

The manually dispatched **CI/CD** workflow now also runs **Cache maintenance
fixtures (powershell)** and **Cache maintenance fixtures (pwsh)** as separate
jobs in the existing `self-hosted,Windows,X64` runner pool. Both Windows
PowerShell 5.1 and PowerShell 7 (`pwsh`) must be available on eligible runners.
Each checks out these immutable PR source pins:

| Source | PR | Pinned commit |
|--------|----|---------------|
| AL-Go | [microsoft/AL-Go#2483](https://github.com/microsoft/AL-Go/pull/2483) | `spetersenms/AL-Go@f19cab3251ac844d228fa0597e5061b949e542d5` |
| BCH | [microsoft/navcontainerhelper#4249](https://github.com/microsoft/navcontainerhelper/pull/4249) | `spetersenms/navcontainerhelper@a6ccfa882f1da16d324f1be663f6bf071d354db5` |

This is how the fixture jobs use the unpublished BCH fix: source is checked out
under `.cache-validation-sources\bch`, and the complete real
`Flush-ContainerHelperCache` function is loaded into a private, non-exporting
PowerShell module in that job's process. Nothing is installed into or patched in
the runner's shared BCH module. **Normal AL-Go build jobs retain their existing
BCH installation and action refs.** A passing fixture job does not mean the
unpublished BCH fix was used by those normal build jobs.

The harness in `.github\tests\Test-CacheMaintenance.ps1` extracts and executes
the actual single `Flush-ContainerHelperCache` command from the pinned AL-Go
`Actions\RunPipeline\RunPipeline.ps1`. It compares that explicit selector with
the historical `all,exitedcontainers` call at `keepDays` 3 and 0, on independent
real filesystem fixtures. It does not execute the rest of `RunPipeline`.

The four cases assert the exact surviving file set and retained contents:

| Fixture | `keepDays: 3` | `keepDays: 0` |
|---------|---------------|---------------|
| Artifact `LastUsed` markers and NuGet entries | Old removed, recent retained | Both removed |
| C/AL source, extracted files, AL source, application and backup-set caches | Cleared wholesale | Cleared wholesale |
| Compiler directories with historical selector | Old removed, recent retained | Both removed |
| Compiler directories with actual explicit selector | Both retained | Both retained |
| Unselected sentinel file | Retained | Retained |

All Docker calls are canned mocks, including inventory, inspection, removal,
and prune. Assertions check removal intent for expired artifact images and an
obsolete generic image, retention of a recent artifact image at three days,
skipping an in-use image, and the exact prune arguments (`until=72h` or no
retention filter). The historical selector must request stopped-container
removal; the explicit selector must not even enumerate stopped containers.
Unexpected Docker/DockerDo calls fail the case, including errors swallowed by
the real function.

Telemetry is stubbed; the function's real mutex and filesystem logic run.
`Remove-Item` uses the real cmdlet behind a fixture-root guard. Guarded
enumeration rejects out-of-root paths and reparse points. The pinned function
also has two direct `System.IO.Directory.Delete` sites, whose exact syntax is
checked before execution; their targets come from the guarded enumeration of
newly created fixture directories. Temporary fixtures are removed afterward.
No real Docker pruning, stopped-container deletion, or real BCH cache access is
performed. This validates filesystem behavior and Docker command intent, not
Docker daemon behavior, concurrency, installation, or full pipeline integration.

A fifth, nonpersisted negative control restores the original mixed-case
`Contains` comparisons in the loaded function. The explicit-list case must
leave all nine wholesale-cache fixtures behind and be rejected by the same
filesystem assertion. Checked-out BCH source is never edited.

After committing and pushing these changes, select **Actions > CI/CD > Run
workflow**, choose `spetersen-microsoft-shared-host-cleanup-test`, and dispatch
once. This branch is excluded by CI/CD's push branch filter, so pushing alone
does not start the run. The existing workflow already supports manual dispatch;
no new workflow needs to be added to the default branch. Existing normal build
jobs also run during that dispatch and still need their usual runners/secrets.
Look for four A/B passes and the negative-control pass in each fixture job.
Each scenario prints its selector and retention value directly in the Actions
log, with an explicit failure line and terminating error if an assertion fails.
This preparation did not dispatch any workflow.

To update the pins, read each PR's current `head.repo.full_name` and `head.sha`
with `gh api repos/microsoft/AL-Go/pulls/2483` and
`gh api repos/microsoft/navcontainerhelper/pulls/4249`. Review the changes, then
update the corresponding checkout repository/full SHA in
`.github\workflows\CICD.yaml` and the table above. Rerun both fixture shells.
Changes to the production command shape or direct deletion sites deliberately
require a harness review rather than silently accepting a new source layout.
AL-Go system-file updates can overwrite this test-repository workflow addition;
preserve or reapply the fixture job afterward, not in production templates.

For local checks, use separate source checkouts at those exact SHAs and launch
a fresh process for each shell (no Docker daemon is required):

```powershell
powershell.exe -NoProfile -File .\.github\tests\Test-CacheMaintenance.ps1 -ALGoSource C:\temp\al-go-source -BchSource C:\temp\bch-source
pwsh.exe -NoProfile -File .\.github\tests\Test-CacheMaintenance.ps1 -ALGoSource C:\temp\al-go-source -BchSource C:\temp\bch-source
```
