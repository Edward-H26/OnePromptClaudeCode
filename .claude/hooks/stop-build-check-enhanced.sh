#!/bin/bash
# This hook uses explicit exit-code handling throughout.
# Do not enable set -e here, because the script intentionally aggregates failures.

# Stop event hook. It checks only what was edited since the last Stop of this
# session: tsc again for a tracked repo with a TypeScript or JavaScript edit, and
# the project's own Python checks for each edited .py file. It provides
# instructions for error resolution.

CLAUDE_PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
command -v jq >/dev/null 2>&1 || { echo "jq is required but not installed" >&2; exit 0; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/utils.sh"
CLAUDE_HOME_DIR="$(resolve_claude_home)"

EVENT_INFO=$(cat)

SESSION_ID=$(echo "$EVENT_INFO" | jq -r '.session_id // empty' 2>/dev/null || echo "")
SESSION_ID="$(sanitize_session_id "${SESSION_ID:-default}")"

CACHE_DIR="$CLAUDE_HOME_DIR/tsc-cache/$SESSION_ID"

EDIT_LOG="$CACHE_DIR/edited-files.log"
# How many lines of the edit log an earlier Stop already checked.
CHECKED_MARK="$CACHE_DIR/stop-checked-lines"

if [[ ! -f "$EDIT_LOG" ]]; then
    exit 0
fi

total_lines=$(wc -l < "$EDIT_LOG" | tr -d ' ')
checked_lines=$(cat "$CHECKED_MARK" 2>/dev/null || echo 0)
if [[ ! "$checked_lines" =~ ^[0-9]+$ ]] || (( checked_lines > total_lines )); then
    checked_lines=0
fi
NEW_FILES=$(tail -n +"$((checked_lines + 1))" "$EDIT_LOG" | cut -f2 | sort -u)
echo "$total_lines" > "$CHECKED_MARK"

# tsc runs again only for a repo with a TypeScript or JavaScript edit since the last Stop.
NEW_TS_REPOS=$(grep -E '\.(ts|tsx|js|jsx|mjs|cjs)$' <<< "$NEW_FILES" | while IFS= read -r f; do get_repo_for_file "$f"; done | sort -u)

RESULTS_DIR="$CACHE_DIR/results"
mkdir -p "$RESULTS_DIR"

TOTAL_ERRORS=0
HAS_ERRORS=false

count_tsc_errors() {
    local output="$1"
    echo "$output" | grep -cE "\.tsx?.*:.*error TS[0-9]+:" 2>/dev/null || true
}

> "$RESULTS_DIR/error-summary.txt"

while IFS= read -r repo; do
    [[ -z "$repo" ]] && continue
    grep -qxF "$repo" <<< "$NEW_TS_REPOS" || continue
    repo_key="$(repo_cache_key "$repo")"

    tsc_cmd=$(awk -F'\t' -v r="$repo" '$1 == r && $2 == "tsc" {print $3}' "$CACHE_DIR/commands.txt" 2>/dev/null || echo "")

    if [[ -z "$tsc_cmd" ]]; then
        continue
    fi

    output=$(validate_and_run_tsc "$tsc_cmd" 2>&1)
    tsc_exit=$?

    if [[ $tsc_exit -ne 0 ]]; then
        if [[ $tsc_exit -eq 2 ]]; then
            continue
        fi
        HAS_ERRORS=true

        error_count=$(count_tsc_errors "$output")
        TOTAL_ERRORS=$((TOTAL_ERRORS + error_count))

        echo "$output" > "$RESULTS_DIR/$repo_key-errors.txt"
        printf "%s\t%s\t%s\n" "$repo_key" "$repo" "$error_count" >> "$RESULTS_DIR/error-summary.txt"
    else
        printf "%s\t%s\t0\n" "$repo_key" "$repo" >> "$RESULTS_DIR/error-summary.txt"
    fi
done < <(sort -u "$CACHE_DIR/affected-repos.txt" 2>/dev/null)

# The nearest directory above a .py file that holds a pyproject.toml.
python_project_of() {
    local dir
    dir="$(dirname "$1")"
    while [[ "$dir" != "/" && "$dir" != "." ]]; do
        [[ -f "$dir/pyproject.toml" ]] && { echo "$dir"; return 0; }
        dir="$(dirname "$dir")"
    done
    return 1
}

# The project's own tool from its .venv, else one on the PATH. mypy outside the
# project's environment cannot resolve the project's imports, so it runs only from the .venv.
python_tool() {
    local project="$1" tool="$2"
    if [[ -x "$project/.venv/bin/$tool" ]]; then
        echo "$project/.venv/bin/$tool"
    elif [[ "$tool" != "mypy" ]]; then
        command -v "$tool" 2>/dev/null
    fi
}

PY_REPORT=""
PY_PAIRS=$(grep -E '\.py$' <<< "$NEW_FILES" | while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    project=$(python_project_of "$f") && printf '%s\t%s\n' "$project" "${f#"$project"/}"
done)
while IFS= read -r project; do
    [[ -z "$project" ]] && continue
    files=()
    while IFS=$'\t' read -r p f; do
        [[ "$p" == "$project" ]] && files+=("$f")
    done <<< "$PY_PAIRS"
    pyproject="$project/pyproject.toml"
    checks=()
    { grep -q '^\[tool\.ruff' "$pyproject" || [[ -f "$project/ruff.toml" || -f "$project/.ruff.toml" ]]; } && checks+=(ruff)
    grep -q '^\[tool\.mypy' "$pyproject" && checks+=(mypy)
    { grep -q '^\[tool\.pyright' "$pyproject" || [[ -f "$project/pyrightconfig.json" ]]; } && checks+=(pyright)
    for check in "${checks[@]}"; do
        bin=$(python_tool "$project" "$check")
        [[ -z "$bin" ]] && continue
        if [[ "$check" == "ruff" ]]; then
            output=$(cd "$project" && "$bin" check --quiet -- "${files[@]}" 2>&1)
        else
            output=$(cd "$project" && "$bin" "${files[@]}" 2>&1)
        fi
        if [[ $? -ne 0 ]]; then
            PY_REPORT="${PY_REPORT}
=== $check in $project ===
$(head -20 <<< "$output")"
        fi
    done
done < <(cut -f1 <<< "$PY_PAIRS" | sort -u)

if [[ -n "$PY_REPORT" ]]; then
    {
        echo ""
        echo "## Python Check Errors"
        echo "$PY_REPORT"
        echo ""
        echo "Please fix these errors directly in the affected files."
        echo ""
    } >&2
fi

if [[ "$HAS_ERRORS" == "true" ]]; then
    > "$CACHE_DIR/last-errors.txt"
    while IFS=$'\t' read -r repo_key repo_name error_count; do
        [[ -z "$repo_key" ]] && continue
        if [[ "$error_count" -gt 0 ]] && [[ -f "$RESULTS_DIR/$repo_key-errors.txt" ]]; then
            echo "=== Errors in $repo_name ===" >> "$CACHE_DIR/last-errors.txt"
            cat "$RESULTS_DIR/$repo_key-errors.txt" >> "$CACHE_DIR/last-errors.txt"
            echo "" >> "$CACHE_DIR/last-errors.txt"
        fi
    done < "$RESULTS_DIR/error-summary.txt"

    AFFECTED_REPOS=$(cat "$CACHE_DIR/affected-repos.txt" 2>/dev/null | sort -u | tr '\n' ' ')
    TSC_COMMANDS=$(cat "$CACHE_DIR/commands.txt" 2>/dev/null || echo "")
    ERROR_PREVIEW=$(grep "error TS" "$CACHE_DIR/last-errors.txt" 2>/dev/null | head -5)

    if [[ $TOTAL_ERRORS -ge ${AUTO_ERROR_THRESHOLD:-5} ]]; then
        echo "" >&2
        echo "## TypeScript Build Errors Detected" >&2
        echo "" >&2
        echo "Found $TOTAL_ERRORS TypeScript errors across the following repos:" >&2
        while IFS=$'\t' read -r _ repo count; do
            if [[ $count -gt 0 ]]; then
                echo "- $repo: $count errors" >&2
            fi
        done < "$RESULTS_DIR/error-summary.txt"
        echo "" >&2
        echo "Please use the writer agent for small fixes or the builder agent for larger ones to fix these errors systematically." >&2
        echo "" >&2
    else
        echo "" >&2
        echo "## Minor TypeScript Errors" >&2
        echo "" >&2
        echo "Found $TOTAL_ERRORS TypeScript error(s). Here are the details:" >&2
        echo "" >&2
        sed 's/^/  /' "$CACHE_DIR/last-errors.txt" >&2
        echo "" >&2
        echo "Please fix these errors directly in the affected files." >&2
        echo "" >&2
    fi

    cat << RESOLUTION

================================================================================
BUILD ERROR RESOLUTION NEEDED
================================================================================

ERRORS DETECTED: $TOTAL_ERRORS TypeScript errors
AFFECTED AREAS: $AFFECTED_REPOS

RECOMMENDED ACTION:
Use the writer agent for small fixes or the builder agent for larger ones to fix these TypeScript errors automatically.

TSC COMMANDS FOR VERIFICATION:
$TSC_COMMANDS

ERROR PREVIEW:
$ERROR_PREVIEW
$([ "${TOTAL_ERRORS:-0}" -gt 5 ] && echo "... and $((TOTAL_ERRORS - 5)) more errors")

================================================================================
RESOLUTION

    exit 1
fi
[[ -n "$PY_REPORT" ]] && exit 1
exit 0
