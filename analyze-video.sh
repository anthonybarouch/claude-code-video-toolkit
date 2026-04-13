#!/usr/bin/env bash
# analyze-video.sh — Download an Instagram video and analyze it with Gemini
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="/tmp/openclaw-video"
ENV_FILE="$HOME/.openclaw/.env"
GEMINI_MODEL="gemini-2.5-flash"
PROMPT_FILE="$SCRIPT_DIR/prompts/video-analysis.txt"
UPLOAD_SCRIPT="$SCRIPT_DIR/upload-to-gemini.py"

# --- Helpers ---
log() { echo "[analyze-video] $*" >&2; }
die() { echo "Error: $*" >&2; exit "${2:-1}"; }

cleanup() {
    if [[ -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
        log "Cleaned up $TMP_DIR"
    fi
    # Delete Gemini file if we have the name
    if [[ -n "${GEMINI_FILE_NAME:-}" ]]; then
        log "Deleting file from Gemini API..."
        python3 "$UPLOAD_SCRIPT" --delete "$GEMINI_FILE_NAME" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

# --- Load API key ---
load_api_key() {
    if [[ ! -f "$ENV_FILE" ]]; then
        die "$ENV_FILE not found" 1
    fi
    GEMINI_API_KEY=$(grep '^GEMINI_API_KEY=' "$ENV_FILE" | head -1 | cut -d'=' -f2- | tr -d '"' | tr -d "'")
    if [[ -z "$GEMINI_API_KEY" ]]; then
        die "GEMINI_API_KEY not found in $ENV_FILE" 1
    fi
    export GEMINI_API_KEY
}

# --- STEP 1: Validate URL ---
validate_url() {
    local url="$1"
    if [[ ! "$url" =~ instagram\.com/(reel|p|stories|reels)/ ]]; then
        die "URL Instagram invalide: $url" 1
    fi
}

# --- STEP 2: Download video ---
download_video() {
    local url="$1"
    mkdir -p "$TMP_DIR"

    log "Downloading video..."
    if yt-dlp -q -o "$TMP_DIR/%(id)s.%(ext)s" "$url" 2>/dev/null; then
        log "Download OK"
        return 0
    fi

    log "Retry with cookies from Safari..."
    if yt-dlp -q --cookies-from-browser safari -o "$TMP_DIR/%(id)s.%(ext)s" "$url" 2>/dev/null; then
        log "Download OK (with cookies)"
        return 0
    fi

    die "Download echoue" 2
}

# --- STEP 3: Extract metadata ---
extract_metadata() {
    local url="$1"
    log "Extracting metadata..."

    local json_data
    json_data=$(yt-dlp --dump-json "$url" 2>/dev/null || yt-dlp --cookies-from-browser safari --dump-json "$url" 2>/dev/null) || die "Metadata extraction failed" 3

    VIDEO_ID=$(echo "$json_data" | jq -r '.id // empty')
    UPLOADER=$(echo "$json_data" | jq -r '.uploader // .channel // empty')
    DESCRIPTION=$(echo "$json_data" | jq -r '.description // empty')
    TIMESTAMP=$(echo "$json_data" | jq -r '.timestamp // empty')
    DURATION=$(echo "$json_data" | jq -r '.duration // 0')
    LIKE_COUNT=$(echo "$json_data" | jq -r '.like_count // 0')

    # Extract hashtags from description
    HASHTAGS=$(echo "$DESCRIPTION" | grep -oE '#[[:alnum:]_]+' | jq -R -s 'split("\n") | map(select(length > 0))') || HASHTAGS="[]"

    # Convert timestamp to ISO date
    if [[ -n "$TIMESTAMP" && "$TIMESTAMP" != "null" ]]; then
        PUBLISHED_AT=$(date -r "$TIMESTAMP" -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
    else
        PUBLISHED_AT=""
    fi

    # Find the downloaded video file
    VIDEO_FILE=$(find "$TMP_DIR" -type f \( -name "*.mp4" -o -name "*.webm" -o -name "*.mkv" -o -name "*.mov" \) | head -1)
    if [[ -z "$VIDEO_FILE" ]]; then
        die "No video file found in $TMP_DIR" 3
    fi

    log "Video: $VIDEO_FILE (ID: $VIDEO_ID)"
}

# --- STEP 4: Upload to Gemini ---
upload_to_gemini() {
    log "Uploading to Gemini File API..."

    local upload_result
    upload_result=$(python3 "$UPLOAD_SCRIPT" "$VIDEO_FILE") || die "Gemini upload failed" 4

    GEMINI_FILE_URI=$(echo "$upload_result" | jq -r '.file_uri')
    GEMINI_FILE_NAME=$(echo "$upload_result" | jq -r '.file_name')
    GEMINI_MIME_TYPE=$(echo "$upload_result" | jq -r '.mime_type')

    if [[ -z "$GEMINI_FILE_URI" || "$GEMINI_FILE_URI" == "null" ]]; then
        die "No file_uri returned from Gemini" 4
    fi

    log "File ready: $GEMINI_FILE_NAME"
}

# --- STEP 5: Call Gemini generateContent ---
analyze_with_gemini() {
    log "Analyzing video with $GEMINI_MODEL..."

    local system_prompt
    system_prompt=$(cat "$PROMPT_FILE")

    local request_body
    request_body=$(jq -n \
        --arg model "$GEMINI_MODEL" \
        --arg system "$system_prompt" \
        --arg file_uri "$GEMINI_FILE_URI" \
        --arg mime_type "$GEMINI_MIME_TYPE" \
        '{
            "system_instruction": {
                "parts": [{"text": $system}]
            },
            "contents": [{
                "parts": [{
                    "file_data": {
                        "mime_type": $mime_type,
                        "file_uri": $file_uri
                    }
                }]
            }],
            "generationConfig": {
                "response_mime_type": "application/json",
                "temperature": 0.2
            }
        }')

    local api_url="https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODEL}:generateContent?key=${GEMINI_API_KEY}"

    local response
    response=$(curl -s -X POST "$api_url" \
        -H "Content-Type: application/json" \
        -d "$request_body") || die "Gemini API call failed" 5

    # Check for errors
    local error_msg
    error_msg=$(echo "$response" | jq -r '.error.message // empty')
    if [[ -n "$error_msg" ]]; then
        die "Gemini API error: $error_msg" 5
    fi

    # Extract the text content from the response
    ANALYSIS_JSON=$(echo "$response" | jq -r '.candidates[0].content.parts[0].text // empty')
    if [[ -z "$ANALYSIS_JSON" ]]; then
        die "No analysis returned from Gemini. Response: $(echo "$response" | jq -c .)" 5
    fi

    # Validate it's valid JSON
    if ! echo "$ANALYSIS_JSON" | jq . >/dev/null 2>&1; then
        # Try to extract JSON from markdown code block
        local cleaned
        cleaned=$(echo "$ANALYSIS_JSON" | sed 's/^```json//;s/^```//;s/```$//' | tr -d '\r')
        if echo "$cleaned" | jq . >/dev/null 2>&1; then
            ANALYSIS_JSON="$cleaned"
        else
            die "Gemini returned invalid JSON: $ANALYSIS_JSON" 5
        fi
    fi

    log "Analysis complete"
}

# --- STEP 6: Build final output ---
build_output() {
    local analyzed_at
    analyzed_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    jq -n \
        --arg source_url "$SOURCE_URL" \
        --arg video_id "$VIDEO_ID" \
        --arg account "$UPLOADER" \
        --arg caption "$DESCRIPTION" \
        --argjson hashtags "$HASHTAGS" \
        --argjson duration "${DURATION:-0}" \
        --arg published_at "$PUBLISHED_AT" \
        --argjson like_count "${LIKE_COUNT:-0}" \
        --argjson analysis "$ANALYSIS_JSON" \
        --arg model_used "$GEMINI_MODEL" \
        --arg analyzed_at "$analyzed_at" \
        '{
            source_url: $source_url,
            video_id: $video_id,
            account: $account,
            caption: $caption,
            hashtags: $hashtags,
            duration_seconds: $duration,
            published_at: $published_at,
            like_count: $like_count,
            analysis: $analysis,
            model_used: $model_used,
            analyzed_at: $analyzed_at
        }'
}

# --- Main ---
main() {
    if [[ $# -lt 1 ]]; then
        echo "Usage: $0 <instagram_url>" >&2
        exit 1
    fi

    SOURCE_URL="$1"
    GEMINI_FILE_NAME=""

    load_api_key
    validate_url "$SOURCE_URL"
    download_video "$SOURCE_URL"
    extract_metadata "$SOURCE_URL"
    upload_to_gemini
    analyze_with_gemini
    build_output
}

main "$@"
