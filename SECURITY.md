# Security

## Reporting a vulnerability

Please report vulnerabilities privately through [GitHub security advisories](https://github.com/udondan/boarding-gate/security/advisories/new), not in a public issue.

## Scope

boarding-gate is a composite GitHub Action. `action.yml` runs `wait.sh`, which talks to the GitHub API of the repository it runs in with `gh` and `jq`. It never checks out or runs the code of a pull request, and it sends nothing to other services.

It uses two tokens:

- `token` (default `github.token`) needs `actions: write`, `contents: write` and `pull-requests: read`, and `statuses: write` for the optional commit status. With it, the action reads workflow runs, pull requests and their labels, creates lock commits and lock refs under `refs/boarding-gate/<workflow>/<n>`, deletes older lock refs, sets the commit status and cancels its own run after rebasing its branch, or when the rebase fails because its pull request was closed. It never cancels another run. `actions: read` is enough for everything but the cancelling.
- `update-token` is optional and must be a personal access token or a GitHub App token, because pushes made with `github.token` start no runs. With `contents: write` and `pull-requests: write`, the action rebases pull request branches that are behind (`gh pr update-branch --rebase`). This force-pushes those branches. It needs no Actions permission: it is only used to cancel the own run if `token` can't. Without `update-token`, the action never writes to a branch.

Rebases are limited to branches of the same repository: branches of forks are never updated, and `update-behind-branches` leaves drafts alone. A run of a pull request from a fork (`read-only: auto`) never writes, not even with `update-token`. The workflow for forks runs on `workflow_run` with a writable token, but it only waits and takes the turn on behalf of the fork's run. It never checks out the code of the pull request.

The lock commits name the run id and the pull request number. The lock refs, the commit statuses and the log are visible to everyone who can read the repository.

The jobs of the calling workflow are not part of the action. On `pull_request_target` and `workflow_run`, the jobs after the wait run with the secrets and a writable token, and must not run the code of a pull request. A self-hosted runner that is reused can keep the code of a fork and expose the credentials of later jobs. The README describes both under "Pull requests from forks" and "pull_request_target".
