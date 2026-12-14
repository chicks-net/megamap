#!/usr/bin/env bash
# Core update logic for template synchronization
set -euo pipefail

# shellcheck source=.just/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# Color constants (matching just's colors)
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NORMAL='\033[0m'

readonly TEMPLATE_URL="https://raw.githubusercontent.com/fini-net/template-repo/main"
readonly MANIFEST_URL="$TEMPLATE_URL/.just/CHECKSUMS.json"
# Assign before the readonly mark so a failed mktemp propagates under
# set -e instead of the declaration masking its exit status (SC2155).
# The assignment line below is string-matched by the fixture pin in
# template_sync_test.sh's run_update_test - keep both sides in sync.
MANIFEST_FILE=$(mktemp)
readonly MANIFEST_FILE
readonly MAX_RETRIES=3
readonly RETRY_DELAY=2

# Counters
updated_count=0
skipped_modified_count=0
skipped_current_count=0
skipped_cleaned_count=0
downloaded_new_count=0
failed_count=0
# Justfile import lines (#500)
imports_added_count=0
imports_missing_count=0
# Set when this sync replaces this script itself (see note_self_update)
script_updated=false

# The manifest path of this script
readonly SELF_PATH=".just/lib/template_update.sh"
# The names just searches for, in just's order
readonly -a JUSTFILE_NAMES=(justfile Justfile .justfile)
# The root justfile this run works on: the first of JUSTFILE_NAMES present
# in the directory just runs recipes in (found by find_justfile, empty when
# there is none). clean_template and reclean edit a file named `justfile`
# only; this pass honors all three names, because a sync that cannot find
# the justfile cannot tell which modules it imports
JUSTFILE=""
# A manifest key names an importable module when it is a top-level
# .just/<name>.just file. .just/lib/* scripts are sourced by recipes, never
# imported
readonly MODULE_PATH_RE='^\.just/[^/]+\.just$'
# A module name this sync is willing to write into a justfile. The import
# line it adds quotes the name, so anything but a plain name (a quote, a
# backslash, a brace, a space...) could break or inject into a justfile, and
# validate_filepath lets a single quote through on purpose. An odd name is
# reported, never written
readonly MODULE_NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
# An import statement just accepts: column 0, `import` or `import?`, no
# whitespace required, then a quote and the rest of the line. The quote is
# any character here and checked in code, so the pattern needs no quote
# character of its own. Only paths under .just/ (with any number of leading
# ./) match
readonly JUST_IMPORT_RE='^import\??[[:space:]]*(.)(\./)*(\.just/.*)$'
# A skip marker (Claude review of #503): a column-0 justfile comment that
# says a module is left unimported on purpose, so the sync stops asking
# about it, as in
#   # update_from_template: skip .just/copilot.just
# The recipe name says which tool reads the line. Only column-0 lines count,
# the same as for imports: an indented line is recipe text. The text after
# `skip` is read by skip_marker_names, never interpolated into a pattern
readonly IMPORT_SKIP_RE='^#[[:space:]]*update_from_template:[[:space:]]*skip[[:space:]]+(.+)$'
# Set by scan_justfile_imports
module_imported=false
module_skipped=false
import_anchor_line=0

# Check dependencies
check_dependencies() {
	local missing=()
	for cmd in curl jq; do
		if ! command -v "$cmd" &>/dev/null; then
			missing+=("$cmd")
		fi
	done

	if [[ ${#missing[@]} -gt 0 ]]; then
		echo -e "${RED}Error: Missing required tools: ${missing[*]}${NORMAL}" >&2
		exit 1
	fi
}

# Fetch manifest with retries
fetch_manifest() {
	local -r max=$MAX_RETRIES
	local attempt=1

	echo "Fetching manifest from template-repo..."

	while [[ $attempt -le $max ]]; do
		if curl -sSL -f "$MANIFEST_URL" -o "$MANIFEST_FILE" 2>/dev/null; then
			# Validate JSON structure
			if ! jq -e '.schema_version' "$MANIFEST_FILE" >/dev/null 2>&1; then
				echo -e "${RED}Error: Invalid manifest format${NORMAL}" >&2
				rm -f "$MANIFEST_FILE"
				exit 1
			fi
			return 0
		fi

		if [[ $attempt -lt $max ]]; then
			echo -e "${YELLOW}Fetch failed, retrying in ${RETRY_DELAY}s...${NORMAL}" >&2
			sleep $RETRY_DELAY
			((attempt++))
		else
			echo -e "${RED}Error: Failed to fetch manifest after $max attempts${NORMAL}" >&2
			exit 1
		fi
	done
}

# Download a file with verification
download_file() {
	local filepath="$1"
	local expected_checksum="${2:-}"
	local temp_file="${filepath}.tmp"
	local backup_file="${filepath}.pre-update-backup"
	local -r max=$MAX_RETRIES
	local attempt=1
	local err_file="${temp_file}.err"

	# Ensure the target directory exists (defense in depth: derived repos
	# may receive files under paths whose parent dirs don't exist yet)
	mkdir -p "$(dirname "$filepath")" || return 1

	# Backup existing file
	if [[ -f "$filepath" ]]; then
		cp "$filepath" "$backup_file"
	fi

	while [[ $attempt -le $max ]]; do
		if curl -sSL -f "$TEMPLATE_URL/$filepath" -o "$temp_file" 2>"$err_file"; then
			# Verify it's not empty
			if [[ ! -s "$temp_file" ]]; then
				echo -e "      ${RED}Downloaded file is empty${NORMAL}"
				rm -f "$temp_file" "$err_file"
				[[ -f "$backup_file" ]] && mv "$backup_file" "$filepath"
				return 1
			fi

			# Verify checksum if expected checksum provided
			if [[ -n "$expected_checksum" ]]; then
				local downloaded_checksum
				downloaded_checksum=$(compute_checksum "$temp_file")
				if [[ "$downloaded_checksum" != "$expected_checksum" ]]; then
					echo -e "      ${RED}Checksum mismatch${NORMAL}"
					echo -e "      expected: $expected_checksum"
					echo -e "      actual:   $downloaded_checksum"
					rm -f "$temp_file" "$err_file"
					[[ -f "$backup_file" ]] && mv "$backup_file" "$filepath"
					return 1
				fi
			fi

			# Move into place and clean up
			mv "$temp_file" "$filepath"
			rm -f "$backup_file" "$err_file"

			# Make executable, including sourced libraries like common.sh:
			# super-linter v9's BASH_EXEC fails any shebang'd shell file
			# without the +x bit, and a raw-content download carries no
			# git mode, so this chmod is the only way the bit reaches
			# derived repos (#449)
			chmod +x "$filepath"

			return 0
		fi

		if [[ $attempt -lt $max ]]; then
			sleep $RETRY_DELAY
			((attempt++))
		else
			echo -e "      ${RED}Download failed after $max attempts${NORMAL}"
			if [[ -s "$err_file" ]]; then
				echo -e "      ${RED}curl error: $(<"$err_file")${NORMAL}"
			fi
			rm -f "$temp_file" "$err_file"
			[[ -f "$backup_file" ]] && mv "$backup_file" "$filepath"
			return 1
		fi
	done
}

# Process a single file
process_file() {
	local filepath="$1"

	# Reject unsafe manifest paths before any filesystem use (#347)
	if ! validate_filepath "$filepath"; then
		local safe_filepath
		safe_filepath=$(sanitize_for_display "$filepath")
		# printf '%s' honors sanitize_for_display's contract: literal
		# backslash text in the key can't be re-interpreted into escapes
		printf '  %b' "${RED}✗${NORMAL} "
		printf '%s\n' "$safe_filepath - invalid path in manifest, skipping"
		((failed_count++)) || true
		return
	fi

	# Check if this is a cleaned file (or under a cleaned directory)
	local is_cleaned=false
	if jq -e --arg fp "$filepath" '.cleaned_files // [] | any(. as $p | ($fp | startswith($p + "/")) or ($fp == $p))' "$MANIFEST_FILE" >/dev/null 2>&1; then
		is_cleaned=true
	fi

	# Get versions array from manifest
	local versions_json
	versions_json=$(jq -r --arg fp "$filepath" '.files[$fp].versions // []' "$MANIFEST_FILE")

	if [[ "$versions_json" == "[]" ]]; then
		echo -e "  ${YELLOW}⚠${NORMAL} $filepath - not in manifest, skipping"
		return
	fi

	# Get latest version info
	local latest_checksum latest_version
	latest_checksum=$(echo "$versions_json" | jq -r '.[0].checksum')
	latest_version=$(echo "$versions_json" | jq -r '.[0].version')

	# Check if file exists locally
	if [[ ! -f "$filepath" ]]; then
		# If it's a cleaned file, skip it (intentionally removed)
		if [[ "$is_cleaned" == true ]]; then
			echo -e "  ${GREEN}⊘${NORMAL} $filepath - removed by clean_template, skipping"
			((skipped_cleaned_count++)) || true
			return
		fi
		echo -e "  ${BLUE}↓${NORMAL} $filepath - new file, downloading"
		if download_file "$filepath" "$latest_checksum"; then
			echo -e "      ${GREEN}Downloaded successfully${NORMAL}"
			((downloaded_new_count++)) || true
			note_self_update "$filepath"
		else
			((failed_count++)) || true
		fi
		return
	fi

	# Compute local checksum
	local local_checksum
	local_checksum=$(compute_checksum "$filepath")

	# Check if already at latest
	if [[ "$local_checksum" == "$latest_checksum" ]]; then
		echo -e "  ${GREEN}✓${NORMAL} $filepath - already at latest${NORMAL}"
		((skipped_current_count++)) || true
		return
	fi

	# Check if local checksum matches any known version
	local match_found=false
	local matched_version=""

	while read -r known_sum known_ver; do
		if [[ "$local_checksum" == "$known_sum" ]]; then
			match_found=true
			matched_version="$known_ver"
			break
		fi
	done < <(echo "$versions_json" | jq -r '.[] | "\(.checksum) \(.version)"')

	if [[ "$match_found" == false ]]; then
		echo -e "  ${YELLOW}⚠${NORMAL} $filepath - has local modifications, skipping"
		((skipped_modified_count++)) || true
		return
	fi

	# Update needed
	local version_info=""
	if [[ -n "$matched_version" && -n "$latest_version" ]]; then
		version_info=" ${matched_version} → ${latest_version}"
	fi

	echo -e "  ${BLUE}⬆${NORMAL} $filepath - updating${version_info}"
	if download_file "$filepath" "$latest_checksum"; then
		echo -e "      ${GREEN}Updated successfully${NORMAL}"
		((updated_count++)) || true
		note_self_update "$filepath"
	else
		((failed_count++)) || true
	fi
}

# Record that this sync replaced the running script (#500). download_file
# renames the new file over the path, and bash keeps reading the old inode
# to the end of the run, so whatever the new copy does differently first
# happens on the NEXT sync. The summary says so instead of leaving that
# first run silently on the old behavior
note_self_update() {
	[[ "$1" == "$SELF_PATH" ]] && script_updated=true
	return 0
}

# Does the text after `skip` in a skip-marker line ($1) name the module
# path $2? The path is the first whitespace-delimited word, with or
# without a matching pair of quotes around it, and has to equal the module
# path as a whole string. Only called for a line that matched IMPORT_SKIP_RE
skip_marker_names() {
	local text="$1"
	local module="$2"
	text="${text%%[[:space:]]*}"
	case "$text" in
		"'"*"'" | '"'*'"')
			text="${text#?}"
			text="${text%?}"
			;;
	esac
	[[ "$text" == "$module" ]] && return 0
	return 1
}

# Find the justfile: JUSTFILE is the first of JUSTFILE_NAMES present, or
# empty when none is. Always returns 0
find_justfile() {
	local name
	JUSTFILE=""
	for name in "${JUSTFILE_NAMES[@]}"; do
		if [[ -f "$name" ]]; then
			JUSTFILE="$name"
			return 0
		fi
	done
	return 0
}

# Is the manifest module path $2 imported by justfile $1, is it named by a
# skip marker there, and after which line would new import lines go? Sets
# module_imported, module_skipped and import_anchor_line, and always
# returns 0 (the callers test the globals - a non-zero status here would end
# the run under set -e). Call it without $2 to only find the anchor.
#
# Every spelling just accepts for the same file counts as imported
# (checked against just 1.59.0): import or import?, single or double
# quotes, a space after the keyword or none, a trailing comment, and a
# leading ./ or /./ segment. The match is deliberately generous: a module
# read as "already imported" is never added a second time, and importing
# one module twice makes just refuse the whole justfile.
#
# What does not count: an indented line (just rejects an indented import,
# and an indented `import '...'` inside a recipe body is recipe text), a
# commented-out line, and a glob (just treats an import path as a literal
# file name, so '.just/*.just' imports nothing)
scan_justfile_imports() {
	local justfile="$1"
	local module="${2:-}"
	local line n=0 rest path
	module_imported=false
	module_skipped=false
	import_anchor_line=0
	while IFS= read -r line || [[ -n "$line" ]]; do
		((n += 1))
		if [[ -n "$module" && "$line" =~ $IMPORT_SKIP_RE ]]; then
			skip_marker_names "${BASH_REMATCH[1]}" "$module" && module_skipped=true
		fi
		[[ "$line" =~ $JUST_IMPORT_RE ]] || continue
		case "${BASH_REMATCH[1]}" in
			"'" | '"') ;;
			*) continue ;;
		esac
		# New import lines follow the last column-0 import of a .just/ path
		import_anchor_line=$n
		[[ -n "$module" ]] || continue
		# The path is the text up to the closing quote, so a trailing
		# comment is left out
		rest="${BASH_REMATCH[3]}"
		path="${rest%%"${BASH_REMATCH[1]}"*}"
		# Drop a leading ./ and /./ segments. Prefix/suffix expansion
		# rather than ${path/\/.\//\/}: bash 3.2 keeps the backslash in a
		# replacement string
		while [[ "$path" == ./* ]]; do
			path="${path#./}"
		done
		while [[ "$path" == */./* ]]; do
			path="${path%%/./*}/${path#*/./}"
		done
		[[ "$path" == "$module" ]] && module_imported=true
	done < "$justfile"
	return 0
}

# Add the import lines in $2 (newline-separated) to justfile $1: after its
# last column-0 import of a .just/ path, or at the end of a justfile that
# has none. Every line is rewritten with a line terminator, so a justfile
# that lacked its final newline gets one and a new line cannot be glued
# onto the last recipe. The lines come from check_justfile_imports alone
# and name only plain module names (MODULE_NAME_RE), so nothing from the
# manifest can carry a quote or a newline into the justfile.
#
# The new text is written through the justfile's inode (cat >), the way
# reclean's import strip does it, so the file keeps its mode. A failed write
# leaves the new text in justfile.tmp and returns 1
add_justfile_imports() {
	local justfile="$1"
	local new_lines="$2"
	local -a lines=() add=() out=()
	local line i

	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		add+=("$line")
	done <<< "$new_lines"
	while IFS= read -r line || [[ -n "$line" ]]; do
		lines+=("$line")
	done < "$justfile"
	scan_justfile_imports "$justfile"

	for ((i = 0; i < ${#lines[@]}; i++)); do
		out+=("${lines[$i]}")
		if [[ $((i + 1)) -eq $import_anchor_line ]]; then
			out+=("${add[@]}")
		fi
	done
	# No .just/ import to follow (anchor 0): the lines go at the end
	[[ "$import_anchor_line" -gt 0 ]] || out+=("${add[@]}")

	if ! printf '%s\n' "${out[@]}" > "${justfile}.tmp"; then
		echo -e "      ${RED}could not write ${justfile}.tmp${NORMAL}"
		return 1
	fi
	if ! cat "${justfile}.tmp" > "$justfile"; then
		echo -e "      ${RED}could not write $justfile - the new text is in ${justfile}.tmp${NORMAL}"
		return 1
	fi
	rm -f "${justfile}.tmp"
	return 0
}

# A module is only reachable once the root justfile imports it, and the
# justfile is each repo's own file: nothing in the sync looked at it, so a
# module that arrived in a repo that already existed landed on disk with no
# import line, where just never reads it (#500: hooks.just reached nearly
# every derived repo that already existed when it arrived, and `just --list`
# showed no hooks_install there until the line was added by hand).
#
# This pass lists every manifest-tracked module that is on disk and not in
# cleaned_files (the template-only pair never gets an import line; reclean's
# Audit 2 strips such a line), and asks once about the ones justfile does
# not import. It keys on the state of the repo, not on what this run
# downloaded, so a repo that missed a line in an earlier sync is asked too.
#
# A prompt, not a silent edit: the justfile is the repo's own file, and this
# is the one-narrow-edit-one-y/N shape reclean uses. Anything but a y -
# including the end of stdin, which is what a scripted run gets - leaves
# the justfile alone, prints the lines to add by hand, and makes the sync
# exit 1 (reclean's rule for a declined fix), so a scripted run reports the
# missing lines instead of passing silently. A skip marker in the justfile
# (IMPORT_SKIP_RE) says a module is left out on purpose and takes it out of
# this pass entirely
check_justfile_imports() {
	local filepath name safe_filepath line
	local new_lines="" new_count=0 present=0
	local skip_lines=""
	local response=""

	find_justfile

	while IFS= read -r -d '' filepath; do
		# process_file already reported a key that is not a safe path
		validate_filepath "$filepath" || continue
		# A module this sync failed to deliver is not on disk yet
		[[ -f "$filepath" ]] || continue
		((present += 1))
		[[ -f "$JUSTFILE" ]] || continue
		scan_justfile_imports "$JUSTFILE" "$filepath"
		[[ "$module_imported" == false ]] || continue
		[[ "$module_skipped" == false ]] || continue
		name="${filepath#.just/}"
		name="${name%.just}"
		if [[ ! "$name" =~ $MODULE_NAME_RE ]]; then
			safe_filepath=$(sanitize_for_display "$filepath")
			printf '  %b' "${RED}✗${NORMAL} "
			printf '%s\n' "$safe_filepath - module name is not plain text, never written to $JUSTFILE"
			((failed_count++)) || true
			continue
		fi
		echo -e "  ${YELLOW}⚠${NORMAL} $filepath - on disk but $JUSTFILE does not import it"
		new_lines+="import? '$filepath'"$'\n'
		skip_lines+="# update_from_template: skip $filepath"$'\n'
		((new_count += 1))
	done < <(jq -j --arg module_re "$MODULE_PATH_RE" '
		. as $m
		| $m.files | keys[]
		| . as $k
		# The same shape as MODULE_PATH_RE, and the same cleaned_files
		# test process_file uses
		| select($k | test($module_re))
		| select((($m.cleaned_files // []) | map(. as $p | (($k | startswith($p + "/")) or ($k == $p)))) | any | not)
		| $k + "\u0000"' "$MANIFEST_FILE")

	if [[ "$present" -eq 0 ]]; then
		return 0
	fi
	if [[ -z "$JUSTFILE" ]]; then
		echo -e "  ${BLUE}⊘${NORMAL} no justfile in this directory - import lines were not checked (looks for: ${JUSTFILE_NAMES[*]})"
		return 0
	fi
	[[ "$new_count" -gt 0 ]] || return 0

	echo
	echo -e "${YELLOW}$new_count module(s) on disk that $JUSTFILE does not import - just cannot see their recipes${NORMAL}"
	echo "Add these line(s) to $JUSTFILE? (y/N)"
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		printf '    %s\n' "$line"
	done <<< "$new_lines"
	# End of stdin counts as no, the same as reclean's prompts
	if ! read -r response; then
		response=""
	fi
	if [[ "$response" =~ ^[Yy]$ ]]; then
		if add_justfile_imports "$JUSTFILE" "$new_lines"; then
			echo -e "  ${GREEN}✓${NORMAL} added $new_count import line(s) to $JUSTFILE"
			imports_added_count=$new_count
		else
			echo -e "  ${RED}✗${NORMAL} could not add import lines to $JUSTFILE"
			((failed_count++)) || true
		fi
	else
		echo -e "  ${BLUE}⊘${NORMAL} $JUSTFILE left as-is - add the line(s) above by hand"
		echo "    to leave a module unimported on purpose, add a line like this to $JUSTFILE instead:"
		while IFS= read -r line; do
			[[ -n "$line" ]] || continue
			printf '    %s\n' "$line"
		done <<< "$skip_lines"
		imports_missing_count=$new_count
	fi
}

# Cleanup
cleanup() {
	rm -f "$MANIFEST_FILE"
	# Clean up any orphaned backup files older than 7 days
	find .just -name '*.pre-update-backup' -mtime +7 -delete 2>/dev/null || true
}

trap cleanup EXIT

# Main execution
main() {
	echo -e "${BLUE}Checking for template updates...${NORMAL}"
	echo

	check_dependencies
	fetch_manifest

	echo
	echo "Processing .just/*.just and .just/lib/*.sh, .just/lib/*.awk files:"

	# Get list of files from manifest (NUL-delimited so keys with
	# embedded newlines stay intact for validate_filepath to reject)
	while IFS= read -r -d '' filepath; do
		process_file "$filepath"
	done < <(jq -j '.files | keys[] | . + "\u0000"' "$MANIFEST_FILE")

	# A module this sync delivers is unreachable until justfile imports it
	check_justfile_imports

	# Print summary
	echo
	echo "Summary:"
	[[ $updated_count -gt 0 ]] && echo -e "  ${GREEN}Updated: $updated_count file(s)${NORMAL}"
	[[ $downloaded_new_count -gt 0 ]] && echo -e "  ${BLUE}Downloaded (new): $downloaded_new_count file(s)${NORMAL}"
	[[ $skipped_modified_count -gt 0 ]] && echo -e "  ${YELLOW}Skipped (modified): $skipped_modified_count file(s)${NORMAL}"
	[[ $skipped_cleaned_count -gt 0 ]] && echo -e "  ${BLUE}Skipped (cleaned): $skipped_cleaned_count file(s)${NORMAL}"
	[[ $skipped_current_count -gt 0 ]] && echo "  Already current: $skipped_current_count file(s)"
	[[ $failed_count -gt 0 ]] && echo -e "  ${RED}Failed: $failed_count file(s)${NORMAL}"
	[[ $imports_added_count -gt 0 ]] && echo -e "  ${GREEN}Import lines added to $JUSTFILE: $imports_added_count${NORMAL}"
	[[ $imports_missing_count -gt 0 ]] && echo -e "  ${YELLOW}Import lines still missing: $imports_missing_count (add them by hand - see above)${NORMAL}"

	# The new copy of this script only runs on the next sync (#500)
	if [[ "$script_updated" == true ]]; then
		echo
		echo -e "  ${BLUE}note:${NORMAL} $SELF_PATH changed during this sync - this run used the copy of the script it started with"
		echo "    Run 'just update_from_template' again to run the new copy"
	fi

	echo
	if [[ $failed_count -gt 0 ]]; then
		echo -e "${RED}Template sync completed with errors${NORMAL}"
		exit 1
	fi
	# Import lines the justfile is still missing are a declined fix, and
	# reclean's rule applies: exit 1 until they are added, or the module is
	# marked as left out on purpose
	if [[ $imports_missing_count -gt 0 ]]; then
		echo -e "${YELLOW}Template sync finished, but $JUSTFILE is still missing $imports_missing_count import line(s)${NORMAL}"
		echo "Add the line(s) listed above, or run 'just update_from_template' again and answer y"
		echo "A module left unimported on purpose needs a '# update_from_template: skip' line in $JUSTFILE"
		exit 1
	fi
	echo -e "${GREEN}Template sync complete${NORMAL}"
}

main "$@"
