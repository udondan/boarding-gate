# Contributing

## Setup

There is no build step and no package manager. The tools CI uses are pinned in `mise.toml` (actionlint, bats, [qlty](https://docs.qlty.sh/cli/quickstart), ruby, shellcheck, zizmor), the gems for coverage in `Gemfile`:

```sh
mise install
bundle install
```

Install the git hooks so the fast checks of CI run before each commit:

```sh
mise run hooks
```

It symlinks every file of `.githooks/` into the git hooks directory shared by all worktrees. Run it again in the main checkout after a hook was added. Never bypass the hooks with `--no-verify`. The `pre-commit` hook runs:

- `shellcheck` over the scripts, as in `test.yml`,
- `qlty check --all`, and blocks the commit on a code smell that is new against `origin/main`, like CI,
- `actionlint` and `zizmor --offline`, when the commit changes `.github/`, `test/e2e/template/.github/` or `mise.toml`.

It needs [mise](https://mise.jdx.dev), `qlty` (from `mise install`) and [jq](https://jqlang.org/download/) on the `PATH`. The slow checks (tests with coverage, CodeQL) only run in CI.

## Tests

The tests run the real `wait.sh` against a fake GitHub API and never call GitHub:

- `test/bin/gh` is put first in `PATH` and answers `gh api` and `gh pr update-branch` from state files. A call it doesn't know fails the test, so a new API call in `wait.sh` needs a matching case in `test/bin/gh`.
- `test/lib/fake-sleep.bash` replaces `sleep` and `wait`, so the tests don't wait for real.

```sh
bats test/
bats test/wait.bats -f "takes the turn when it is free"   # -f is a regex on the test name
```

Every line of `wait.sh` is covered by the tests, and CI fails if one isn't. Check it locally:

```sh
bundle exec bashcov -- test/coverage.sh
test/check-coverage.sh
```

On macOS add `--bash-path "$(command -v bash)"` after `bashcov`, since bashcov defaults to `/bin/bash` 3.2. The report goes to `coverage/index.html`, and `test/check-coverage.sh` lists the lines that aren't covered. bashcov counts the first line of a command continued with a trailing `\` as never run, so avoid those in `wait.sh` and put long jq programs and fixed arguments into variables instead (like `queue_query` and `queue_args`).

## Lint

CI runs:

```sh
shellcheck -x wait.sh .githooks/pre-commit test/bin/gh test/lib/*.bash test/helpers.bash test/wait.bats test/coverage.sh test/check-coverage.sh test/e2e/*.sh test/e2e/scenarios/*.sh test/e2e/template/scripts/*.sh
actionlint
actionlint test/e2e/template/.github/workflows/*.yml
zizmor .
qlty check --all
qlty smells --upstream origin/main --no-snippets
```

actionlint also runs shellcheck over every `run:` block. qlty lints `wait.sh` with its plugins and reports code smells (complexity, duplication); CI fails a pull request that adds a new smell against main. The pre-commit hook runs the same qlty checks (see [Setup](#setup)).

## CI

`test.yml` runs on every pull request. Its first job waits for the turn with the reusable workflow of the same commit, so the action tests itself, and every other job waits for it. shellcheck and the tests only run if a pull request changes `wait.sh`, `action.yml`, `test/`, the Gemfiles, `mise.toml`, `codecov.yml`, `.simplecov` or `test.yml`. Add new files the tests depend on to the `changes` filter in `test.yml`.

CodeQL (`.github/workflows/codeql.yml`) analyzes the workflows and the action from `test.yml`, only when its `codeql-actions` filter matches. The `required` job covers it: a skipped analysis passes, and an analysis fails on an open alert of severity `error` or of security severity high or above. Fix such an alert, or dismiss a false positive on GitHub with its reason (for example "used in tests"): a dismissed alert no longer blocks. CodeQL has no shell analysis, and the repository has no Ruby code besides the Gemfile, so `actions` is the only language.

## End-to-end tests

`test/e2e/` runs the action for real in a throwaway public repository: parallel pull requests, auto-merge, rebases with a token, cancellation and commit statuses. A change of behavior that the bats tests can't show (API timing, auto-merge, rebases, cancellation) should get a scenario there.

They don't run on pull requests. All scenarios take about two hours, and they reset the test repository: they close its pull requests, cancel its runs and delete its branches. Run them only against a repository of your own (`E2E_REPO`), one run at a time. `test/e2e/README.md` describes the setup, the tokens and the scenarios. The workflow `e2e.yml` runs them by hand only, against `udondan/boarding-gate-e2e`.

## Documentation

`README.md` documents the behavior for users. When behavior changes, keep these in step in the same change:

- the README,
- the input descriptions in `action.yml`,
- the inputs of the reusable workflow `.github/workflows/boarding-gate.yml`,
- the header comment of `wait.sh`,
- the mermaid flow diagram under "How it works" in the README, which shows the main loop of `wait.sh` (every step, exit, wait condition and path, forks and `run-id` runs included),
- the sequence diagram under "Pull requests from forks", which shows how the run of a fork and the `workflow_run` run with `run-id` hand over the turn.

## Commits

Commit messages and pull request titles follow [Conventional Commits](https://www.conventionalcommits.org):

- `feat:` and `fix:` only for changes to the action itself (`action.yml`, `wait.sh`, the reusable workflow) that users get.
- `chore:` for tooling, CI, tests and development dependencies.
- `build(deps):` for updates of dependencies that ship to users, like an action the reusable workflow uses.
- `docs:` for documentation only.

Pull requests are merged by squash, with the pull request title as the commit message, so the title must be a conventional commit. `.github/workflows/pr-conventional-title.yml` checks the title.

## Releases

release-please builds `CHANGELOG.md` and the tags from the conventional commits on main, and the release workflow moves the major tag (like `v1`) that users reference. Every Monday `automerge-schedule.yml` updates the branch of the open release pull request and turns on auto-merge for it.
