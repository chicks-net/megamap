#!/usr/bin/env bash
# Stamp library for 'just shellcheck' result caching.
#
# A fully-clean shellcheck run writes a fingerprint of its exact input
# set to .cache/shellcheck.stamp; the next run skips the lint when the
# fingerprint still matches. The fingerprint covers everything the
# lint reads: names AND contents of the root justfile plus every
# .just/*.just (what the awk extraction scans), every .just/lib/*.sh
# script (a deliberate superset of the ones the extracted recipes
# actually source - the lint follows source lines with -x, and hashing
# the whole directory means an unsourced script changing only costs a
# redundant full lint, never a missed one), the resolved
# .just/repo-toml.sh and .shellcheckrc (explicit absent-tokens when
# missing, so appearing or vanishing busts the stamp), the rc files
# on the tool's search path outside the repo
# (ancestor directories, $HOME/.shellcheckrc, and the XDG config
# ${XDG_CONFIG_HOME:-$HOME/.config}/shellcheckrc), SHELLCHECK_OPTS,
# plus the tool's own version. Identical inputs to a deterministic
# tool cannot produce new findings, so a skip cannot miss a failure
# a full run would have caught.
#
# The pre-commit hook (.githooks/pre-commit, installed by
# 'just hooks_install') runs the same recipe, so the stamp it leaves
# behind is what lets the PR-time _pr-hook shellcheck - and 'just
# again', which also runs _pr-hook - skip instead of rerunning.
#
# Sourced, not executed (callers keep control). Functions:
#   stamp_fingerprint - print the current input fingerprint;
#                       rc 1 (with a stderr warning) when no hasher
#                       is available, so caching degrades to off
#   stamp_is_fresh    - rc 0 iff the stamp matches the current inputs
#   stamp_write       - record a clean run; an optional argument is a
#                       fingerprint precomputed before the lint ran,
#                       so the stamp covers exactly what the lint
#                       examined (closes the check-then-stamp race,
#                       #483 review round 6); refuses (warns, rc 0)
#                       when .cache is not gitignored
#
# Paths are repo-root relative, matching how just recipes run.

STAMP_FILE=".cache/shellcheck.stamp"

# Print a SHA-256 fingerprint of the lint inputs. LC_ALL=C is scoped to
# the function so glob expansion order is byte-stable across machines
# and locales (same pattern as semver_compare in gh-process.just).
# NUL delimiters make the stream unambiguous even when a file lacks a
# trailing newline - a plain name+content concatenation could collide
# at file boundaries.
stamp_fingerprint() {
	local LC_ALL=C
	local -a hash_cmd=() inputs=()
	local f

	if command -v sha256sum &>/dev/null; then
		hash_cmd=(sha256sum)
	elif command -v shasum &>/dev/null; then
		hash_cmd=(shasum -a 256)
	else
		echo "shellcheck stamp: no sha256sum or shasum on PATH - result caching disabled" >&2
		return 1
	fi

	# the always-present inputs: the justfiles the extraction scans
	# (a literal pattern simply fails the -f test when the glob does
	# not expand) plus every lib script. The lint follows 'source'
	# lines with -x, so a sourced lib is a real lint input; hashing
	# the whole directory is a deliberate superset of the sourced
	# set - an unsourced script changing only costs a redundant full
	# lint, never a missed one
	for f in justfile .just/*.just .just/lib/*.sh; do
		[[ -f "$f" ]] && inputs+=("$f")
	done
	# the optional inputs: an explicit absent-token, so the file
	# appearing or vanishing is a fingerprint change. .just/repo-toml.sh
	# decides real-vs-stub resolution (SC1091 behavior, #372), and
	# .shellcheckrc changes what the tool flags (severities, ignores)
	for f in .just/repo-toml.sh .shellcheckrc; do
		if [[ -f "$f" ]]; then
			inputs+=("$f")
		else
			inputs+=("__ABSENT__/$f")
		fi
	done
	# the tool also reads rc files OUTSIDE the repo: ones found in
	# ancestor directories on its config search, and $HOME's. This
	# walk is a conservative superset rather than a faithful mirror -
	# the tool's search may anchor at the cwd or at the script being
	# checked (the lint runs temp copies), and hashing the repo's
	# ancestors up to and including the filesystem root covers the
	# plausible cases either way. An ancestor or
	# home rc changing what the tool flags is an
	# input change like any other (#483 review round 6). Absolute
	# paths make these entries machine-local - which is fine, the
	# stamp never leaves the clone it was written in
	local d="${PWD%/*}"
	while [[ -n "$d" ]]; do
		[[ -f "$d/.shellcheckrc" ]] && inputs+=("$d/.shellcheckrc")
		d="${d%/*}"
	done
	# the loop terminates at the root without checking it - close
	# the gap for parity with the tool's search (#483 review round 9)
	[[ -f "/.shellcheckrc" ]] && inputs+=("/.shellcheckrc")
	if [[ -n "${HOME:-}" && -f "$HOME/.shellcheckrc" ]]; then
		inputs+=("$HOME/.shellcheckrc")
	fi
	# the tool also honors an XDG config file - the rc at
	# ${XDG_CONFIG_HOME:-$HOME/.config}/shellcheckrc - same treatment
	# as the HOME rc (#483 review round 8)
	local xdg_rc="${XDG_CONFIG_HOME:-${HOME:-}/.config}/shellcheckrc"
	if [[ -f "$xdg_rc" ]]; then
		inputs+=("$xdg_rc")
	fi
	# empty-array expansion under set -u crashes bash 3.2 (macOS) -
	# the same trap RELEASE_NOTES v11.6 documents for the if/else
	# workaround in the release recipe. A repo without a justfile
	# cannot run just recipes anyway; treat it as "no caching".
	if [[ ${#inputs[@]} -eq 0 ]]; then
		echo "shellcheck stamp: no justfiles found - result caching disabled" >&2
		return 1
	fi

	local stream=""
	if ! stream=$(mktemp); then
		echo "shellcheck stamp: could not create a temp file - result caching disabled for this run" >&2
		return 1
	fi

	# Build the payload with a single grouped append into a temp file
	# rather than feeding a pipe: a pipe swallows a mid-read failure -
	# the pipeline status is the hash command's, which happily hashes
	# partial input. The group runs in the current shell (an append
	# redirect, not a subshell), so a read failure is recorded and
	# handled right after it - the rm deliberately lives OUTSIDE the
	# redirected group, where naming $stream is safe (inside, it
	# trips SC2094's same-file heuristic). Cleanup is explicit on
	# every path, not a trap: a RETURN trap set here stays installed
	# after the function returns (bash traps are shell-global, and a
	# lingering one fires on later source completions with $stream
	# out of scope - the round-10 review caught this, empirically).
	# A vanished or unreadable input means no fingerprint, and no
	# fingerprint means a full lint - the same fail-safe direction
	# as every other uncertain path here (#483 review round 5).
	local bad_input=""
	{
		# the tool version is part of the input: an upgrade can
		# introduce new findings, so it must bust the stamp. So is
		# SHELLCHECK_OPTS - env-var configuration changes what the
		# tool flags exactly like an rc file does (#483 round 6)
		printf 'ENV:SHELLCHECK_OPTS:%s\0' "${SHELLCHECK_OPTS:-}"
		(shellcheck --version 2>/dev/null || echo "shellcheck:absent")
		printf '\0'
		for f in "${inputs[@]}"; do
			printf 'INPUT:%s\0' "$f"
			if [[ "$f" != "__ABSENT__/"* ]]; then
				if ! cat "$f"; then
					bad_input="$f"
					break
				fi
				printf '\0'
			fi
		done
	} >>"$stream"
	if [[ -n "$bad_input" ]]; then
		rm -f "$stream"
		echo "shellcheck stamp: could not read $bad_input - result caching disabled for this run" >&2
		return 1
	fi

	# run the hasher alone so its failure is visible - piping it
	# through awk would mask it (awk exits 0 on empty input, and an
	# empty fingerprint on rc 0 could be stamped and later compared
	# empty-to-empty as "fresh"). No output or a silent hasher means
	# no fingerprint, which means a full lint (#483 review round 7)
	local raw="" fp=""
	raw=$("${hash_cmd[@]}" <"$stream" 2>/dev/null) || raw=""
	rm -f "$stream"
	fp=$(awk '{print $1}' <<<"$raw")
	if [[ -z "$fp" ]]; then
		echo "shellcheck stamp: hasher produced no output - result caching disabled for this run" >&2
		return 1
	fi
	printf '%s\n' "$fp"
}

# rc 0 iff .cache/shellcheck.stamp matches the current inputs. Any
# surprise (missing stamp, unreadable, no hasher) is "not fresh" - the
# fail-safe direction is always a full run.
stamp_is_fresh() {
	local fp="" stamped=""

	[[ -f "$STAMP_FILE" ]] || return 1
	if ! fp=$(stamp_fingerprint); then
		return 1
	fi
	stamped=$(cat "$STAMP_FILE" 2>/dev/null) || return 1
	[[ "$stamped" == "$fp" ]]
}

# Record a clean run. Best-effort by design: every "cannot stamp" path
# warns on stderr and returns 0, because a missing stamp only costs
# the next run a full lint - it can never mask a failure.
stamp_write() {
	local fp="${1:-}" probe_rc=0

	# Without an argument, compute the fingerprint now (library
	# callers, tests). With one - a value the caller captured BEFORE
	# the lint started - write exactly that, so a file edited while
	# the lint ran cannot leave a stamp for content the run never
	# examined (#483 review round 6)
	if [[ -z "$fp" ]]; then
		if ! fp=$(stamp_fingerprint); then
			return 0
		fi
		# an empty fingerprint cannot be "clean" - never stamp it
		# (stamp_fingerprint refuses to emit one, this is
		# defense-in-depth for library callers)
		[[ -n "$fp" ]] || return 0
	fi
	mkdir -p .cache

	# Probe with a file under the directory rather than '.cache'
	# itself: directory-only patterns like '.cache/' do not match a
	# path that does not exist yet, while a child path matches both
	# '/.cache' and '.cache/' rules - same trick as
	# _ensure_cache_ignored. rc 1 = not ignored, 128+ = git itself
	# failed; both mean "do not stamp". The non-zero exits are
	# handled cases, so guard the bare call per the #326/#327
	# convention.
	git check-ignore -q "$STAMP_FILE" || probe_rc=$?
	if [[ "$probe_rc" -ne 0 ]]; then
		echo "shellcheck stamp: .cache is not gitignored - stamp not written (add '/.cache' to .gitignore, or run 'just hooks_install' / 'just _ensure_cache_ignored')" >&2
		return 0
	fi

	# a torn write can only produce a stamp that fails the next
	# is-fresh match, so a plain printf is fine - no atomic rename
	# ceremony needed
	printf '%s\n' "$fp" >"$STAMP_FILE"
}
