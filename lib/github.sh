#!/usr/bin/env bash
# GitHub calls, with the token from the configuration in memory (HOMERUNNER_TOKEN, never exported). Sourced
# after lib/common.sh.

# github_get <path>: prints the body of GitHub's answer to GET https://api.github.com<path>. The token reaches
# curl on its stdin (--config -), never on a command line, in an environment or in a file. -q comes first so
# curl skips ~/.curlrc, where a "verbose" line would print the token's header. Returns 0 for 200,
# 2 when GitHub cannot be reached, 3 for 401, 4 for 403, 5 for 404, 1 for any other answer.
github_get() {
  local token="${HOMERUNNER_TOKEN//\\/\\\\}" answer
  token="${token//\"/\\\"}"
  answer="$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
    | curl -q -sS --connect-timeout 10 --max-time 30 --config - -w '\n%{http_code}' \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' -A homerunner \
      "https://api.github.com$1")" || return 2
  case "${answer##*$'\n'}" in
    200) printf '%s\n' "${answer%$'\n'*}" ;;
    401) return 3 ;;
    403) return 4 ;;
    404) return 5 ;;
    *) return 1 ;;
  esac
}

# github_check <target>: whether the token can read the target's runners; github_get's return codes.
# For a repository it then prints public or private (anything but private reads as public); for an
# organization, nothing.
github_check() {
  local repository
  if [[ "$1" != */* ]]; then
    github_groups "$1" > /dev/null
    return
  fi
  repository="$(github_get "/repos/$1")" || return
  github_get "/repos/$1/actions/runners?per_page=1" > /dev/null || return
  jq -e -r 'if .private == true then "private" else "public" end' <<< "$repository" || return 1
}

# github_groups <organization>: prints the organization's runner-group names, one per line; github_get's return codes.
github_groups() {
  local groups
  groups="$(github_get "/orgs/$1/actions/runner-groups?per_page=100")" || return
  jq -r '.runner_groups[].name' <<< "$groups" || return 1
}
