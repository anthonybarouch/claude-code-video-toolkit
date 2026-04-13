#!/usr/bin/env bash
# test-analyze.sh — Test suite for analyze-video.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ANALYZE="$SCRIPT_DIR/analyze-video.sh"
PASS=0
FAIL=0

green() { echo -e "\033[32m$*\033[0m"; }
red() { echo -e "\033[31m$*\033[0m"; }

run_test() {
    local name="$1"
    shift
    echo -n "TEST: $name ... "
    if "$@"; then
        green "PASS"
        ((PASS++))
    else
        red "FAIL"
        ((FAIL++))
    fi
}

# --- Test: Invalid URL ---
test_invalid_url() {
    local output
    output=$("$ANALYZE" "https://www.youtube.com/watch?v=123" 2>&1) && return 1
    echo "$output" | grep -qi "invalide" && return 0
    return 1
}

# --- Test: No argument ---
test_no_argument() {
    local output
    output=$("$ANALYZE" 2>&1) && return 1
    echo "$output" | grep -qi "usage" && return 0
    return 1
}

# --- Test: Cleanup after run ---
test_cleanup() {
    # /tmp/openclaw-video/ should not exist after a run (even failed)
    "$ANALYZE" "https://www.instagram.com/reel/INVALID_ID_12345/" >/dev/null 2>&1 || true
    [[ ! -d "/tmp/openclaw-video" ]] && return 0
    return 1
}

# --- Test: Full E2E with real Reel ---
test_e2e_real_reel() {
    local output
    output=$("$ANALYZE" "https://www.instagram.com/reel/DXEt2v8iO-j/" 2>/dev/null)
    if [[ $? -ne 0 ]]; then
        echo "  Script exited with error" >&2
        return 1
    fi

    # Validate JSON
    if ! echo "$output" | jq . >/dev/null 2>&1; then
        echo "  Invalid JSON output" >&2
        return 1
    fi

    # Check required fields
    local checks=(
        ".source_url"
        ".video_id"
        ".analysis"
        ".analysis.summary"
        ".model_used"
        ".analyzed_at"
    )

    for field in "${checks[@]}"; do
        local val
        val=$(echo "$output" | jq -r "$field // empty")
        if [[ -z "$val" ]]; then
            echo "  Missing field: $field" >&2
            return 1
        fi
    done

    return 0
}

# --- Run tests ---
echo "=== analyze-video.sh test suite ==="
echo ""

run_test "Invalid URL returns error" test_invalid_url
run_test "No argument shows usage" test_no_argument
run_test "Cleanup after failed run" test_cleanup

echo ""
echo "--- E2E test (requires network + API key) ---"
run_test "Full analysis of real Reel" test_e2e_real_reel

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[[ $FAIL -eq 0 ]] && exit 0 || exit 1
