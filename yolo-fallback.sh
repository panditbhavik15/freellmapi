#!/usr/bin/env bash
#
# yolo-fallback.sh - GitHub "YOLO" fallback: invite a second account as a
# collaborator, open a PR, request a review from it, then merge immediately
# without waiting for that review.
#
# Usage: bash yolo-fallback.sh <second-account> [--wait-seconds N]
#
# The second account must be one you can log into: the invite has to be
# accepted before GitHub allows it to be requested as a reviewer.
# Requires bash, git and curl; uses the token Git Credential Manager stored
# for this repo.

set -uo pipefail

OWNER="panditbhavik15"
REPO="freellmapi"
API="https://api.github.com"
MARKER="<!-- yolo-fallback: review requested, merged unreviewed -->"
WAIT_SECONDS=600

info() { printf '   %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
}

SECOND=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --wait-seconds) WAIT_SECONDS="${2:-}"; shift 2 ;;
    -*) die "unknown option: $1" ;;
    *)  SECOND="$1"; shift ;;
  esac
done

[[ -n "$SECOND" ]] || { usage; die "missing <second-account>"; }
[[ "${SECOND,,}" != "${OWNER,,}" ]] || die "that is the repo owner; GitHub forbids self-review requests"
[[ "$WAIT_SECONDS" =~ ^[0-9]+$ ]] || die "--wait-seconds must be a whole number"

cd "$(dirname "$0")" || die "cannot cd to script directory"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$PWD is not a git repository"
git remote get-url origin | grep -q "$OWNER/$REPO" || die "origin is not $OWNER/$REPO"

TOKEN="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')"
[[ -n "$TOKEN" ]] || die "no GitHub token in the credential store"

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

# api <METHOD> <PATH> [JSON] -> API_CODE holds the status, body lands in $TMP
API_CODE=""
api() {
  local -a args=(-sS -X "$1" -o "$TMP" -w '%{http_code}'
                 -H "Authorization: Bearer $TOKEN"
                 -H "Accept: application/vnd.github+json"
                 -H "X-GitHub-Api-Version: 2022-11-28")
  [[ -n "${3:-}" ]] && args+=(-d "$3")
  API_CODE="$(curl "${args[@]}" "$API$2")"
}
body() { cat "$TMP"; }

printf '\n== 1/6 preflight\n'
api GET "/repos/$OWNER/$REPO/branches/main/protection"
[[ "$API_CODE" == "404" ]] || die "branch protection on main may require a review"
api GET "/repos/$OWNER/$REPO/rulesets"
[[ "$API_CODE" == "200" && "$(body | tr -d ' \n')" == "[]" ]] || die "rulesets may block an unreviewed merge"
info "public repo, no branch protection, no rulesets"

printf '\n== 2/6 invite %s (push access)\n' "$SECOND"
api PUT "/repos/$OWNER/$REPO/collaborators/$SECOND" '{"permission":"push"}'
case "$API_CODE" in
  201) info "invite sent" ;;
  204) info "already a collaborator" ;;
  404) die "GitHub user '$SECOND' not found" ;;
  *)   body; die "invite failed (HTTP $API_CODE)" ;;
esac

printf '\n== 3/6 waiting up to %ss for the invite to be accepted\n' "$WAIT_SECONDS"
info "accept at https://github.com/$OWNER/$REPO/invitations"
DEADLINE=$((SECONDS + WAIT_SECONDS))
until api GET "/repos/$OWNER/$REPO/collaborators/$SECOND"; [[ "$API_CODE" == "204" ]]; do
  [[ "$SECONDS" -ge "$DEADLINE" ]] && die "invite not accepted in time; accept it and re-run (nothing was created)"
  printf '.'
  sleep 10
done
printf '\n'
info "accepted"

printf '\n== 4/6 branch, commit, push\n'
git fetch origin main --quiet || die "git fetch failed"
BRANCH="yolo-review-$(date +%Y%m%d-%H%M%S)"
git checkout --no-track -b "$BRANCH" origin/main --quiet || die "checkout failed"
printf '\n%s\n' "$MARKER" >> README.md
git add README.md && git commit --no-verify -m "docs: add yolo fallback marker" --quiet || die "commit failed"
GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git push -u origin "$BRANCH" --quiet || die "push failed"
info "pushed $BRANCH at $(git rev-parse --short HEAD)"

printf '\n== 5/6 open PR and request review\n'
api POST "/repos/$OWNER/$REPO/pulls" "$(printf '{"title":"docs: yolo fallback marker","head":"%s","base":"main","body":"Requesting a review from @%s, then merging without waiting."}' "$BRANCH" "$SECOND")"
[[ "$API_CODE" == "201" ]] || { body; die "PR creation failed (HTTP $API_CODE)"; }
PR="$(sed -n 's/^  "number": \([0-9]*\),$/\1/p' "$TMP" | head -n1)"
[[ -n "$PR" ]] || die "could not read PR number"
PR_URL="https://github.com/$OWNER/$REPO/pull/$PR"
info "PR #$PR - $PR_URL"

api POST "/repos/$OWNER/$REPO/pulls/$PR/requested_reviewers" "$(printf '{"reviewers":["%s"]}' "$SECOND")"
[[ "$API_CODE" == "201" ]] || { body; die "review request failed (HTTP $API_CODE); PR #$PR left open"; }
info "review requested and deliberately not submitted"

printf '\n== 6/6 merge immediately\n'
api PUT "/repos/$OWNER/$REPO/pulls/$PR/merge" '{"merge_method":"merge"}'
[[ "$API_CODE" == "200" ]] && grep -q '"merged": *true' "$TMP" || { body; die "merge failed (HTTP $API_CODE); PR #$PR still open"; }
api GET "/repos/$OWNER/$REPO/pulls/$PR"
SHA="$(sed -n 's/^  "merge_commit_sha": "\(.*\)",$/\1/p' "$TMP" | head -n1)"
api GET "/repos/$OWNER/$REPO/pulls/$PR/reviews"
REVIEWS="$(grep -c '"id":' "$TMP")"

git checkout main --quiet && git pull --ff-only --quiet 2>/dev/null || info "note: local main not fast-forwarded"

printf '\nMerged %s with %s review(s).\n  %s\n  local main: %s\n' "$SHA" "$REVIEWS" "$PR_URL" "$(git rev-parse --short HEAD)"
info "badge is awarded asynchronously; check the profile over the next few minutes to a week"
