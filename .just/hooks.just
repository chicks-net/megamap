# hooks.just - git hook management
#
# 'just hooks_install' points git's core.hooksPath at the tracked
# .githooks/ directory so the pre-commit shellcheck hook runs on every
# commit that touches the lint inputs (the root justfile or .just/).
# The hook runs 'just shellcheck', which writes
# .cache/shellcheck.stamp on a clean run - that stamp is what lets the
# PR-time _pr-hook shellcheck skip instead of rerunning the full lint
# (see .just/shellcheck.just and .just/lib/shellcheck_stamp.sh).
#
# core.hooksPath (instead of copying into .git/hooks/) keeps the hook
# version-controlled with no copy drift: the tracked file IS the
# running hook, and enable/disable is one git config line.
#
# .githooks/ ships with a template-repo checkout but not with derived
# repos ('just update_from_template' syncs only the .just/ tree), so
# hooks_install also downloads the pre-commit hook from template-repo
# main when the file is missing (#493) - the same trust model the
# sync itself already applies to every file it writes into .just/.

# install the tracked .githooks/ via core.hooksPath (downloading the
# hook from template-repo when a derived repo does not carry it, #493)
[group('Process')]
hooks_install:
    #!/usr/bin/env bash
    set -euo pipefail # strict mode

    # a directory at the hook path would make every later step lie
    # (core.hooksPath would point at it, and the hook would silently
    # never run), so name it explicitly instead of letting the
    # provisioning mv crash obscurely
    if [[ -d .githooks/pre-commit ]]; then
        echo "{{RED}}Error: .githooks/pre-commit is a directory, not a hook file{{NORMAL}}"
        exit 1
    fi

    # refuse to silently clobber a different hooks setup (husky,
    # lefthook, a user's own directory). Scope the probe to --local:
    # the unqualified --get reads local->global->system, but the
    # install below writes the local scope, and a repo-local value is
    # the only thing it can clobber. Normalize the comparison first -
    # './.githooks' and an absolute path to this repo's .githooks are
    # the same setup, not a "different" one (#483 review round 2)
    EXISTING_HOOKS_PATH="$(git config --local --get core.hooksPath 2>/dev/null || true)"
    NORM_HOOKS_PATH="${EXISTING_HOOKS_PATH#./}"
    REPO_HOOKS_ABS="$(git rev-parse --show-toplevel)/.githooks"
    if [[ "$NORM_HOOKS_PATH" == "$REPO_HOOKS_ABS" ]]; then
        NORM_HOOKS_PATH=".githooks"
    fi
    if [[ -n "$EXISTING_HOOKS_PATH" && "$NORM_HOOKS_PATH" != ".githooks" ]]; then
        echo "{{RED}}Error: this repo's core.hooksPath is already set to '$EXISTING_HOOKS_PATH'{{NORMAL}}"
        echo "{{YELLOW}}Pointing it at .githooks would disable that setup. To really switch, run:{{NORMAL}}"
        echo "{{YELLOW}}    git config --local --unset core.hooksPath{{NORMAL}}"
        echo "{{YELLOW}}...then run 'just hooks_install' again{{NORMAL}}"
        exit 1
    fi

    # a GLOBAL hooksPath is not clobbered by the local write (local
    # overrides global for this repo only) - but say so, because the
    # surprise is otherwise silent
    GLOBAL_HOOKS_PATH="$(git config --global --get core.hooksPath 2>/dev/null || true)"
    if [[ -n "$GLOBAL_HOOKS_PATH" ]]; then
        echo "{{YELLOW}}Note: core.hooksPath is also set globally to '$GLOBAL_HOOKS_PATH' - this repo-local setting overrides it here; the global value is untouched{{NORMAL}}"
    fi

    # setting core.hooksPath takes git's hook lookup away from
    # .git/hooks entirely - if local hooks live there, say so instead
    # of letting them silently stop running (they are not migrated).
    # git rev-parse --git-path resolves the real hooks directory even
    # in worktrees and submodules, where .git is a file, not a
    # directory (#483 review round 2)
    if [[ -z "$EXISTING_HOOKS_PATH" ]]; then
        HOOKS_DIR="$(git rev-parse --git-path hooks)"
        EXISTING_LOCAL_HOOKS="$(find "$HOOKS_DIR" -maxdepth 1 -type f ! -name '*.sample' 2>/dev/null || true)"
        if [[ -n "$EXISTING_LOCAL_HOOKS" ]]; then
            echo "{{YELLOW}}Warning: core.hooksPath takes over hook lookup from $HOOKS_DIR - these will stop running (not migrated):{{NORMAL}}"
            echo "$EXISTING_LOCAL_HOOKS"
        fi
    fi

    # Provision the hook file. .githooks/ ships with a template-repo
    # checkout, but derived repos receive .just/ only through
    # update_from_template (the sync charter covers no other tree), so
    # a repo that adopted the recipes has hooks.just but no hook to
    # install (#493). Download it from template-repo main instead of
    # failing - the same trust model update_from_template already
    # applies, writing template-controlled files into .just/ that the
    # recipes then execute. The temp file lives beside the real hook
    # and only a complete download moves into place, so a failed
    # fetch never leaves a truncated or empty hook behind.
    if [[ ! -f .githooks/pre-commit ]]; then
        if ! command -v curl &>/dev/null; then
            echo "{{RED}}Error: .githooks/pre-commit is missing and curl is not on PATH{{NORMAL}}"
            echo "{{YELLOW}}curl fetches the hook from template-repo ('just update_from_template' requires it too){{NORMAL}}"
            exit 1
        fi
        mkdir -p .githooks
        TEMPLATE_URL="https://raw.githubusercontent.com/fini-net/template-repo/main"
        temp_hook=".githooks/pre-commit.download-tmp"
        # -f fails the transfer on HTTP errors so a 404 cannot land
        # as an HTML error page; the -s test rejects empty bodies
        if ! curl -sSL -f "$TEMPLATE_URL/.githooks/pre-commit" -o "$temp_hook" || [[ ! -s "$temp_hook" ]]; then
            rm -f "$temp_hook"
            echo "{{RED}}Error: could not download .githooks/pre-commit from template-repo{{NORMAL}}"
            echo "{{YELLOW}}Check connectivity and retry, or copy the hook from a fini-net/template-repo checkout{{NORMAL}}"
            exit 1
        fi
        chmod +x "$temp_hook"
        mv "$temp_hook" .githooks/pre-commit
        echo "{{GREEN}}✓ downloaded .githooks/pre-commit from template-repo{{NORMAL}}"
        echo "{{YELLOW}}commit it so the checkout carries it: git add .githooks/pre-commit{{NORMAL}}"
        echo "{{YELLOW}}(delete the file and re-run to re-fetch the current template version){{NORMAL}}"
    elif [[ ! -x .githooks/pre-commit ]]; then
        # present but not executable: fix the bit, never overwrite
        # local changes
        chmod +x .githooks/pre-commit
        echo "{{GREEN}}✓ chmod +x .githooks/pre-commit{{NORMAL}}"
    fi

    git config core.hooksPath .githooks
    echo "{{GREEN}}✓ git hooks installed: core.hooksPath -> .githooks{{NORMAL}}"

    # the hook writes shellcheck stamps into .cache/, so guarantee the
    # directory is gitignored before stamping starts. Reuses the
    # asciinema recording guard: idempotent, and it prints exactly
    # what it changed. Guarded so a derived repo that dropped
    # gh-process.just (which owns the guard recipe) still installs -
    # --show resolves hidden recipes (just --summary omits them).
    if just --show _ensure_cache_ignored >/dev/null 2>&1; then
        just _ensure_cache_ignored
    fi

    echo "{{BLUE}}pre-commit now runs 'just shellcheck' on commits touching justfile, .just/, or .shellcheckrc{{NORMAL}}"
    echo "{{BLUE}}The hook decides from the staged diff, but the lint examines the working tree - with partial staging (git add -p) the commit may not be exactly what was linted{{NORMAL}}"

# remove the core.hooksPath wiring (the tracked .githooks/ files stay)
[group('Process')]
hooks_uninstall:
    #!/usr/bin/env bash
    set -euo pipefail # strict mode

    # Scope the probe to --local: the unqualified --get also reads
    # global/system config, and 'git config --unset' writes the local
    # scope only - so a value that lives globally would make the
    # unset exit 5 under set -e with a confusing error, the exact
    # crash the #483 review round 2 flagged. A bare '--local --get'
    # exits 1 when the local value is unset - handled case per the
    # #326/#327 convention.
    EXISTING_HOOKS_PATH="$(git config --local --get core.hooksPath 2>/dev/null || true)"

    # Unset only what this template installed. The mirror of
    # hooks_install's clobber guard: a repo-local value pointing
    # somewhere else is somebody else's setup (husky, lefthook), and
    # unsetting it would silently disable that tooling - so recognize
    # it, leave it alone, and say how to remove it manually. Same
    # normalization as install: './.githooks' and an absolute path to
    # this repo's .githooks are ours, not a foreign setup.
    if [[ -z "$EXISTING_HOOKS_PATH" ]]; then
        echo "{{BLUE}}Nothing to uninstall: core.hooksPath is not set for this repo{{NORMAL}}"
        GLOBAL_HOOKS_PATH="$(git config --global --get core.hooksPath 2>/dev/null || true)"
        if [[ -n "$GLOBAL_HOOKS_PATH" ]]; then
            echo "{{BLUE}}Note: a global core.hooksPath ('$GLOBAL_HOOKS_PATH') remains - this repo never overrode it{{NORMAL}}"
        fi
        exit 0
    fi
    NORM_HOOKS_PATH="${EXISTING_HOOKS_PATH#./}"
    REPO_HOOKS_ABS="$(git rev-parse --show-toplevel)/.githooks"
    if [[ "$NORM_HOOKS_PATH" == "$REPO_HOOKS_ABS" ]]; then
        NORM_HOOKS_PATH=".githooks"
    fi
    if [[ "$NORM_HOOKS_PATH" != ".githooks" ]]; then
        echo "{{YELLOW}}core.hooksPath is set to '$EXISTING_HOOKS_PATH' - not this template's .githooks, leaving it alone{{NORMAL}}"
        echo "{{YELLOW}}To remove it anyway: git config --local --unset core.hooksPath{{NORMAL}}"
        exit 0
    fi
    git config --local --unset core.hooksPath
    echo "{{GREEN}}✓ git hooks uninstalled (repo-local core.hooksPath unset){{NORMAL}}"
