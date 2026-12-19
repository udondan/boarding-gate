#!/usr/bin/env bats
# Tests of wait.sh against a fake GitHub API. Every test is run 100 of pull
# request 1, see setup in helpers.bash.
#
# Each test runs in its own subshell, so changing the environment in one test
# doesn't affect the others. Code for later runs is in single quotes on purpose.
# shellcheck disable=SC2030,SC2031,SC2016

load helpers

# Run 200 of pull request 2 holds lock 1 and is still running.
holder_running() {
  add_pr 2
  add_run 200 2 00:05
  hold_lock 1 200 2
}

# Run 200 of pull request 2 holds lock 1 and succeeded. Pull request 2 has
# auto-merge enabled.
holder_succeeded() {
  add_pr 2 "" true
  add_run 200 2 00:05 completed success
  hold_lock 1 200 2
}

# --- Taking the turn ---

@test "takes the turn when it is free" {
  run_wait
  assert_status 0
  assert_locks 1
  [ "$(lock_message 1)" = "boarding-gate: run 100, pull request 1" ]
  [ "$(head -n 1 "$FAKE_STATE/statuses.log")" = "pending|Waiting for the turn." ]
  assert_last_commit_status "success|Took the turn."
  [ "$(count_calls '^sleep')" -eq 0 ]
}

@test "the lock commit has the empty tree, not the tree of the run" {
  run_wait
  assert_status 0
  [ "$(count_calls '^POST git/commits .* tree=4b825dc642cb6eb9a060e54bf8d69288fbee4904$')" -eq 1 ]
  [ "$(count_calls '^GET git/commits/merge1$')" -eq 0 ]
}

@test "waits while the holder runs, then takes the next lock and removes the old one" {
  holder_running
  at_tick 2 'complete_run 200 failure'
  run_wait
  assert_status 0
  assert_output_contains "Position 1 of 1 (weight 0)"
  assert_output_contains "Turn held by run 200."
  assert_locks 2
  assert_holds 2
  # First in line, checks often.
  [ "$(count_calls '^sleep 30$')" -eq 2 ]
}

@test "a holder run that doesn't exist anymore releases the turn" {
  hold_lock 1 200 2
  run_wait
  assert_status 0
  assert_locks 2
  assert_holds 2
}

@test "an error reading the holder run keeps the turn held" {
  hold_lock 1 200 2
  fail_api 500 '^GET actions/runs/200$'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Turn held by run 200."
  assert_locks 1
}

@test "a holder run missing from the list of runs keeps the turn while it runs" {
  hold_lock 1 200 2
  # The run is only found when asked for directly, like a run the list missed.
  on_api '
    [ "$1 $2" = "GET actions/runs/200" ] || exit 0
    rm "$FAKE_STATE/hook"
    add_run 200 2 00:05'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Turn held by run 200."
  assert_locks 1
}

@test "retries when listing the runs fails" {
  fail_api 500 '^GET actions/workflows/test.yml/runs$'
  at_tick 1 'rm "$FAKE_STATE/fail"'
  run_wait
  assert_status 0
  assert_output_contains "Listing runs or locks failed, retrying."
  [ "$(count_calls '^sleep 30$')" -eq 1 ]
  assert_holds 1
}

@test "waits while this run is not in the list of active runs yet" {
  json_edit runs.json 'map(select(.id != 100))'
  at_tick 1 'add_run 100 1 00:10'
  run_wait
  assert_status 0
  assert_output_contains "This run is not in the list of active runs yet."
  grep -qF "pending|This run is not in the list of active runs yet." "$FAKE_STATE/statuses.log"
  assert_holds 1
}

@test "a re-run of the holder keeps the turn" {
  hold_lock 1 100 1
  run_wait
  assert_status 0
  assert_output_contains "This run already has the turn."
  assert_locks 1
  assert_last_commit_status "success|Took the turn."
}

@test "retries after another run created the same lock first" {
  on_api '
    [ "$1 $2" = "POST git/refs" ] || exit 0
    rm "$FAKE_STATE/hook"
    hold_lock 1 200'
  run_wait
  assert_status 0
  assert_output_contains "Could not take the turn, another run may have been faster."
  assert_locks 2
  assert_holds 2
}

@test "gives the lock back when a newer lock exists" {
  on_api '
    [ "$1 $2" = "POST git/refs" ] || exit 0
    rm "$FAKE_STATE/hook"
    add_run 200 "" 00:00
    hold_lock 2 200'
  at_tick 1 'complete_run 200 failure'
  run_wait
  assert_status 0
  assert_output_contains "Could not take the turn"
  [ "$(count_calls '^DELETE git/refs/boarding-gate/test.yml/1$')" -eq 1 ]
  assert_locks 3
  assert_holds 3
}

@test "fails at once when the token can't create the lock commit" {
  fail_api 403 '^POST git/commits$'
  fail_message "Resource not accessible by integration"
  run_wait
  assert_status 1
  assert_output_contains "Creating the lock commit failed: gh: Resource not accessible by integration (HTTP 403)"
  assert_output_contains "The token needs contents: write permission."
  [ "$(count_calls '^sleep')" -eq 0 ]
  assert_locks
  assert_last_commit_status "failure|Waiting for the turn failed, see the log."
}

@test "retries when creating the lock commit fails for another reason" {
  fail_api 502 '^POST git/commits$'
  at_tick 1 'rm "$FAKE_STATE/fail"'
  run_wait
  assert_status 0
  assert_output_contains "Creating the lock commit failed: gh: Fake failure (HTTP 502)"
  assert_output_contains "Could not take the turn, another run may have been faster."
  assert_holds 1
}

@test "retries when creating the lock commit hits a rate limit" {
  fail_api 403 '^POST git/commits$'
  fail_message "You have exceeded a secondary rate limit"
  at_tick 1 'rm "$FAKE_STATE/fail"'
  run_wait
  assert_status 0
  assert_output_contains "Creating the lock commit failed: gh: You have exceeded a secondary rate limit (HTTP 403)"
  assert_holds 1
}

@test "fails when the lock ref can't be created" {
  fail_api 403 '^POST git/refs$'
  fail_message "Resource not accessible by integration"
  run_wait
  assert_status 1
  assert_output_contains "The token needs contents: write permission."
  assert_last_commit_status "failure|Waiting for the turn failed, see the log."
}

@test "retries when creating the lock ref fails temporarily" {
  fail_api 502 '^POST git/refs$'
  fail_message "unexpected end of JSON input"
  at_tick 1 'rm "$FAKE_STATE/fail"'
  run_wait
  assert_status 0
  assert_output_contains "Creating lock ref refs/boarding-gate/$FAKE_WORKFLOW/1 failed: gh: unexpected end of JSON input (HTTP 502)"
  refute_output_contains "::error::"
  assert_holds 1
}

# --- Queue order ---

@test "runs that are not first in line check less often" {
  holder_running
  add_pr 3
  add_run 300 3 00:01
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
  [ "$(count_calls '^sleep 300$')" -eq 1 ]
}

@test "a run with a higher label weight goes first" {
  INPUT_LABEL_WEIGHTS=$'  prio = +5\n\nrenovate=-5  '
  add_pr 2 prio
  add_run 200 2 00:20
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_output_contains "runs/200 (weight 5)"
  assert_locks
}

@test "a run with a negative label weight goes last" {
  INPUT_LABEL_WEIGHTS="renovate=-5"
  set_pr 1 '.labels = [{name: "renovate"}]'
  add_pr 2
  add_run 200 2 00:20
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight -5)"
}

@test "the weights of all labels add up" {
  INPUT_LABEL_WEIGHTS=$'prio=5\nextra=2\nunused=100'
  add_pr 2 prio,extra,other
  add_run 200 2 00:20
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "runs/200 (weight 7)"
}

@test "runs with equal weight go by start time" {
  add_pr 2
  add_run 200 2 00:05
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
}

@test "a run that started later waits for this one" {
  add_pr 2
  add_run 200 2 00:20
  run_wait
  assert_status 0
  assert_holds 1
}

@test "only the newest run of a pull request is in the queue" {
  add_pr 2
  add_run 90 2 00:01
  add_run 95 2 00:02
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2"
  refute_output_contains "runs/90 "
}

@test "this run stays in the queue although its pull request has a newer run of the same commit" {
  add_run 110 1 00:11
  run_wait
  assert_status 0
  assert_holds 1
}

@test "fails when its pull request has a newer run of another commit" {
  add_run 110 1 00:11 in_progress "" head1b
  run_wait
  assert_status 1
  assert_output_contains "A newer commit of pull request #1 is tested in https://github.com/owner/repo/actions/runs/110."
  assert_locks
  assert_last_commit_status "failure|Outdated, a newer commit of #1 is tested."
}

@test "fails while waiting when its pull request gets a newer commit" {
  holder_running
  at_tick 1 'add_run 110 1 00:11 in_progress "" head1b'
  run_wait
  assert_status 1
  assert_output_contains "This commit is outdated."
  assert_locks 1
  [ "$(count_calls '^sleep')" -eq 1 ]
}

@test "an older run of another commit of its pull request doesn't stop this run" {
  add_run 90 1 00:01 in_progress "" head1a
  run_wait
  assert_status 0
  assert_holds 1
}

@test "a run that hasn't started is not in the queue" {
  add_pr 2
  add_run 90 2 00:01 queued
  add_pr 3
  add_run 95 3 00:02 waiting
  run_wait
  assert_status 0
  assert_holds 1
}

@test "a run that never started, of a closed pull request from a fork, doesn't block a push" {
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  echo '[]' >"$FAKE_STATE/runs.json"
  # The pull request is closed, so the run can't be matched to it.
  add_run 90 "" 00:01 queued
  set_run 90 '.event = "pull_request" | .head_repository.full_name = "someone/repo"'
  add_run 100 "" 00:10
  run_wait
  assert_status 0
  assert_holds 1
}

@test "a newer run that hasn't started still leaves out the older run of its pull request" {
  add_pr 2
  add_run 90 2 00:01
  add_run 95 2 00:02 queued
  run_wait
  assert_status 0
  assert_holds 1
}

@test "runs without a pull request have the no-pull-request-weight" {
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  export INPUT_NO_PR_WEIGHT=-1
  echo '[]' >"$FAKE_STATE/runs.json"
  add_run 100 "" 00:10
  add_pr 2
  add_run 200 2 00:20
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight -1)"
  # Without a pull request, the status is set on the commit of the run.
  [ "$(count_calls '^POST statuses/merge1 ')" -ge 1 ]
}

@test "the lock of a run without a pull request has no pull request number" {
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  echo '[]' >"$FAKE_STATE/runs.json"
  add_run 100 "" 00:10
  run_wait
  assert_status 0
  [ "$(lock_message 1)" = "boarding-gate: run 100" ]
}

@test "keeps the last known labels when listing the pull requests fails" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  holder_running
  add_pr 3 prio
  add_run 300 3 00:20
  at_tick 1 'fail_api 500 "^GET pulls$"; complete_run 200 failure'
  stop_at_tick 2
  run_wait
  assert_status 99
  assert_output_contains "Listing pull requests failed, using the last known labels."
  # Without the label, run 300 would be behind this run, which would take the turn.
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_locks 1
}

# --- Waiting for the holder's pull request to be merged ---

@test "keeps the turn held until the holder's pull request is merged" {
  holder_succeeded
  at_tick 2 'set_pr 2 ".state = \"closed\""'
  run_wait
  assert_status 0
  assert_output_contains "Run 200 completed, waiting for its pull request #2 to be merged."
  grep -qF "pending|Position 1 of 1 (weight 0). Waiting for #2 to be merged." "$FAKE_STATE/statuses.log"
  [ "$(count_calls '^sleep')" -eq 2 ]
  assert_holds 2
}

@test "doesn't wait for the merge when a new commit was pushed to the pull request" {
  holder_succeeded
  set_pr 2 '.head.sha = "head2b"'
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
  assert_holds 2
}

@test "doesn't wait for the merge when the pull request branch is behind" {
  holder_succeeded
  set_pr 2 '.mergeable_state = "behind"'
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
}

@test "doesn't wait for the merge when the holder failed" {
  add_pr 2 "" true
  add_run 200 2 00:05 completed failure
  hold_lock 1 200 2
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
}

@test "doesn't wait for the merge when a required check of the pull request failed" {
  holder_succeeded
  set_pr 2 '.mergeable_state = "blocked"'
  set_checks 2 '[{"name": "lint", "conclusion": "FAILURE", "isRequired": false},
    {"name": "test", "conclusion": "FAILURE", "isRequired": true},
    {"context": "ci/external", "state": "ERROR", "isRequired": true},
    {"name": "build", "conclusion": "SUCCESS", "isRequired": true}]'
  run_wait
  assert_status 0
  assert_output_contains "Required checks of #2 failed, it won't be merged: test, ci/external."
  [ "$(count_calls '^sleep')" -eq 0 ]
  assert_holds 2
}

@test "waits for the merge while required checks are pending or only other checks failed" {
  holder_succeeded
  set_pr 2 '.mergeable_state = "blocked"'
  set_checks 2 '[{"name": "lint", "conclusion": "FAILURE", "isRequired": false},
    {"name": "test", "conclusion": null, "isRequired": true},
    {"context": "ci/external", "state": "PENDING", "isRequired": true}]'
  at_tick 2 'set_pr 2 ".state = \"closed\""'
  run_wait
  assert_status 0
  [ "$(count_calls '^POST graphql')" -eq 2 ]
  [ "$(count_calls '^sleep')" -eq 2 ]
  assert_holds 2
}

@test "waits for the merge when the checks of the pull request can't be read" {
  holder_succeeded
  set_pr 2 '.mergeable_state = "blocked"'
  fail_api 403 '^POST graphql'
  at_tick 2 'set_pr 2 ".state = \"closed\""'
  run_wait
  assert_status 0
  [ "$(grep -c "::warning::Reading the checks of #2 failed" <<<"$output")" -eq 1 ]
  [ "$(count_calls '^sleep')" -eq 2 ]
  assert_holds 2
}

@test "stops waiting for the merge after merge-wait-minutes" {
  export INPUT_MERGE_WAIT=1
  holder_succeeded
  run_wait
  assert_status 0
  assert_output_contains "waiting for its pull request #2 to be merged"
  [ "$(count_calls '^sleep')" -eq 2 ]
  assert_holds 2
}

@test "keeps the turn held when reading the holder's pull request fails" {
  holder_succeeded
  fail_api 500 '^GET pulls/2$'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Reading pull request #2 failed, retrying."
  assert_locks 1
}

@test "merge-wait-minutes 0 doesn't wait for the merge" {
  export INPUT_MERGE_WAIT=0
  holder_succeeded
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
}

# --- Letting pull requests with a higher weight go first ---

@test "lets a pull request with a higher weight go first until its commit was tested" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio true
  at_tick 1 'add_run 300 3 00:20 completed failure'
  run_wait
  assert_status 0
  assert_output_contains "Letting pull requests with a higher weight go first, they are about to be tested: #3."
  grep -qF "pending|Position 1 of 1 (weight 0). Letting #3 go first." "$FAKE_STATE/statuses.log"
  [ "$(count_calls '^sleep')" -eq 1 ]
  assert_holds 1
}

@test "a pull request that was let go first takes its place in the queue once its run starts" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio true
  at_tick 1 'add_run 300 3 00:20'
  stop_at_tick 2
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_locks
}

@test "lets a pull request with a higher weight go first while its run hasn't started" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio true
  add_run 300 3 00:20 queued
  at_tick 1 'set_run 300 ".status = \"in_progress\""'
  stop_at_tick 2
  run_wait
  assert_status 99
  assert_output_contains "Letting pull requests with a higher weight go first, they are about to be tested: #3."
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_locks
}

@test "lets a pull request go first while its newest run hasn't started although an older run is in progress" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio true
  add_run 290 3 00:15 in_progress "" head3a
  add_run 300 3 00:20 queued
  at_tick 1 'set_run 300 ".status = \"in_progress\""'
  stop_at_tick 2
  run_wait
  assert_status 99
  assert_output_contains "Letting pull requests with a higher weight go first, they are about to be tested: #3."
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_locks
}

@test "stops letting a pull request whose run never starts go first after yield-to-pending-minutes" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_YIELD_MINUTES=1
  add_pr 3 prio true
  add_run 300 3 00:20 queued
  run_wait
  assert_status 0
  assert_output_contains "Letting pull requests with a higher weight go first"
  assert_holds 1
}

@test "keeps letting a pull request go first while its new run is not in the runs list yet" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio true
  at_tick 1 'add_run 300 3 00:20; set_run 300 ".unlisted = true"'
  at_tick 2 'set_run 300 "del(.unlisted)"'
  stop_at_tick 3
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
  [ "$(count_calls 'head_sha=head3')" -eq 2 ]
  assert_locks
}

@test "stops letting a pull request go first after yield-to-pending-minutes" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_YIELD_MINUTES=1
  add_pr 3 prio true
  run_wait
  assert_status 0
  assert_output_contains "they are about to be tested: #3."
  [ "$(count_calls '^sleep')" -eq 2 ]
  assert_holds 1
}

@test "doesn't let a tested pull request that is behind go first" {
  export INPUT_LABEL_WEIGHTS="prio=5" UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  set_behind head3 2
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
  [ "$(count_calls '^GET compare/')" -eq 0 ]
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-pending-branches rebases a tested pull request that is behind and lets it go first" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  set_behind head3 2
  at_tick 1 'set_pr 3 ".head.sha = \"head3b\""'
  at_tick 2 'add_run 301 3 00:20 completed success head3b'
  run_wait
  assert_status 0
  assert_output_contains "Pull request #3 was 2 commit(s) behind main and was rebased, letting its new commit go first."
  [ "$(count_calls '^PR update-branch 3 --rebase -R owner/repo token=update$')" -eq 1 ]
  grep -qF "pending|Position 1 of 1 (weight 0). Letting #3 go first." "$FAKE_STATE/statuses.log"
  [ "$(count_calls '^sleep')" -eq 2 ]
  assert_holds 1
}

@test "update-pending-branches rebases a tested pull request once it falls behind" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  # Pull request 4 keeps this run waiting until yield-to-pending-minutes.
  add_pr 4 prio true
  at_tick 1 'set_behind head3 1'
  run_wait
  assert_status 0
  # Compared again after queued-poll-interval, then rebased once.
  [ "$(count_calls '^GET compare/main...head3$')" -eq 2 ]
  [ "$(count_calls '^PR update-branch 3 --rebase -R owner/repo token=update$')" -eq 1 ]
  assert_holds 1
}

@test "update-pending-branches doesn't rebase a tested pull request that is up to date" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  run_wait
  assert_status 0
  [ "$(count_calls '^GET compare/main...head3$')" -eq 1 ]
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-pending-branches doesn't rebase branches of forks" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  set_pr 3 '.head.repo.full_name = "someone/repo"'
  add_run 300 3 00:05 completed failure
  set_behind head3 2
  run_wait
  assert_status 0
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-pending-branches doesn't let a pull request go first when rebasing it fails" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  set_behind head3 2
  fail_api 422 '^PR update-branch$'
  run_wait
  assert_status 0
  assert_output_contains "::warning::Pull request #3 is 2 commit(s) behind main and rebasing it failed:"
  [ "$(count_calls '^sleep')" -eq 0 ]
  assert_holds 1
}

@test "update-pending-branches doesn't let a pull request go first when comparing its branch fails" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  fail_api 500 '^GET compare/'
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
  assert_holds 1
}

@test "update-pending-branches is ignored without update-token" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  set_behind head3 2
  run_wait
  assert_status 0
  assert_output_contains "::warning::update-pending-branches needs update-token, not updating pending pull requests."
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

# This run is the run of a push to main, with update-behind-branches.
push_run() {
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  export GITHUB_EVENT_NAME=push GITHUB_REF_NAME=main
  export INPUT_UPDATE_BEHIND=true UPDATE_TOKEN=update
  echo '[]' >"$FAKE_STATE/runs.json"
  add_run 100 "" 00:10
}

@test "update-behind-branches rebases a pull request that passed and is behind, then waits" {
  push_run
  add_pr 3
  add_run 300 3 00:05 completed success
  set_behind head3 2
  run_wait
  assert_status 0
  assert_output_contains "::notice::Pull request #3 passed but was 2 commit(s) behind main and was rebased. The new commit starts a new run."
  [ "$(count_calls '^PR update-branch 3 --rebase -R owner/repo token=update$')" -eq 1 ]
  assert_holds 1
}

@test "update-behind-branches only rebases pull requests into the pushed branch whose newest run passed" {
  push_run
  # Up to date.
  add_pr 4
  add_run 400 4 00:01 completed success
  # Newest run failed.
  add_pr 5
  add_run 500 5 00:01 completed success
  add_run 501 5 00:02 completed failure head5
  # Run not started yet, and no run at all.
  add_pr 6
  add_run 600 6 00:03 queued
  add_pr 7
  # Draft, fork and another base branch.
  add_pr 8
  set_pr 8 '.draft = true'
  add_run 800 8 00:01 completed success
  add_pr 9
  set_pr 9 '.head.repo.full_name = "someone/repo"'
  add_run 900 9 00:01 completed success
  add_pr 10
  set_pr 10 '.base.ref = "develop"'
  add_run 1000 10 00:01 completed success
  for sha in head5 head6 head7 head8 head9 head10; do
    set_behind "$sha" 1
  done
  run_wait
  assert_status 0
  [ "$(count_calls '^GET compare/main...head4$')" -eq 1 ]
  [ "$(count_calls '^GET compare/')" -eq 1 ]
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-behind-branches warns when rebasing fails and goes on with the next pull request" {
  push_run
  add_pr 3
  add_run 300 3 00:05 completed success
  add_pr 4
  add_run 400 4 00:05 completed success
  set_behind head3 2
  set_behind head4 1
  fail_api 422 '^PR update-branch$'
  run_wait
  assert_status 0
  assert_output_contains "::warning::Pull request #3 is 2 commit(s) behind main and rebasing it failed:"
  assert_output_contains "::warning::Pull request #4 is 1 commit(s) behind main and rebasing it failed:"
  assert_holds 1
}

@test "update-behind-branches skips a pull request whose runs or branch can't be read" {
  push_run
  add_pr 3
  add_run 300 3 00:05 completed success
  set_behind head3 2
  fail_api 500 '^GET compare/'
  add_pr 4
  add_run 400 4 00:05 completed success
  set_behind head4 2
  fail_api 500 'head_sha=head4'
  run_wait
  assert_status 0
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-behind-branches warns and waits when listing pull requests fails" {
  push_run
  fail_api 500 '^GET pulls'
  run_wait
  assert_status 0
  assert_output_contains "::warning::Listing pull requests failed, not updating pull requests that are behind main."
  assert_holds 1
}

@test "update-behind-branches is ignored in runs of pull requests" {
  export INPUT_UPDATE_BEHIND=true
  add_pr 3
  add_run 300 3 00:05 completed success
  set_behind head3 2
  run_wait
  assert_status 0
  refute_output_contains "update-behind-branches"
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-behind-branches is off by default" {
  push_run
  unset INPUT_UPDATE_BEHIND
  add_pr 3
  add_run 300 3 00:05 completed success
  set_behind head3 2
  run_wait
  assert_status 0
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "update-behind-branches is ignored without update-token" {
  push_run
  export UPDATE_TOKEN=""
  add_pr 3
  add_run 300 3 00:05 completed success
  set_behind head3 2
  run_wait
  assert_status 0
  assert_output_contains "::warning::update-behind-branches needs update-token, not updating pull requests that are behind."
  [ "$(count_calls '^PR update-branch')" -eq 0 ]
  assert_holds 1
}

@test "doesn't let pull requests with the same weight go first" {
  add_pr 3 "" true
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
}

@test "doesn't let pull requests without auto-merge go first" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio false
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
}

@test "lets a pull request go first when the runs of its commit can't be listed" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  fail_api 500 'head_sha='
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "they are about to be tested: #3."
  assert_locks
}

@test "yield-to-pending-minutes 0 doesn't let pull requests go first" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_YIELD_MINUTES=0
  add_pr 3 prio true
  run_wait
  assert_status 0
  [ "$(count_calls '^sleep')" -eq 0 ]
}

# --- require-up-to-date ---

@test "require-up-to-date takes the turn when the branch is up to date" {
  export INPUT_REQUIRE_UP_TO_DATE=true
  run_wait
  assert_status 0
  assert_output_contains "Branch is up to date with main."
  assert_holds 1
}

@test "require-up-to-date fails when the branch is behind" {
  export INPUT_REQUIRE_UP_TO_DATE=true
  set_behind head1 3
  run_wait
  assert_status 1
  assert_output_contains "::error::Branch is 3 commit(s) behind main. Update the branch to run the tests."
  assert_last_commit_status "failure|Branch is 3 commit(s) behind main."
  [ "$(count_calls '^PR ')" -eq 0 ]
  assert_locks
}

@test "require-up-to-date fails when the branch falls behind while waiting" {
  export INPUT_REQUIRE_UP_TO_DATE=true INPUT_QUEUED_POLL_INTERVAL=60
  holder_running
  at_tick 1 'set_behind head1 1'
  run_wait
  assert_status 1
  assert_output_contains "Branch is 1 commit(s) behind main."
  assert_locks 1
}

@test "update-token rebases a branch that is behind and cancels the run" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "::notice::Branch was 3 commit(s) behind main and was rebased."
  [ "$(count_calls '^PR update-branch 1 --rebase -R owner/repo token=update$')" -eq 1 ]
  [ "$(count_calls '^CANCEL 100 token=token$')" -eq 1 ]
  [ "$(count_calls '^CANCEL 100 token=update$')" -eq 0 ]
  refute_output_contains "::warning::"
  assert_locks
}

@test "a rebased run is cancelled with update-token when the job may not cancel it" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  fail_api 403 '^POST actions/runs/100/cancel token=token$'
  stop_at_tick 1
  run_wait
  assert_status 99
  [ "$(count_calls '^CANCEL 100 token=update$')" -eq 1 ]
  assert_output_contains "Cancelled this run with update-token"
  refute_output_contains "::warning::"
}

@test "a rebased run that isn't cancelled fails after 5 minutes" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  fail_api 403 '^POST actions/runs/100/cancel$'
  run_wait
  assert_status 1
  assert_output_contains "::warning::Cancelling this run failed"
  assert_output_contains "The job needs actions: write permission to cancel it."
  [ "$(count_calls '^POST actions/runs/100/cancel$')" -eq 2 ]
  assert_output_contains "::error::This run wasn't cancelled within 5 minutes, failing instead."
  # 5 minutes of the default poll-interval of 30 seconds.
  [ "$(count_calls '^sleep 30$')" -eq 10 ]
  assert_last_commit_status "failure|Branch was behind main and was rebased. The new commit starts a new run."
  assert_locks
}

@test "a rebased run that is cancelled keeps the rebase in its commit status" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update FAKE_REAL_SLEEP=1
  set_behind head1 3
  env BASH_ENV="$FAKE_LIB/fake-sleep.bash" bash "$BATS_TEST_DIRNAME/../wait.sh" >"$FAKE_STATE/out" 2>&1 3>&- &
  local pid=$!
  until [ -s "$FAKE_STATE/ticks/sleep_pid" ]; do command sleep 0.1; done
  kill -TERM "$pid"
  status=0
  wait "$pid" || status=$?
  output=$(cat "$FAKE_STATE/out")
  kill "$(cat "$FAKE_STATE/ticks/sleep_pid")" 2>/dev/null || true
  assert_status 130
  assert_last_commit_status "error|Branch was behind main and was rebased. The new commit starts a new run."
}

@test "cancels the run of a pull request that was closed while it waited" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  set_pr 1 '.state = "closed"'
  fail_api 422 '^PR update-branch$'
  fail_message "GraphQL: Could not resolve head ref 'branch1'."
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "::notice::Pull request #1 was closed, nothing left to test."
  [ "$(count_calls '^CANCEL 100 token=token$')" -eq 1 ]
  [ "$(count_calls '^CANCEL 100 token=update$')" -eq 0 ]
  refute_output_contains "::error::"
}

@test "the run of a closed pull request is cancelled with update-token when the job may not cancel it" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  set_pr 1 '.state = "closed"'
  fail_api 422 '^PR update-branch$'
  fail_api 403 '^POST actions/runs/100/cancel token=token$'
  stop_at_tick 1
  run_wait
  assert_status 99
  [ "$(count_calls '^CANCEL 100 token=update$')" -eq 1 ]
  refute_output_contains "::error::"
}

@test "fails when the run of a closed pull request can't be cancelled" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  set_pr 1 '.state = "closed"'
  fail_api 422 '^PR update-branch$'
  fail_api 403 '^POST actions/runs/100/cancel$'
  run_wait
  assert_status 1
  assert_output_contains "::error::Cancelling this run failed, failing instead. The job needs actions: write permission to cancel it."
  assert_last_commit_status "failure|Pull request #1 was closed, nothing left to test."
}

@test "update-token doesn't touch branches of forks" {
  on_behalf_of_fork_run
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head3 3
  run_wait
  assert_status 1
  assert_output_contains "::notice::The branch is in another repository and can't be updated."
  assert_output_contains "::error::Branch is 3 commit(s) behind main."
  [ "$(count_calls '^PR ')" -eq 0 ]
}

@test "fails when rebasing the branch fails" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  fail_api 422 '^PR update-branch$'
  run_wait
  assert_status 1
  assert_output_contains "rebasing it failed"
}

@test "fails when the branch can't be compared right before taking the turn" {
  export INPUT_REQUIRE_UP_TO_DATE=true
  fail_api 500 '^GET compare/'
  run_wait
  assert_status 1
  assert_output_contains "Comparing with main failed, retrying later."
  assert_output_contains "::error::Comparing with main failed."
  assert_locks
}

@test "require-up-to-date is skipped for runs without a pull request" {
  export INPUT_REQUIRE_UP_TO_DATE=true PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  run_wait
  assert_status 0
  assert_output_contains "::notice::require-up-to-date only applies to pull_request events"
  [ "$(count_calls '^GET compare/')" -eq 0 ]
}

# --- Timeout and inputs ---

@test "fails after timeout-minutes" {
  export INPUT_TIMEOUT_MINUTES=1
  holder_running
  run_wait
  assert_status 1
  assert_output_contains "::error::Timed out after 1 minutes waiting for the turn."
  assert_last_commit_status "failure|Timed out after 1 minutes waiting for the turn."
  [ "$(count_calls '^sleep')" -eq 2 ]
}

@test "rejects an invalid no-pull-request-weight" {
  export INPUT_NO_PR_WEIGHT=abc
  run_wait
  assert_status 1
  assert_output_contains "::error::Invalid no-pull-request-weight: abc. Expected an integer."
}

@test "rejects an invalid label-weights line" {
  export INPUT_LABEL_WEIGHTS=$'prio=5\nrenovate'
  run_wait
  [ "$status" -ne 0 ]
  assert_output_contains "Invalid label-weights line: renovate. Expected label=weight."
  assert_locks
}

# --- Commit status ---

@test "the commit status is set on the head commit of the pull request" {
  run_wait
  assert_status 0
  [ "$(count_calls '^POST statuses/')" -eq "$(count_calls '^POST statuses/head1 ')" ]
}

@test "the commit status is only set when it changes" {
  holder_running
  at_tick 3 'complete_run 200 failure'
  run_wait
  assert_status 0
  diff - "$FAKE_STATE/statuses.log" <<'EOF'
pending|Waiting for the turn.
pending|Position 1 of 1 (weight 0). Turn held by #2.
success|Took the turn after 1 min.
EOF
}

@test "commit status descriptions are cut to 140 characters" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  for n in $(seq 10 49); do
    add_pr "$n" prio true
  done
  stop_at_tick 1
  run_wait
  assert_status 99
  letting=$(grep -F "Letting #10 #11 " "$FAKE_STATE/statuses.log")
  # "pending|" is 8 characters.
  [ "$((${#letting} - 8))" -eq 140 ]
}

@test "a failing commit status doesn't stop the waiting" {
  fail_api 403 '^POST statuses/'
  run_wait
  assert_status 0
  assert_output_contains "::warning::Setting commit status boarding-gate failed"
  assert_output_contains "The token needs statuses: write permission."
  [ "$(count_calls '^POST statuses/')" -eq 1 ]
  assert_holds 1
}

@test "a commit status rejected as invalid stops the updates without the permission hint" {
  fail_api 422 '^POST statuses/'
  run_wait
  assert_status 0
  assert_output_contains "failed, no longer updating it. gh: Fake failure (HTTP 422)"
  refute_output_contains "statuses: write"
  [ "$(count_calls '^POST statuses/')" -eq 1 ]
}

@test "a commit status failing with a server error is tried again" {
  holder_running
  fail_api 503 '^POST statuses/'
  # The pause before the second attempt is the first sleep.
  at_tick 1 'rm "$FAKE_STATE/fail"'
  stop_at_tick 2
  run_wait
  assert_status 99
  refute_output_contains "::warning::Setting commit status"
  # Twice the first status, then the place in line and the failure of the stopped run.
  [ "$(count_calls '^POST statuses/')" -eq 4 ]
  [ "$(head -1 "$FAKE_STATE/statuses.log")" = "pending|Waiting for the turn." ]
}

@test "a commit status failing twice keeps the updates for the next change" {
  fail_api 429 '^POST statuses/'
  at_tick 2 'rm "$FAKE_STATE/fail"'
  run_wait
  assert_status 0
  assert_output_contains "failed, trying again with the next update. gh: Fake failure (HTTP 429)"
  assert_last_commit_status "success|Took the turn."
}

@test "a signal while sleeping sets status error right away" {
  holder_running
  export INPUT_POLL_INTERVAL=60 FAKE_REAL_SLEEP=1
  env BASH_ENV="$FAKE_LIB/fake-sleep.bash" bash "$BATS_TEST_DIRNAME/../wait.sh" >"$FAKE_STATE/out" 2>&1 3>&- &
  local pid=$! started=$SECONDS
  until [ -s "$FAKE_STATE/ticks/sleep_pid" ]; do command sleep 0.1; done
  kill -TERM "$pid"
  status=0
  wait "$pid" || status=$?
  output=$(cat "$FAKE_STATE/out")
  kill "$(cat "$FAKE_STATE/ticks/sleep_pid")" 2>/dev/null || true
  assert_status 130
  [ $((SECONDS - started)) -lt 10 ] || { echo "took $((SECONDS - started))s"; return 1; }
  assert_last_commit_status "error|Cancelled while waiting for the turn."
}

@test "no commit status without status-context" {
  export INPUT_STATUS_CONTEXT=""
  run_wait
  assert_status 0
  [ "$(count_calls '^POST statuses/')" -eq 0 ]
}

# --- Pull requests from forks ---

# This run as a run of pull request 1 from a fork, with a read-only token.
this_run_is_fork() {
  export HEAD_REPO=someone/repo
  set_run 100 '.pull_requests = [] | .head_repository.full_name = "someone/repo"'
  set_pr 1 '.head.repo.full_name = "someone/repo"'
}

# Waits on behalf of run 300 of pull request 3 from a fork, like the
# workflow_run workflow does, whose event has no pull request.
on_behalf_of_fork_run() {
  export INPUT_RUN_ID=300 GITHUB_RUN_ID=900 GITHUB_EVENT_NAME=workflow_run GITHUB_SHA=main1
  export GITHUB_WORKFLOW_REF="owner/repo/.github/workflows/forks.yml@refs/heads/main"
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  add_pr 3
  fork_run 300 3 00:05
}

@test "a run of a pull request from a fork gets the weight of its pull request" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio
  fork_run 300 3 00:15
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_output_contains "runs/300 (weight 5)"
  assert_locks ""
}

@test "a pull_request_target run of a pull request from a fork gets the weight of its pull request" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio
  fork_run 300 3 00:15
  set_run 300 '.event = "pull_request_target"'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "runs/300 (weight 5)"
}

@test "run-id takes the turn on behalf of a pull_request_target run from a fork" {
  on_behalf_of_fork_run
  set_run 300 '.event = "pull_request_target"'
  run_wait
  assert_status 0
  assert_output_contains "Waiting for the turn on behalf of run 300 of pull request #3."
  [ "$(lock_message 1)" = "boarding-gate: run 300, pull request 3" ]
}

@test "a run from a fork fails when its pull request has a newer run of another commit" {
  this_run_is_fork
  set_pr 1 '.head.sha = "head1new"'
  fork_run 300 1 00:15 head1new
  run_wait
  assert_status 1
  assert_output_contains "::error::A newer commit of pull request #1 is tested in https://github.com/owner/repo/actions/runs/300."
}

@test "an older run from a fork is left out when its pull request has a newer run" {
  set_run 100 '.run_started_at = "2026-01-01T00:20:00Z"'
  add_pr 3
  set_pr 3 '.head.sha = "head3new"'
  fork_run 300 3 00:05 head3
  fork_run 301 3 00:10 head3new
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2"
  refute_output_contains "runs/300"
}

@test "a run from a fork isn't matched to a pull request of the same branch name in another repository" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio
  fork_run 300 3 00:15
  set_run 300 '.head_repository.full_name = "other/repo"'
  set_run 100 '.run_started_at = "2026-01-01T00:20:00Z"'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "runs/300 (weight 0)"
}

@test "a run from a fork branch with several open pull requests counts as without a pull request" {
  export INPUT_LABEL_WEIGHTS="prio=5"
  add_pr 3 prio
  add_pr 4 prio
  fork_run 300 3 00:15
  set_pr 4 '.head = {sha: "head3", ref: "branch3", repo: {full_name: "someone/repo"}} | .base.ref = "release"'
  set_run 100 '.run_started_at = "2026-01-01T00:20:00Z"'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "runs/300 (weight 0)"
}

@test "read-only doesn't rebase with update-token" {
  export INPUT_READ_ONLY=true INPUT_REQUIRE_UP_TO_DATE=true INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  set_behind head1 3
  run_wait
  assert_status 1
  assert_output_contains "::error::Branch is 3 commit(s) behind main."
  [ "$(count_calls '^PR ')" -eq 0 ]
}

@test "read-only doesn't warn about update-pending-branches without update-token" {
  export INPUT_READ_ONLY=true INPUT_UPDATE_PENDING=true
  at_tick 2 'hold_lock 1 100 1'
  run_wait
  assert_status 0
  refute_output_contains "update-pending-branches needs update-token"
}

@test "a run from a fork waits for another run to take the turn on its behalf" {
  this_run_is_fork
  at_tick 2 'hold_lock 1 100 1'
  run_wait
  assert_status 0
  assert_output_contains "The token is read-only"
  assert_output_contains "The turn is free, waiting for another run to take it on behalf of this run."
  assert_output_contains "This run already has the turn."
  [ "$(count_calls '^POST git/')" -eq 0 ]
  [ "$(count_calls '^POST statuses/')" -eq 0 ]
  [ "$(count_calls '^sleep 30$')" -eq 2 ]
}

@test "a run from a fork fails when no run takes the turn on its behalf" {
  this_run_is_fork
  run_wait
  assert_status 1
  assert_output_contains "::error::No run took the turn on behalf of this run within 5 minutes."
  [ "$(count_calls '^POST git/')" -eq 0 ]
}

@test "a run from a fork waits as usual while the turn is held" {
  this_run_is_fork
  holder_running
  at_tick 20 'complete_run 200 failure'
  at_tick 21 'hold_lock 2 100 1'
  run_wait
  assert_status 0
  assert_output_contains "Turn held by run 200."
  refute_output_contains "::error::"
}

@test "read-only false takes the turn for a run from a fork" {
  export INPUT_READ_ONLY=false
  this_run_is_fork
  run_wait
  assert_status 0
  assert_holds 1
}

@test "read-only true waits for another run to take the turn" {
  export INPUT_READ_ONLY=true
  at_tick 1 'hold_lock 1 100 1'
  run_wait
  assert_status 0
  [ "$(count_calls '^POST git/')" -eq 0 ]
}

@test "rejects an invalid read-only" {
  export INPUT_READ_ONLY=maybe
  run_wait
  assert_status 1
  assert_output_contains "::error::Invalid read-only: maybe."
}

@test "run-id takes the turn on behalf of a run from a fork" {
  on_behalf_of_fork_run
  run_wait
  assert_status 0
  assert_output_contains "Waiting for the turn on behalf of run 300 of pull request #3."
  assert_locks 1
  [ "$(lock_message 1)" = "boarding-gate: run 300, pull request 3" ]
  # The commit status of the fork run's commit, linked to the fork run.
  [ "$(count_calls '^POST statuses/head3 .*actions/runs/300$')" -eq 2 ]
  assert_last_commit_status "success|Took the turn."
}

@test "run-id ends when the run it waits for tests an outdated commit" {
  on_behalf_of_fork_run
  set_pr 3 '.head.sha = "head3new"'
  run_wait
  assert_status 0
  assert_output_contains "Run 300 tests an outdated commit of pull request #3, nothing to do."
  assert_locks ""
  [ "$(count_calls '^POST ')" -eq 0 ]
}

@test "run-id waits in the place of the run it waits for" {
  on_behalf_of_fork_run
  set_run 300 '.run_started_at = "2026-01-01T00:15:00Z"'
  stop_at_tick 1
  run_wait
  assert_status 99
  assert_output_contains "Position 2 of 2 (weight 0)"
  assert_locks ""
}

@test "run-id ends when the run it waits for already has the turn" {
  on_behalf_of_fork_run
  hold_lock 1 300 3
  run_wait
  assert_status 0
  assert_output_contains "Run 300 already has the turn."
  assert_locks 1
  # Started again for a later job of run 300: the status stays as it is.
  [ ! -s "$FAKE_STATE/statuses.log" ]
}

@test "run-id leaves the status alone when the run it waits for ended before it started" {
  on_behalf_of_fork_run
  holder_running
  complete_run 300
  run_wait
  assert_status 0
  assert_output_contains "Run 300 ended before it took the turn, nothing left to do."
  [ ! -s "$FAKE_STATE/statuses.log" ]
}

@test "run-id ends when the run it waits for ends" {
  on_behalf_of_fork_run
  holder_running
  at_tick 1 'complete_run 300 cancelled'
  run_wait
  assert_status 0
  assert_output_contains "Run 300 ended before it took the turn, nothing left to do."
  assert_last_commit_status "error|Run ended before it took the turn."
  assert_locks 1
}

@test "run-id of a run without a pull request" {
  export INPUT_RUN_ID=300 GITHUB_RUN_ID=900 GITHUB_EVENT_NAME=workflow_run
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  add_run 300 "" 00:05
  run_wait
  assert_status 0
  [ "$(lock_message 1)" = "boarding-gate: run 300" ]
}

@test "run-id reads a run of a workflow file with spaces in its name" {
  on_behalf_of_fork_run
  export INPUT_WORKFLOW=test.yml
  set_run 300 '.path = ".github/workflows/CI Checks.yml"'
  run_wait
  assert_status 0
  assert_output_contains "Waiting for the turn on behalf of run 300 of pull request #3."
  [ "$(count_calls '^POST statuses/head3 ')" -eq 2 ]
}

@test "run-id of a push run doesn't take the pull request of its branch" {
  export INPUT_RUN_ID=300 GITHUB_RUN_ID=900 GITHUB_EVENT_NAME=workflow_run
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  add_run 300 "" 00:05
  add_pr 3
  set_pr 3 '.head.ref = "branch300" | .head.sha = "head300"'
  run_wait
  assert_status 0
  [ "$(lock_message 1)" = "boarding-gate: run 300" ]
}

@test "run-id of a run that names its pull request" {
  export INPUT_RUN_ID=300 GITHUB_RUN_ID=900 GITHUB_EVENT_NAME=workflow_run
  export PR_NUMBER="" BASE_REF="" HEAD_SHA="" HEAD_REPO=""
  add_pr 3
  add_run 300 3 00:05
  run_wait
  assert_status 0
  [ "$(lock_message 1)" = "boarding-gate: run 300, pull request 3" ]
}

@test "run-id of a fork branch with several open pull requests takes the turn without a pull request" {
  on_behalf_of_fork_run
  add_pr 4
  set_pr 4 '.head = {sha: "head3", ref: "branch3", repo: {full_name: "someone/repo"}} | .base.ref = "release"'
  run_wait
  assert_status 0
  assert_output_contains "Waiting for the turn on behalf of run 300."
  [ "$(lock_message 1)" = "boarding-gate: run 300" ]
}

@test "rejects an invalid run-id" {
  export INPUT_RUN_ID=abc
  run_wait
  assert_status 1
  assert_output_contains "::error::Invalid run-id: abc."
}

@test "rejects read-only true with run-id" {
  on_behalf_of_fork_run
  export INPUT_READ_ONLY=true
  run_wait
  assert_status 1
  assert_output_contains "::error::read-only and run-id can't be combined"
}

@test "run-id fails when the run can't be read" {
  on_behalf_of_fork_run
  fail_api 404 '^GET actions/runs/300$'
  run_wait
  assert_status 1
  assert_output_contains "::error::Reading run 300 failed."
}

@test "run-id fails when the pull requests can't be listed" {
  on_behalf_of_fork_run
  fail_api 500 '^GET pulls$'
  run_wait
  assert_status 1
  assert_output_contains "::error::Listing pull requests failed."
}

@test "names the missing Workflows permission when rebasing the branch fails on a workflow change" {
  export INPUT_REQUIRE_UP_TO_DATE=true UPDATE_TOKEN=update
  set_behind head1 3
  fail_api 422 '^PR update-branch$'
  fail_message "refusing to allow a Personal Access Token to create or update workflow \`.github/workflows/test.yml\` without \`workflow\` scope"
  run_wait
  assert_status 1
  assert_output_contains "rebasing it failed"
  assert_output_contains "update-token needs the Workflows permission (read and write)"
}

@test "update-pending-branches names the missing Workflows permission when a rebase fails on a workflow change" {
  export INPUT_LABEL_WEIGHTS="prio=5" INPUT_UPDATE_PENDING=true UPDATE_TOKEN=update
  add_pr 3 prio true
  add_run 300 3 00:05 completed failure
  set_behind head3 2
  fail_api 422 '^PR update-branch$'
  fail_message "refusing to allow a GitHub App to create or update workflow \`.github/workflows/test.yml\` without \`workflows\` permission"
  run_wait
  assert_status 0
  assert_output_contains "::warning::Pull request #3 is 2 commit(s) behind main and rebasing it failed:"
  assert_output_contains "update-token needs the Workflows permission (read and write)"
  assert_holds 1
}

@test "update-behind-branches names the missing Workflows permission when a rebase fails on a workflow change" {
  push_run
  add_pr 3
  add_run 300 3 00:05 completed success
  set_behind head3 2
  fail_api 422 '^PR update-branch$'
  fail_message "refusing to allow a Personal Access Token to create or update workflow \`.github/workflows/test.yml\` without \`workflow\` scope"
  run_wait
  assert_status 0
  assert_output_contains "::warning::Pull request #3 is 2 commit(s) behind main and rebasing it failed:"
  assert_output_contains "update-token needs the Workflows permission (read and write)"
  assert_holds 1
}
