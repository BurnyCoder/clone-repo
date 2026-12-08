#!/usr/bin/env bats
# test/replay.bats: a full run against real local git repos (source/ -> dest.git) with the fake gh.

source "$BATS_TEST_DIRNAME/helpers.bash"   # plain source: also works with C:/ paths when run via npm on Windows

# make_source: two merged PRs, plus a branch that still exists and a tag, so mirroring is checked too.
make_source() {
  make_pr 1 feat/a
  make_pr 2 feat/b
  src branch -q keep-me
  src tag v1.0
}

@test "full run copies every ref and replays PRs in number order as merged" {
  make_source
  run_clone
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ALL CHECKS PASSED"* ]]
  # Destination refs are exactly the source refs (same SHAs, no leftover PR branches).
  [ "$(refs "$DEST_GIT_URL")" = "$(refs "$SOURCE_GIT_URL")" ]
  # PRs were created as #1, #2 from the original head branches into main.
  [ "$(cut -f1-3 "$STUB_DIR/created.tsv")" = "$(printf '1\tfeat/a\tmain\n2\tfeat/b\tmain')" ]
  # Each PR's head is now in main (so GitHub would show MERGED) and the destination has the repo settings.
  [ "$(calls '^repo create dst-owner/project --private ')" -eq 1 ]
  [ "$(calls '^repo edit dst-owner/project --default-branch main')" -eq 1 ]
  [ "$(calls '^label clone src-owner/project --repo dst-owner/project --force')" -eq 1 ]
}

@test "PR comments are copied, in order, to the replayed PR" {
  make_pr 1 feat/a
  make_pr 2 feat/b
  printf '%s\n' '{"body":"> Originally posted by @alice on 2026-01-01T00:00:00Z\n\nfirst"}' \
    '{"body":"> Originally posted by @bob on 2026-01-02T00:00:00Z\n\nsecond"}' > "$STUB_DIR/comments_1.jsonl"
  run_clone
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR #1: copied 2 comments"* ]]
  [ "$(calls '^api repos/dst-owner/project/issues/1/comments --input -')" -eq 2 ]
  [ "$(calls '^api repos/dst-owner/project/issues/2/comments')" -eq 0 ]   # PR 2 had none, so nothing is posted
  [ "$(grep -c . "$STUB_DIR/posted_comments.log")" -eq 2 ]
  [ "$(grep -n -o -E 'first|second' "$STUB_DIR/posted_comments.log" | tr '\n' ' ')" = "1:first 2:second " ]
}

@test "a second run syncs: copied PRs are skipped, new ones replayed" {
  make_pr 1 feat/a
  run_clone
  [ "$status" -eq 0 ]
  make_pr 2 feat/b
  run_clone
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR #1 already in dst-owner/project, skipping"* ]]
  [[ "$output" == *"exists: keeping its settings"* ]]
  [ "$(calls '^repo edit dst-owner/project --description')" -eq 1 ]          # settings only when created
  [ "$(calls '^label clone src-owner/project --repo dst-owner/project$')" -eq 1 ]   # then only adds labels
  [ "$(calls '^repo create')" -eq 1 ]
  [ "$(wc -l < "$STUB_DIR/created.tsv")" -eq 2 ]
  [ "$(refs "$DEST_GIT_URL")" = "$(refs "$SOURCE_GIT_URL")" ]
}

@test "an empty source makes an empty copy, and the sync that brings its first commits sets the default branch" {
  rm -rf "$SOURCE_GIT_URL"; git init -q -b main "$SOURCE_GIT_URL"   # no commits, like a just-created GitHub repo
  run_clone
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"has no commits yet"* ]]
  [[ "$output" == *"ALL CHECKS PASSED"* ]]
  [ -z "$(refs "$DEST_GIT_URL")" ]
  [ "$(calls '--default-branch')" -eq 0 ]   # GitHub refuses a default branch on an empty repo (HTTP 422)
  # Later the source gets its first commits. The copy is no longer new, but it had no branches, so the
  # source's default branch is set now rather than left to whichever branch GitHub saw first.
  src commit -q --allow-empty -m "Initial commit"
  src branch -q a-feature
  run_clone
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(refs "$DEST_GIT_URL")" = "$(refs "$SOURCE_GIT_URL")" ]
  [ "$(calls '^repo edit dst-owner/project --default-branch main')" -eq 1 ]
}

@test "the destination visibility comes from DEST_VISIBILITY" {
  make_pr 1 feat/a
  export DEST_VISIBILITY=public
  run_clone
  [ "$status" -eq 0 ]
  [ "$(calls '^repo create dst-owner/project --public ')" -eq 1 ]
}

@test "secrets are set from SECRETS_ENV_FILE with gh's dotenv import" {
  make_pr 1 feat/a
  echo "API_TOKEN=x" > "$BATS_TEST_TMPDIR/ci.secrets.env"
  export SECRETS_ENV_FILE="$BATS_TEST_TMPDIR/ci.secrets.env"
  run_clone
  [ "$status" -eq 0 ]
  [ "$(calls "^secret set --env-file $SECRETS_ENV_FILE --repo dst-owner/project")" -eq 1 ]
}

@test "verify warns about secrets missing in the destination" {
  make_pr 1 feat/a
  printf 'A\nB\n' > "$STUB_DIR/source_secrets"; echo A > "$STUB_DIR/dest_secrets"
  run_clone
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN secrets missing in destination: B"* ]]
}

@test "verify fails when the destination refs differ" {
  make_source
  run_clone
  [ "$status" -eq 0 ]
  git -C "$DEST_GIT_URL" branch -q -D keep-me
  run_clone verify
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL refs"* ]]
}

@test "squash-merged PRs are replayed from refs/pull/N/head, closed with the merge SHA, and skipped on re-sync" {
  make_pr 1 feat/a
  make_pr 2 feat/b squash
  make_pr 3 feat/c
  printf '%s\n' '{"body":"> Originally posted by @alice on 2026-01-01T00:00:00Z\n\nsquash comment"}' > "$STUB_DIR/comments_2.jsonl"
  merge2="$(awk -F'\t' '$1 == 2 {print $2}' "$STUB_DIR/prs.tsv")"
  run_clone
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ALL CHECKS PASSED"* ]]
  [ "$(refs "$DEST_GIT_URL")" = "$(refs "$SOURCE_GIT_URL")" ]
  [ "$(cut -f1-3 "$STUB_DIR/created.tsv")" = "$(printf '1\tfeat/a\tmain\n2\tfeat/b\tmain\n3\tfeat/c\tmain')" ]
  [ "$(calls '^api -X PATCH repos/dst-owner/project/pulls/2 -f state=closed$')" -eq 1 ]
  [ "$(calls '^pr view 2 --repo dst-owner/project')" -eq 0 ]
  [ "$(calls '^api repos/dst-owner/project/issues/2/comments --input -')" -eq 1 ]
  grep -q "_Merged in original repository by squash/rebase as ${merge2}_" "$STUB_DIR/patched_bodies.log"
  # Re-running sync skips the closed squash PR too instead of opening a duplicate.
  run_clone
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR #2 already in dst-owner/project, skipping"* ]]
  [ "$(wc -l < "$STUB_DIR/created.tsv")" -eq 3 ]
}

@test "multi-commit rebase-merged PRs are replayed against the pre-merge base and keep exact commit SHAs" {
  make_pr 1 feat/a
  make_pr 2 feat/b rebase
  make_pr 3 feat/c
  merge2="$(awk -F'\t' '$1 == 2 {print $2}' "$STUB_DIR/prs.tsv")"
  run_clone
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ALL CHECKS PASSED"* ]]
  [ "$(refs "$DEST_GIT_URL")" = "$(refs "$SOURCE_GIT_URL")" ]
  [ "$(calls '^api -X PATCH repos/dst-owner/project/pulls/2 -f state=closed$')" -eq 1 ]
  grep -q "_Merged in original repository by squash/rebase as ${merge2}_" "$STUB_DIR/patched_bodies.log"
  run_clone
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR #2 already in dst-owner/project, skipping"* ]]
  [ "$(wc -l < "$STUB_DIR/created.tsv")" -eq 3 ]
}

@test "verify matches squash/rebase PRs as CLOSED and rejects a closed regular merge PR" {
  make_pr 1 feat/a
  make_pr 2 feat/b squash
  run_clone
  [ "$status" -eq 0 ]
  IFS=$'\t' read -r _ m1 h1 _ _ _ < <(awk -F'\t' '$1 == 1' "$STUB_DIR/prs.tsv")
  IFS=$'\t' read -r _ m2 h2 _ _ _ < <(awk -F'\t' '$1 == 2' "$STUB_DIR/prs.tsv")
  printf '%s\t1\tPR 1\tMERGED\tfeat/a\t%s\tmain\tfalse\t0\t"Body 1"\n%s\t2\tPR 2\tMERGED\tfeat/b\t%s\tmain\tfalse\t0\t"Body 2"\n' \
    "$m1" "$h1" "$m2" "$h2" > "$STUB_DIR/vprs_source"
  printf '%s\t1\tPR 1\tMERGED\tfeat/a\t%s\tmain\tfalse\t0\t"Body 1"\n%s\t2\tPR 2\tCLOSED\tfeat/b\t%s\tmain\tfalse\t0\t"Body 2"\n' \
    "$m1" "$h1" "$m2" "$h2" > "$STUB_DIR/vprs_dest"
  run_clone verify
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS prs"* ]]
  [[ "$output" == *"squash/rebase PRs copied as CLOSED"*"#2"* ]]
  # A regular merge PR copied as CLOSED must fail verify.
  printf '%s\t1\tPR 1\tCLOSED\tfeat/a\t%s\tmain\tfalse\t0\t"Body 1"\n%s\t2\tPR 2\tCLOSED\tfeat/b\t%s\tmain\tfalse\t0\t"Body 2"\n' \
    "$m1" "$h1" "$m2" "$h2" > "$STUB_DIR/vprs_dest"
  run_clone verify
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL prs"* ]]
}
