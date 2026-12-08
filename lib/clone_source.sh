# lib/clone_source.sh: phase 2. Bare clone of the source into $WORK_DIR/src.git, plus PR head refs.
# Global context: GitHub's documented way to duplicate a repo is a bare clone plus `git push --mirror`
# (https://docs.github.com/en/repositories/creating-and-managing-repositories/duplicating-a-repository).
# A bare clone holds every branch and tag but skips GitHub's read-only refs/pull/*/head. Fetching those
# into refs/source-pr/* (outside refs/heads and refs/tags, so sync_refs never pushes them) gives
# check_merges and replay_prs the original PR heads for squash and rebase merges.

# clone_source: fresh bare clone every run, so a sync always starts from the source's current state.
clone_source() {
  log "== clone_source: $SOURCE_REPO -> $WORK_DIR/src.git"
  rm -rf "$WORK_DIR/src.git"
  run_logged "${GIT[@]}" clone --bare "$SOURCE_GIT_URL" "$WORK_DIR/src.git"   # https://git-scm.com/docs/git-clone#Documentation/git-clone.txt---bare
  # Fetch PR head refs for squash/rebase replays; --no-tags keeps stray tags out of refs/tags.
  # https://git-scm.com/docs/git-fetch
  run_logged "${GIT[@]}" -C "$WORK_DIR/src.git" fetch --no-tags "$SOURCE_GIT_URL" '+refs/pull/*/head:refs/source-pr/*'
}
