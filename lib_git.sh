#!/bin/bash
# Reading from a server repository on any git host, with a token kept out of
# every URL, command line and git config: it reaches git through an askpass
# helper that reads it from this process's environment.

# git_token_run <token> <command...>
#   Runs the command with git set to answer a credential prompt with the token
#   (username "git", which GitHub, Forgejo, Gitea and GitLab all accept beside
#   a token). An empty token runs it anonymously. Never prompts.
git_token_run() {
    local token="$1"; shift
    if [ -z "$token" ]; then
        GIT_TERMINAL_PROMPT=0 "$@"
        return
    fi
    local dir rc=0
    dir="$(mktemp -d)"
    printf '#!/bin/sh\ncase "$1" in Username*) echo git ;; *) printf "%%s\\n" "$SHS_GIT_TOKEN" ;; esac\n' > "$dir/askpass"
    chmod 700 "$dir/askpass"
    SHS_GIT_TOKEN="$token" GIT_ASKPASS="$dir/askpass" GIT_TERMINAL_PROMPT=0 "$@" || rc=$?
    rm -rf "$dir"
    return $rc
}

# resolve_commit <git-url> <ref> <token>
#   Prints the commit a branch or tag names, as the remote has it now. A ref
#   that is already a commit id (7 to 40 hex) is printed as it is: the build
#   fetches it directly. Fails, saying why, when the remote has no such ref.
resolve_commit() {
    local url="$1" ref="$2" token="$3" out sha
    if printf '%s' "$ref" | grep -qiE '^[0-9a-f]{7,40}$'; then
        printf '%s' "$ref"; return 0
    fi
    out="$(git_token_run "$token" git ls-remote "$url" "refs/heads/$ref" "refs/tags/$ref" "refs/tags/$ref^{}" 2>&1)" || {
        echo "ERROR: could not list $url:" >&2
        echo "$out" | sed 's/^/    /' >&2
        return 1
    }
    # A peeled annotated tag (^{}) names the commit; prefer it, then a branch,
    # then a lightweight tag.
    sha="$(printf '%s\n' "$out" | awk -v r="$ref" '
        $2 == "refs/tags/" r "^{}" { p = $1 }
        $2 == "refs/heads/" r      { h = $1 }
        $2 == "refs/tags/" r       { t = $1 }
        END { if (p) print p; else if (h) print h; else if (t) print t }')"
    [ -n "$sha" ] || { echo "ERROR: $url has no branch or tag '$ref'" >&2; return 1; }
    printf '%s' "$sha"
}
