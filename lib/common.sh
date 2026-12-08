# lib/common.sh: helpers every phase uses (logging, git with gh credentials, ref pushes, merge polling).
# Global context: sourced by clone-repo.sh before the phase files. Nothing runs at source time except
# defining the GIT array. Config values ($WORK_DIR, $DEST_GIT_URL, $LOG...) come from lib/config.sh.

# log MSG...: print one timestamped line to the terminal and append it to this run's log file.
# `tee -a` writes to both at once (https://www.gnu.org/software/coreutils/manual/html_node/tee-invocation.html).
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG:-/dev/null}"; }

# die MSG...: log an error and stop the whole run (exit works because phases run in the main shell).
die() { log "ERROR: $*" >&2; exit 1; }

# run_logged CMD...: run a command and log each line it prints, with timestamps. Under `set -o pipefail`
# (set in clone-repo.sh) the pipeline fails when CMD fails, so `set -e` still stops the run.
# Source: https://www.gnu.org/software/bash/manual/bash.html#Pipelines
run_logged() { "$@" 2>&1 | while IFS= read -r line; do log "  $line"; done; }

# GIT: git that uses gh's token for github.com, for this process only. The first, empty credential.helper
# resets the helper list (https://git-scm.com/docs/gitcredentials#_custom_helpers). The second makes gh the
# helper (https://cli.github.com/manual/gh_auth_git-credential). gh's token has the `workflow` scope that
# GitHub requires to push commits touching .github/workflows. Global git config is never modified.
GIT=(git -c credential.helper= -c 'credential.helper=!gh auth git-credential')

# srcgit ARGS...: git inside the bare clone of the source made by clone_source.
srcgit() { git -C "$WORK_DIR/src.git" "$@"; }

# fetch_dest: copy the destination's branches and tags into the bare clone as refs/dest/heads/* and
# refs/dest/tags/*, so destination commits can be compared with the source's locally. --prune drops
# snapshot refs the destination no longer has; --no-tags keeps destination tags out of the source's
# refs/tags (https://git-scm.com/docs/git-fetch). An empty destination simply has nothing to fetch.
fetch_dest() {
  run_logged "${GIT[@]}" -C "$WORK_DIR/src.git" fetch --prune --no-tags "$DEST_GIT_URL" \
    '+refs/heads/*:refs/dest/heads/*' '+refs/tags/*:refs/dest/tags/*'
}

# dest_tip REF: the destination's object for REF (refs/heads/x or refs/tags/x) in the last fetch_dest, or "".
dest_tip() { srcgit rev-parse -q --verify "refs/dest/${1#refs/}" || true; }

# from_source SHA: true when a source branch, tag or fetched PR head contains SHA, i.e. it is the source's
# own history. A destination commit that isn't is work done only in the destination, which clone-repo never removes.
# https://git-scm.com/docs/git-for-each-ref (--contains)
from_source() { [ -n "$(srcgit for-each-ref --contains "$1" --count=1 refs/heads refs/tags refs/source-pr 2>/dev/null)" ]; }

# ref_state SHA REF: how the destination's REF compares with the source's SHA for it.
#   same      the destination has SHA
#   missing   the destination has no REF
#   behind    the destination has source history only, so moving it to SHA loses nothing
#   ahead     the destination added its own commits on top of SHA: kept, nothing to copy
#   diverged  both repos changed it: kept, a person has to merge them
ref_state() {
  local tip; tip="$(dest_tip "$2")"
  if [ "$tip" = "$1" ]; then echo same
  elif [ -z "$tip" ]; then echo missing
  elif from_source "$tip"; then echo behind
  elif srcgit merge-base --is-ancestor "$1" "$tip"; then echo ahead   # https://git-scm.com/docs/git-merge-base
  else echo diverged; fi
}

# lease REF: the push option that lets a push change REF only if the destination still has what the last
# fetch_dest saw there (an empty value: only if it still has no such ref). So a commit someone pushes to the
# destination during a sync is never overwritten: git rejects the push ("stale info") and the run stops.
# A refspec starting with '+' would force the ref despite a stale lease (tested with git 2.56), so none is used.
# https://git-scm.com/docs/git-push (--force-with-lease=<refname>:<expect>)
lease() { printf -- '--force-with-lease=%s:%s' "$1" "$(dest_tip "$1")"; }

# push_ref SHA BRANCH: point BRANCH in the destination at commit SHA (an empty SHA deletes BRANCH).
# replay_prs deliberately moves the base branch to a past commit before each PR is opened, which the lease
# allows. A branch holding destination-only commits is refused before anything is pushed.
# Refspec syntax <src>:<dst>, see <refspec> in https://git-scm.com/docs/git-push
push_ref() {
  case "$(ref_state "$1" "refs/heads/$2")" in ahead|diverged)
    die "$DEST_REPO's $2 has commits $SOURCE_REPO doesn't, so both repos changed it. Merge one into the other, then sync again" ;;
  esac
  run_logged "${GIT[@]}" -C "$WORK_DIR/src.git" push "$(lease "refs/heads/$2")" "$DEST_GIT_URL" "$1:refs/heads/$2"
  # Keep the snapshot in step with what was pushed, so the next lease on this branch expects it.
  if [ -n "$1" ]; then srcgit update-ref "refs/dest/heads/$2" "$1"; else srcgit update-ref -d "refs/dest/heads/$2"; fi
}

# Footer format appended to copied PR bodies when renumbered and/or squash/rebase-merged.
# Shared by replay_prs (writing and matching copies) and verify (stripping and matching copies).
# jq regexes run inside gh's built-in jq (https://cli.github.com/manual/gh_help_formatting).
SQUASH_NOTE_PREFIX='_Merged in original repository by squash/rebase as '
SQUASH_SHA_JQ='[(.body // "") | capture("\r?\n\r?\n---\r?\n(?:_Copied from [^\r\n]*_\r?\n)?'"$SQUASH_NOTE_PREFIX"'(?<sha>[0-9a-f]{40})_$").sha] | first // "-"'
STRIP_FOOTER_JQ='sub("\r?\n\r?\n---\r?\n(?:_Copied from [^\r\n]*_\r?\n'"$SQUASH_NOTE_PREFIX"'[0-9a-f]{40}_|_Copied from [^\r\n]*_|'"$SQUASH_NOTE_PREFIX"'[0-9a-f]{40}_)$"; "")'

# merged_prs_tsv: write the source's merged PRs to $MERGED_PRS, lowest number first, one per line as
# tab-separated "number merge-SHA head-SHA head-branch base-branch base-SHA". gh's --jq is a built-in jq
# (https://cli.github.com/manual/gh_help_formatting). Fields: https://cli.github.com/manual/gh_pr_list
# Callers read the file instead of a `< <(...)` process substitution, because bash ignores that
# command's exit status. A failed query has to stop the run, not look like "no PRs".
merged_prs_tsv() {
  MERGED_PRS="$WORK_DIR/merged_prs.tsv"
  gh pr list --repo "$SOURCE_REPO" --state merged --limit 1000 \
    --json number,mergeCommit,headRefOid,headRefName,baseRefName,baseRefOid \
    --jq 'sort_by(.number)[] | [.number, .mergeCommit.oid, .headRefOid, .headRefName, .baseRefName, (.baseRefOid // "")] | @tsv' > "$MERGED_PRS"
}

# pr_kind MERGE HEAD: classify how a merged source PR landed in $WORK_DIR/src.git:
#   merge        regular merge commit (MERGE^2 == HEAD); GitHub marks the replay MERGED
#   squash       squash or rebase merge (HEAD is not an ancestor of MERGE); replayed and closed with a note
#   unsupported  MERGE or HEAD is missing from the clone, or HEAD is already an ancestor of MERGE without
#                a merge commit (for example a local fast-forward push)
# https://git-scm.com/docs/gitrevisions (^2), https://git-scm.com/docs/git-merge-base (--is-ancestor)
pr_kind() {
  local merge="$1" head="$2"
  from_source "$merge" && from_source "$head" || { echo unsupported; return 0; }
  if [ "$(srcgit rev-parse -q --verify "$merge^2" 2>/dev/null || true)" = "$head" ]; then echo merge
  elif ! srcgit merge-base --is-ancestor "$head" "$merge" 2>/dev/null; then echo squash
  else echo unsupported; fi
}

# pr_base MERGE HEAD BASE_OID: print the pre-merge base commit to point the base branch at before opening
# the PR, or fail (return 1) when none is valid. Regular merges always use MERGE^1. Squash and rebase
# merges prefer BASE_OID when it is a strict ancestor of MERGE and does not already contain HEAD (for a
# multi-commit rebase, MERGE^1 is the second-to-last rebased commit, whereas BASE_OID is the base before
# the whole sequence), falling back to MERGE^1 otherwise.
pr_base() {
  local merge="$1" head="$2" base_oid="${3:-}" cand
  if [ "$(pr_kind "$merge" "$head")" = merge ]; then
    srcgit rev-parse -q --verify "$merge^1" 2>/dev/null
    return $?
  fi
  for cand in "$base_oid" "$(srcgit rev-parse -q --verify "$merge^1" 2>/dev/null || true)"; do
    [ -n "$cand" ] || continue
    [ "$cand" != "$merge" ] || continue
    srcgit cat-file -e "$cand^{commit}" 2>/dev/null || continue
    srcgit merge-base --is-ancestor "$cand" "$merge" 2>/dev/null || continue
    ! srcgit merge-base --is-ancestor "$head" "$cand" 2>/dev/null || continue
    echo "$cand"; return 0
  done
  return 1
}

# wait_merged N: poll the destination until PR N shows MERGED. GitHub marks it merged by itself, shortly
# after the push that makes the head reachable from the base (https://man.archlinux.org/man/hub-merge.1.en).
# $SECONDS is bash's built-in seconds counter (https://www.gnu.org/software/bash/manual/bash.html#index-SECONDS).
wait_merged() {
  local deadline=$((SECONDS + MERGE_TIMEOUT_SECONDS)) state
  while :; do
    state="$(gh pr view "$1" --repo "$DEST_REPO" --json state --jq .state)"
    [ "$state" = MERGED ] && { log "PR #$1 is MERGED"; return 0; }
    [ "$SECONDS" -lt "$deadline" ] || die "PR #$1 not marked merged after ${MERGE_TIMEOUT_SECONDS}s (state=$state)"
    sleep "$POLL_SECONDS"
  done
}
