#!/usr/bin/env bash
# Shared utilities for template sync system

# Validate a manifest filepath before any filesystem use
# (guards update_from_template against path traversal from a
# compromised or misconfigured manifest; see #347)
# Worked example (#382), so the dense escaping below can't be broken
# by a future "simplifying" edit:
#   validate_filepath ".just/lib/common.sh"   -> accept
#   validate_filepath ".just/..."             -> accept (odd but legal)
#   validate_filepath ".just/../evil.sh"      -> reject (whole ".." segment)
#   validate_filepath 'src/a\b.sh'            -> reject (not under .just/; backslash)
#   validate_filepath $'.just/a\nb.sh'        -> reject (control char)
# A single quote is accepted on purpose: call sites pass keys with
# jq --arg, which is quote-safe - only " and \ break jq interpolation.
validate_filepath() {
	local filepath="$1"

	# The sync system is chartered to manage only the .just/ tree
	[[ "$filepath" == .just/* ]] || return 1
	# Reject backslashes, embedded quotes, and control characters
	# (control chars in a manifest key could spoof extra output lines;
	# quotes and backslash also break jq interpolation)
	[[ ! "$filepath" =~ [\\\"[:cntrl:]] ]] || return 1
	# Reject any .. path segment (whole segments only; a filename
	# like "..." is odd but legal, not a traversal)
	local -a segments=()
	IFS='/' read -ra segments <<< "$filepath"
	local segment
	for segment in "${segments[@]}"; do
		[[ "$segment" == ".." ]] && return 1
	done

	return 0
}

# Validate a cleaned_files manifest path before reclean touches the
# filesystem with it (reclean audit, #465). Unlike validate_filepath,
# cleaned_files legitimately reaches outside .just/ (clean_template
# removes workflows, codecov.yml, docs/...), so this guard is
# charter-scoped instead of tree-scoped: relative paths only, no
# traversal/quote/control bytes (same mechanics as validate_filepath),
# and only the prefixes clean_template actually removes from - .just/,
# .github/, docs/ - plus the root codecov.yml. Anything else is
# reported by reclean and never touched, so a drifted or hostile
# manifest cannot turn the audit into a file-shredder for arbitrary
# repo paths. Directory-shaped entries are bounded twice: a trailing
# slash or empty path segment names a subtree, not a file, and is
# rejected here; a directory path that survives this check still has
# to be on reclean's explicit directory allowlist before rm -rf ever
# runs (see template-sync.just). Worked examples (same style as #382):
#   validate_cleaned_path ".just/CHECKSUMS.json"     -> accept
#   validate_cleaned_path ".github/workflows/x.yml"  -> accept
#   validate_cleaned_path "codecov.yml"              -> accept
#   validate_cleaned_path ".github/"                  -> reject (trailing slash: a subtree)
#   validate_cleaned_path ".just//x"                 -> reject (empty path segment)
#   validate_cleaned_path "README.md"                 -> reject (root file outside the charter)
#   validate_cleaned_path ".just/../evil.sh"          -> reject (traversal)
#   validate_cleaned_path "/etc/hosts"                -> reject (absolute path)
validate_cleaned_path() {
	local filepath="$1"

	# A leading / escapes the repo root once it reaches rm - a bare
	# tilde stays literal in both [[ -e ]] and rm, so it is harmless
	[[ "$filepath" != /* ]] || return 1
	# Reject trailing slashes and empty path segments: both name a
	# subtree rather than a file, and rm -rf would take the whole
	# directory
	[[ "$filepath" != */ && "$filepath" != *//* ]] || return 1
	# Reject backslashes, embedded quotes, and control characters
	# (control chars in a manifest entry could spoof extra output
	# lines; quotes and backslash also break jq interpolation)
	[[ ! "$filepath" =~ [\\\"[:cntrl:]] ]] || return 1
	# Reject any .. path segment (whole segments only; a filename
	# like "..." is odd but legal, not a traversal)
	local -a segments=()
	IFS='/' read -ra segments <<< "$filepath"
	local segment
	for segment in "${segments[@]}"; do
		[[ "$segment" == ".." ]] && return 1
	done

	# The clean_template removal charter
	[[ "$filepath" == .just/* ]] && return 0
	[[ "$filepath" == .github/* ]] && return 0
	[[ "$filepath" == docs/* ]] && return 0
	[[ "$filepath" == "codecov.yml" ]] && return 0

	return 1
}

# Make an untrusted string safe to print to a terminal: strips raw
# control bytes (ESC, newline, etc.) so a rejected manifest key can't
# spoof output lines or inject terminal escape sequences. Call sites
# must print the result with printf '%s' (not echo -e) so remaining
# literal backslash text can't be re-interpreted into escapes.
sanitize_for_display() {
	printf '%s' "$1" | tr -d '[:cntrl:]'
}

# Platform-compatible checksum computation
compute_checksum() {
	local file="$1"
	if command -v sha256sum &>/dev/null; then
		sha256sum "$file" | awk '{print $1}'
	elif command -v shasum &>/dev/null; then
		shasum -a 256 "$file" | awk '{print $1}'
	else
		echo "Error: Neither sha256sum nor shasum found" >&2
		exit 1
	fi
}
