# boarding-gate

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/udondan/boarding-gate/main/.github/banner-dark.webp">
  <img alt="boarding-gate: Everyone waits. The gate decides who's next." src="https://raw.githubusercontent.com/udondan/boarding-gate/main/.github/banner-light.webp">
</picture>

[![Release](https://img.shields.io/github/v/release/udondan/boarding-gate)](https://github.com/udondan/boarding-gate/releases/latest)
[![Marketplace](https://img.shields.io/badge/marketplace-boarding--gate-blue?logo=github)](https://github.com/marketplace/actions/boarding-gate)
[![Test](https://github.com/udondan/boarding-gate/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/udondan/boarding-gate/actions/workflows/test.yml?query=branch%3Amain)
[![Coverage](https://codecov.io/gh/udondan/boarding-gate/graph/badge.svg)](https://codecov.io/gh/udondan/boarding-gate)
[![Maintainability](https://qlty.sh/gh/udondan/projects/boarding-gate/maintainability.svg)](https://qlty.sh/gh/udondan/projects/boarding-gate)
[![License](https://img.shields.io/github/license/udondan/boarding-gate)](https://github.com/udondan/boarding-gate/blob/main/LICENSE)

GitHub Action that queues the runs of a workflow so only one run at a time uses shared resources (test stacks, environments), without cancelling pending runs the way a `concurrency` group does by default. Runs are ordered by the labels of their pull requests, so for example your own pull requests are tested before dependency updates, and release pull requests last. See [Alternatives](https://github.com/udondan/boarding-gate#alternatives) for when merge queue fits better.

## How it works

The run that has the turn holds the lock ref `refs/boarding-gate/<workflow>/<n>`. The turn is released when that run completes, including all jobs after the wait, or, if its pull request is about to be auto-merged, after the merge (see [Outdated branches](https://github.com/udondan/boarding-gate#outdated-branches)). A failed or cancelled run releases it as well, so cancelling the run holding the turn frees it, also in the middle of a job after the wait. The next run takes the turn by creating ref `<n+1>`. Creating a ref fails if it already exists, so only one run can take the turn. Old lock refs are deleted.

Waiting runs are ordered by weight (highest first), then by start time. A re-run of the run holding the turn keeps it. A re-run of any other run queues by its new start time. Only runs that have started are in line: a run that is queued, waits for approval (for example of a first-time contributor) or never starts can't take the turn, so it doesn't hold up the others. A run of a pull request that has a newer run is left out of the queue: its commit is outdated, and it can stay active for a while after it stopped waiting, for example while other jobs finish after it failed as outdated. A waiting run fails as soon as its pull request has a newer run of another commit, so it never tests the outdated commit. To stop it right away instead of at its next check, add a `concurrency` group (see [Workflow setup](https://github.com/udondan/boarding-gate#workflow-setup)).

The run that is next in line checks every `poll-interval-seconds`, the other waiting runs every `queued-poll-interval-seconds`. This keeps the API requests low when many runs are waiting. While the turn is free, all waiting runs check every `poll-interval-seconds`, so the next run takes the turn quickly when the first one never does. Labels are read while waiting, so labelling a pull request moves its waiting run in the queue.

Active runs are read from the unfiltered run list. The `status` filter of the GitHub API is backed by a search index that can be stale and miss active runs.

Each waiting run, and each `workflow_run` run with `run-id` that waits in the place of a fork's run (see [forks](https://github.com/udondan/boarding-gate#pull-requests-from-forks)), repeats these steps until the turn is taken:

```mermaid
flowchart TD
    start([Run starts]) --> behind{"Run of a push with update-behind-branches?"}
    behind -- yes --> sweep["Rebase open PRs into the pushed branch that passed and are behind"]
    sweep --> runid
    behind -- no --> runid{"run-id given? (workflow_run for a fork)"}
    runid -- no --> poll
    runid -- yes --> target[Read that run and its pull request]
    target --> targetold{"Run tests an outdated commit of its PR?"}
    targetold -- yes --> nothing([End: nothing to do])
    targetold -- no --> poll
    poll[List active runs and lock refs] --> own{Newest lock ref names this run?}
    own -- "yes (re-run, or taken on its behalf)" --> done([Has the turn, next jobs run])
    own -- no --> ended{"With run-id: has that run ended?"}
    ended -- yes --> nothing
    ended -- no --> newer{"PR has a newer run of another commit?"}
    newer -- yes --> stale([Fail: commit is outdated])
    newer -- no --> active{Holder run still active?}
    active -- yes --> held[Turn held]
    active -- no --> merge{"Holder succeeded and its PR has auto-merge enabled?"}
    merge -- "yes, up to merge-wait-minutes" --> held
    merge -- no --> free[Turn free]
    held --> uptodate{"Branch up to date? (require-up-to-date)"}
    free --> uptodate
    uptodate -- no --> rebase{"update-token given and branch not in a fork?"}
    rebase -- no --> outdated([Fail: branch is behind])
    rebase -- yes --> rebased(["Rebase the branch, cancel this run (fail if not cancelled within 5 minutes)"])
    uptodate -- yes --> queue["Order waiting runs by label weight, then start time, leaving out runs that have not started and runs of PRs with a newer run"]
    queue --> first{Turn free and this run first?}
    first -- yes --> yield{"Auto-merge PR with a higher weight about to be tested? (up to yield-to-pending-minutes)"}
    yield -- no --> readonly{"Read-only? (pull_request from a fork)"}
    readonly -- no --> take[Create lock ref n+1]
    take -- created --> done
    take -- "already exists" --> poll
    take -- "no contents: write" --> noperm(["Fail: token can't write"])
    readonly -- yes --> handoff{"Turn free for 5 minutes without a run taking it on its behalf?"}
    handoff -- yes --> nohandoff([Fail: no workflow_run run took the turn])
    handoff -- no --> timeout
    yield -- yes --> timeout
    first -- no --> timeout{timeout-minutes reached?}
    timeout -- yes --> timedout([Fail: timed out])
    timeout -- no --> sleep["Sleep poll-interval-seconds if first in line or the turn is free, else queued-poll-interval-seconds"]
    sleep --> poll
```

## Usage

```yaml
jobs:
  boarding-gate:
    runs-on: ubuntu-latest
    timeout-minutes: 180
    permissions:
      actions: read
      contents: write
      pull-requests: read
    concurrency:
      group: ${{ github.workflow }}-wait-${{ github.event.pull_request.number || github.ref }}
      cancel-in-progress: true
    steps:
      - uses: udondan/boarding-gate@v1
        with:
          require-up-to-date: true
          label-weights: |
            autorelease: pending=-10
            renovate=-5
            dependencies=-5

  deploy:
    needs: boarding-gate
    if: ${{ !cancelled() }}
    runs-on: ubuntu-latest
    steps:
      - name: Check turn
        if: needs.boarding-gate.result != 'success'
        run: exit 1
      # ...
```

All runs of the workflow must use this action, otherwise they don't take part in the queue. The `concurrency` group and the `Check turn` step are explained in [Workflow setup](https://github.com/udondan/boarding-gate#workflow-setup).

## Reusable workflow

The wait job can also be called as a [reusable workflow](https://docs.github.com/en/actions/sharing-automations/reusing-workflows), so the job settings are kept in one place instead of in every repository:

```yaml
jobs:
  boarding-gate:
    name: Queue
    permissions:
      actions: read
      contents: write
      pull-requests: read
      statuses: write
    uses: udondan/boarding-gate/.github/workflows/boarding-gate.yml@v1
    secrets:
      update-token: ${{ secrets.UPDATE_TOKEN }}

  deploy:
    needs: boarding-gate
    # ...
```

It runs the action with a `concurrency` group that cancels outdated waiting runs (see [Workflow setup](https://github.com/udondan/boarding-gate#workflow-setup)) and queues on the calling workflow. The action comes from the same commit as the workflow file, so `@v1` follows every release of both. The calling job can still have its own `needs` and `if`, but no `runs-on` or `steps`. Its permissions are the most the called job gets, so grant them there. `statuses: write` is only needed for `status-context`. In the checks of a pull request, GitHub shows the job as `<calling job> / Boarding gate`. Without a `name:` that is `boarding-gate / Boarding gate`, so the examples name the calling job `Queue`, which shows as `Queue / Boarding gate`.

The inputs are the [inputs](https://github.com/udondan/boarding-gate#inputs) of the action, with the secrets `update-token` and `token`. Some defaults differ from the action's, to match the setup this README recommends:

| Name                      | Default of the workflow                                                      |
| ------------------------- | ---------------------------------------------------------------------------- |
| `label-weights`           | `urgent=10`, `autorelease: pending=-10`, `renovate=-5` and `dependencies=-5` |
| `no-pull-request-weight`  | `-100`                                                                       |
| `timeout-minutes`         | `180`                                                                        |
| `require-up-to-date`      | `true`                                                                       |
| `update-pending-branches` | `true`, warns without the secret `update-token`                              |
| `update-behind-branches`  | `true`, in runs of a push warns without the secret `update-token`            |
| `status-context`          | `boarding-gate`                                                              |

With these weights, label a pull request `urgent` to move its run to the front of the queue, also while it is waiting. Create the label in your repository first. Your own `label-weights` replace the defaults, so add `urgent=10` to them to keep it.

Pass `label-weights: ''` or `status-context: ''` under `with:` to turn them off.

## Inputs

| Name                           | Default                     | Description                                                                                               |
| ------------------------------ | --------------------------- | --------------------------------------------------------------------------------------------------------- |
| `workflow`                     | workflow of the current run | Workflow file name to queue on, e.g. `test.yml`.                                                          |
| `label-weights`                |                             | Priority by pull request label, one `label=weight` per line (see below).                                  |
| `no-pull-request-weight`       | `0`                         | Priority of runs without a pull request, e.g. a push to main (see below).                                 |
| `poll-interval-seconds`        | `30`                        | Seconds between checks of the run that is next in line.                                                   |
| `queued-poll-interval-seconds` | `300`                       | Seconds between checks of the other waiting runs while the turn is held.                                  |
| `timeout-minutes`              | `0`                         | Fail after waiting this many minutes. `0` waits indefinitely.                                             |
| `require-up-to-date`           | `false`                     | Fail if the PR branch is behind its base branch (see below).                                              |
| `merge-wait-minutes`           | `10`                        | Keep the turn held while the holder's PR is auto-merged (see below).                                      |
| `yield-to-pending-minutes`     | `10`                        | Let pending auto-merge PRs with a higher weight go first (see below).                                     |
| `update-pending-branches`      | `false`                     | Rebase pending auto-merge PRs with a higher weight that are behind (below).                               |
| `update-behind-branches`       | `false`                     | On a push, rebase PRs into the pushed branch that passed and are behind.                                  |
| `update-token`                 |                             | Token to rebase a PR branch that is behind (see below).                                                   |
| `status-context`               |                             | Context of a commit status showing the place in the queue (see below).                                    |
| `read-only`                    | `auto`                      | Wait for another run to take the turn for this run, `auto` for forks.                                     |
| `run-id`                       |                             | Run to take the turn for, see [forks](https://github.com/udondan/boarding-gate#pull-requests-from-forks). |
| `token`                        | `github.token`              | Token with `actions: read`, `contents: write` and `pull-requests: read`.                                  |

## Workflow setup

**Cancel outdated waiting runs.** A new commit on a branch makes the waiting run of the previous commit outdated. The action fails it at its next check, but until then it takes a runner. A `concurrency` group per pull request with `cancel-in-progress` cancels it right away. Group by pull request number rather than branch name (`github.head_ref`): branches of forks can have the same name. Put the group on the wait job only, not on the workflow or the jobs after it: once a run has the turn, the wait job is done, so jobs that already use the shared resources are never cancelled and can always clean up.

**Fail the jobs after the wait when the wait fails.** When the wait fails, for example as outdated or on timeout, jobs that need it are skipped, and a skipped job counts as passed for required checks. Run them with `if: ${{ !cancelled() }}` and fail them in a first step when the wait didn't succeed, as in the example above. Or require a single job that checks all others:

```yaml
  required:
    needs: [boarding-gate, deploy]
    if: always()
    runs-on: ubuntu-latest
    steps:
      - if: contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled')
        run: exit 1
```

**Let other jobs wait as well.** Jobs that don't use the shared resources, like a build, can run without waiting. But then the runs of all open pull requests run them at once, and many are tested again after a rebase anyway. With few runners, let them wait for the turn as well.

## Priorities

A run's weight is the sum of the weights of its pull request's labels. Runs of pull requests without matching labels have weight 0. Runs without a pull request, for example of a push to main, have the weight `no-pull-request-weight`, 0 by default. Negative weights move runs to the back of the queue, positive weights to the front. With the example above, unlabelled pull requests are tested first, then dependency updates (Dependabot labels its pull requests `dependencies` by default, configure Renovate with `"labels": ["renovate"]`; the weights of several labels add up, so give a pull request only one of the two), and release-please pull requests (labelled `autorelease: pending`) last. A label like `urgent=10` lets you move a single pull request to the front, also while it is waiting. The [reusable workflow](https://github.com/udondan/boarding-gate#reusable-workflow) has it by default.

To test main as well, but only after the pull requests, give runs without a pull request the lowest weight:

```yaml
on:
  pull_request:
    branches: [main]
  push:
    branches: [main]

# ...
      - uses: udondan/boarding-gate@v1
        with:
          label-weights: |
            autorelease: pending=-10
            renovate=-5
            dependencies=-5
          no-pull-request-weight: -100
```

The run of main then also lets pending pull requests go first after a merge (see [Outdated branches](https://github.com/udondan/boarding-gate#outdated-branches)).

The run holding the turn is never interrupted: a higher weight only affects which waiting run is next.

## Outdated branches

With branch protection requiring branches to be up to date, testing a branch that is behind its base branch is wasted time: it has to be updated and tested again. With `require-up-to-date: true`, the action fails as soon as the branch is behind, while waiting and right before taking the turn. An outdated run stops right away and makes room for the run of the updated branch.

Not every branch gets updated after a merge. release-please, for example, leaves its pull request alone when the merged commit doesn't change the changelog, so its runs would fail forever. With `update-token`, the action rebases a branch that is behind onto the base branch, and the new commit starts a new run. Pushes made with `github.token` don't start workflow runs, so `update-token` has to be a personal access token or a GitHub App token, with the permissions listed in [Permissions of update-token](https://github.com/udondan/boarding-gate#permissions-of-update-token). Branches of forks are never updated.

After the rebase, the run cancels itself instead of failing, so GitHub doesn't send a "Run failed" notification for it. Cancelling needs `actions: write` on `update-token`. Without it, the `concurrency` group of the wait job (see [Workflow setup](https://github.com/udondan/boarding-gate#workflow-setup)) cancels the run once the run of the new commit starts. If neither cancels it within 5 minutes, it fails.

```yaml
      - uses: udondan/boarding-gate@v1
        with:
          require-up-to-date: true
          update-token: ${{ secrets.UPDATE_TOKEN }}
```

A successful run often gets its pull request merged by auto-merge, a few seconds after the run completes. A run taking the turn in between would pass the check and then test a branch that is outdated right after the merge. So when the run holding the turn succeeded and its pull request has auto-merge enabled, the turn stays held until the pull request is merged or closed, auto-merge is disabled, the branch turns out to be behind or conflicting, or a new commit was pushed to it. A new commit is merged only after its own run, which may be waiting for this turn. After the merge, the waiting runs fail as outdated. A pull request blocked by a failed required check is never merged by auto-merge, so the turn is released right away. The wait ends after `merge-wait-minutes`, for example when a review is missing or the checks can't be read. Pull requests you merge by hand can't be predicted: a run can still take the turn right before such a merge.

After a merge, the other pull requests are updated at different times. A release pull request, for example, is updated right away, while Renovate updates its branches a few minutes later. The run of the release pull request would be the only waiting run and take the turn, although it has the lowest weight. So before taking the turn, a run lets open pull requests with auto-merge enabled and a higher weight go first while they are about to be tested: their head commit has no run of the workflow yet. A run that just started counts as about to be tested until it shows up in the list of active runs, which can take a few seconds, and so does a run that is queued and hasn't started yet, for example while it waits for a runner. Pull requests whose head commit was already tested, successfully or not, don't hold up the queue, even when their branch is behind: nothing starts a new run for them until the branch is updated (see `update-pending-branches` and `update-behind-branches` below). The wait ends after `yield-to-pending-minutes`, for example when a run never starts.

With `update-pending-branches: true` and `update-token`, the waiting run also rebases such a pull request when its tested branch is behind, and lets the new commit go first. The [reusable workflow](https://github.com/udondan/boarding-gate#reusable-workflow) turns it on by default. This keeps the order by weight after a merge, without waiting for the branch to be updated by someone else. It costs a run per rebase, also for a pull request whose tests fail: it is tested again each time its base branch moves on. Branches of forks are never updated.

```yaml
      - uses: udondan/boarding-gate@v1
        with:
          require-up-to-date: true
          update-pending-branches: true
          update-token: ${{ secrets.UPDATE_TOKEN }}
```

A pull request without auto-merge, for example one you merge by hand, whose run passed before its base branch moved on is never updated by the above: its own run is over, and nothing waits for it. It shows as behind until someone updates it. With `update-behind-branches: true` and `update-token`, the run of a push rebases, before it waits, the open pull requests into the pushed branch whose head commit passed its newest run of the workflow and is behind. Their new commits are tested against the new base and queue as usual. The [reusable workflow](https://github.com/udondan/boarding-gate#reusable-workflow) turns it on by default. It only applies to runs of a push, so the workflow has to run the wait job on pushes to the base branch as well (see [Priorities](https://github.com/udondan/boarding-gate#priorities)). Drafts, branches of forks, and pull requests that failed or weren't tested yet are left alone. A rebase that fails, for example on a conflict or because `update-token` lacks the `workflows` permission for a branch that changes workflows, only logs a warning. It costs a run per such pull request and push, and force-pushes their branches: mark a pull request as draft to keep it from being rebased while you work on it.

```yaml
      - uses: udondan/boarding-gate@v1
        with:
          require-up-to-date: true
          update-behind-branches: true
          update-token: ${{ secrets.UPDATE_TOKEN }}
```

### Permissions of update-token

A fine-grained personal access token for `update-token` needs these repository permissions:

| Permission    | Access                    | Needed for                                                                                                                 |
| ------------- | ------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| Contents      | Read and write            | Pushing the rebased branch.                                                                                                |
| Pull requests | Read and write            | Updating the branch of a pull request.                                                                                     |
| Workflows     | Read and write            | Rebasing onto a base branch that changed files in `.github/workflows`.                                                     |
| Metadata      | Read-only                 | Required by GitHub for every token.                                                                                        |
| Actions       | Read and write (optional) | Cancelling the run after the rebase (see [Outdated branches](https://github.com/udondan/boarding-gate#outdated-branches)). |

Without Workflows, GitHub refuses the rebase as soon as the base branch changed a workflow file since the branch was created, and the action names the missing permission in its error or warning. Limit the token to the repository it is used in. A GitHub App token needs the same permissions, a classic personal access token the scopes `repo` and `workflow`.

<img alt="Repository permissions of a fine-grained personal access token for update-token: Contents read and write, Metadata read-only, Pull requests read and write, Workflows read and write" src="https://raw.githubusercontent.com/udondan/boarding-gate/main/.github/update-token-permissions.webp" width="785">

## Queue status

The log shows the queue, but GitHub doesn't show the log of a composite action live, only after the step completed. With `status-context`, the action sets a commit status with that context on the head commit, visible live in the pull request's checks. It links to the run.

- pending while waiting, e.g. `Position 2 of 4 (weight -5). Turn held by #123.`
- success once the run took the turn
- failure when waiting failed, e.g. on timeout or an outdated branch, and error when the run was cancelled

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/udondan/boarding-gate/main/.github/statuses-dark.webp">
  <img alt="Examples of the boarding-gate commit status: took the turn, waiting in line behind a running pull request, waiting for a pull request to be merged, letting a pull request with a higher weight go first, the turn is free, branch behind, outdated commit" src="https://raw.githubusercontent.com/udondan/boarding-gate/main/.github/statuses-light.webp" width="862">
</picture>

The token needs `statuses: write`. Without it, the action logs a warning and waits without the status. A server error is tried again once, and else with the next update of the status. A run killed before it can clean up leaves the status pending.

```yaml
    permissions:
      actions: read
      contents: write
      pull-requests: read
      statuses: write
    steps:
      - uses: udondan/boarding-gate@v1
        with:
          status-context: boarding-gate
```

## Alternatives

- **`concurrency` groups** run one run at a time. By default they keep only one pending run: a newer pending run cancels the older one, so pull requests that wait at the same time are not all tested. With `queue: max`, up to 100 runs wait, but first come, first served. There is no order by priority, no check for branches that are behind, and no handling of auto-merge.
- **[Merge queue](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/configuring-pull-request-merges/managing-a-merge-queue)** solves outdated branches at the source: it tests each pull request together with the ones ahead of it and merges it itself, so nothing has to be rebased or waited for after a merge. Combined with a `concurrency` group on the `merge_group` workflow, it also tests one pull request at a time. It is only available for repositories owned by organizations and orders pull requests by the time they were added (or moved to the front by hand), not by labels. If you can use it, prefer it over `require-up-to-date`, `merge-wait-minutes` and `yield-to-pending-minutes`.
- **Other queue actions**, like [softprops/turnstyle](https://github.com/softprops/turnstyle), [ahmadnassri/action-workflow-queue](https://github.com/ahmadnassri/action-workflow-queue) or [ben-z/gh-action-mutex](https://github.com/ben-z/gh-action-mutex), run one run at a time, first come, first served.
- **Merge queue services** like Mergify, Trunk, Aviator, Graphite or Kodiak order pull requests by priority, but they are hosted services, and they order merges, not the runs of a workflow.

This action is for repositories without merge queue, for example ones owned by a user, where runs share resources and some pull requests should go first. It adds the order by labels and the handling of outdated branches and auto-merge.

## Pull requests from forks

Runs of pull requests from forks get a read-only token and can't create the lock ref. They still wait in the queue like any other run, ordered by the labels of their pull request. But when such a run is first in line and the turn is free, another run has to take the turn on its behalf. The turn belongs to the run named in the lock, not to the run that created it.

That other run is started by `workflow_run`, which runs the workflow of the default branch with a writable token, also for runs of forks. Add this workflow next to the one that waits, with the `name` of that workflow under `workflows`:

```yaml
name: Boarding gate for forks

on:
  workflow_run: # zizmor: ignore[dangerous-triggers] no code of the pull request is run
    workflows: [Test]
    types: [in_progress]

permissions: {}

jobs:
  boarding-gate:
    name: Queue
    if: github.event.workflow_run.event == 'pull_request' && github.event.workflow_run.head_repository.full_name != github.repository
    permissions:
      actions: read
      contents: write
      pull-requests: read
      statuses: write
    uses: udondan/boarding-gate/.github/workflows/boarding-gate.yml@v1
    with:
      run-id: ${{ format('{0}', github.event.workflow_run.id) }}
    secrets:
      update-token: ${{ secrets.UPDATE_TOKEN }}
```

It starts when the run of the fork starts, waits in that run's place in the queue, takes the turn for it and ends. It also ends when the run of the fork ends first, for example when it is cancelled, or when it tests an outdated commit of its pull request. GitHub sends `in_progress` again when later jobs of that run start: those runs find the turn already taken, or the run ended, and end without changing the commit status. It never checks out the code of the pull request, so the writable token is not exposed to it. Pass it the same inputs as the waiting job, like `label-weights` and `require-up-to-date`, so both see the same queue, and `update-token` for `update-pending-branches`. The commit status of the fork's run is set by this run, since the fork's run can't set it.

```mermaid
sequenceDiagram
    participant F as Run of the fork (read-only token)
    participant G as GitHub
    participant C as workflow_run run (run-id)
    participant L as Lock refs
    F->>G: Run starts
    G->>C: workflow_run, in_progress
    C->>G: Read the fork's run and its pull request
    par Both wait in the place of the fork's run
        F->>L: Check lock refs and queue
    and
        C->>L: Check lock refs and queue
        C->>G: Commit status: position in the queue
    end
    Note over F,L: First in line, the turn is free
    C->>L: Create lock ref n+1 naming the fork's run
    C->>G: Commit status: took the turn
    Note over C: Ends
    F->>L: Newest lock ref names this run
    Note over F: Has the turn, next jobs run
    G->>C: in_progress again when a later job starts
    C->>L: Turn already taken
    Note over C: Ends, commit status unchanged
```

The run of the fork detects that it is from a fork (`read-only: auto`). It fails when no run took the turn on its behalf within 5 minutes after it was first in line and the turn was free, so a missing `workflow_run` workflow doesn't hold up the queue for long. `in_progress` is also sent for re-runs and when the run of a first-time contributor was approved, unlike `requested`. Branches of forks are never rebased, see [Outdated branches](https://github.com/udondan/boarding-gate#outdated-branches).

The list of runs doesn't name the pull request of a fork's run, so it is found by the fork and branch. When one branch of a fork has open pull requests to several base branches, its runs count as runs without a pull request, since they don't say which one they test.

Runs of forks get no secrets on `pull_request`. Only jobs that use the shared resources without secrets can run for them, like a test environment that needs no credentials. Skip the other jobs for forks. A read-only token doesn't make a runner safe for the code of a fork: on a self-hosted runner that is reused, that code can stay on the machine and read the credentials of later jobs, or reach internal services. Run forks only on GitHub-hosted runners or on isolated self-hosted runners that are used for one job and then discarded.

## pull_request_target

A workflow on `pull_request_target` can wait like one on `pull_request`. Its runs name the pull request and its head commit, so they are ordered by its labels, and the turn is released by merging it as usual. Their token is writable, also for pull requests from forks, so these runs take the turn themselves and need no `workflow_run` workflow. Branches of forks are still never rebased.

They run the workflow of the base branch with its secrets and a writable token. The action never checks out the code of the pull request, but the jobs after it must not run that code either, or it gets the secrets and the token. For forks, prefer `pull_request` with the `workflow_run` workflow above.

## Pull requests from Dependabot

Runs of Dependabot pull requests need nothing extra. Their token is read-only by default, but the `permissions` of the wait job raise it, as for any other run. Without `contents: write` the action fails right away instead of blocking the queue.

They only get [Dependabot secrets](https://docs.github.com/en/code-security/dependabot/troubleshooting-dependabot/troubleshooting-dependabot-on-github-actions#accessing-secrets), not the secrets of Actions. Store `update-token` and the secrets of the jobs after the wait there as well, or they are empty for these runs. Without `update-token`, a Dependabot pull request that is behind fails with `require-up-to-date` instead of being rebased.

## Testing

The [bats tests](https://github.com/udondan/boarding-gate/tree/main/test) run the action against a fake GitHub API. The [end-to-end tests](https://github.com/udondan/boarding-gate/blob/main/test/e2e/README.md) run it for real in a test repository: bursts of parallel pull requests, priorities and relabelling, Renovate pull requests with auto-merge and rebases, yielding to pending pull requests, pushes to main, failed, cancelled, timed out and re-run runs, and the commit statuses. They check that only one run at a time uses the resource, in the right order, and that the turn is released when it should be.

## Security and contributing

Report vulnerabilities as described in [SECURITY.md](https://github.com/udondan/boarding-gate/blob/main/SECURITY.md). [CONTRIBUTING.md](https://github.com/udondan/boarding-gate/blob/main/CONTRIBUTING.md) describes the tests, the end-to-end tests and the rules for changes and commits.
