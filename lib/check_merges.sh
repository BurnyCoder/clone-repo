# lib/check_merges.sh: phase 3. Every merged PR must have the commits needed to replay it.
# Global context: regular merge commits (MERGE^2 == HEAD) replay as MERGED when replay_prs pushes MERGE.
# Squash and rebase merges make new commits that don't contain HEAD
# (https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/incorporating-changes-from-a-pull-request/about-pull-request-merges),
# so replay_prs opens them from refs/pull/N/head against the pre-merge base, pushes the real squash or
# rebased commit(s), and closes them with a footer naming the merge SHA. Any PR whose commits or base
# can't be resolved is refused here before the destination is created.

# check_merges: verify every merged PR can be replayed (merge commit or squash/rebase), or stop.
check_merges() {
  log "== check_merges: can every merged PR be replayed?"
  local n merge head base_oid kind bad="" squashed=""
  merged_prs_tsv
  while IFS=$'\t' read -r n merge head _ _ base_oid; do
    kind="$(pr_kind "$merge" "$head")"
    if [ "$kind" = unsupported ] || ! pr_base "$merge" "$head" "$base_oid" > /dev/null; then
      bad+=" #$n"
    elif [ "$kind" = squash ]; then
      squashed+=" #$n"
    fi
  done < "$MERGED_PRS"
  [ -z "$bad" ] || die "not supported yet:$bad missing merge/head commit or unsupported merge type. See docs/roadmap.md"
  [ -z "$squashed" ] || log "INFO squash/rebase PRs will be replayed as CLOSED with a note naming their merge SHA:$squashed"
  log "check_merges: OK"
}
