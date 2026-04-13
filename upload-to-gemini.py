#!/usr/bin/env python3
"""Upload a video file to Gemini File API and return the file URI once ACTIVE.

Zero external dependencies — uses only stdlib (urllib, json, etc.).
"""

import json
import os
import sys
import time
import urllib.request
import urllib.error

ENV_PATH = os.path.expanduser("~/.openclaw/.env")
BASE_URL = "https://generativelanguage.googleapis.com"
UPLOAD_URL = f"{BASE_URL}/upload/v1beta/files"
FILES_URL = f"{BASE_URL}/v1beta/files"
POLL_INTERVAL = 2
POLL_TIMEOUT = 120
MAX_FILE_SIZE = 2 * 1024 * 1024 * 1024  # 2 GB


def load_api_key():
    """Read GEMINI_API_KEY from ~/.openclaw/.env."""
    if not os.path.isfile(ENV_PATH):
        sys.exit(f"Error: {ENV_PATH} not found")

    with open(ENV_PATH) as f:
        for line in f:
            line = line.strip()
            if line.startswith("GEMINI_API_KEY="):
                value = line.split("=", 1)[1].strip().strip('"').strip("'")
                if value:
                    return value

    sys.exit("Error: GEMINI_API_KEY not found in ~/.openclaw/.env")


def _http(method, url, headers=None, data=None):
    """Make an HTTP request, return (status, headers, body_bytes)."""
    headers = headers or {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        resp = urllib.request.urlopen(req)
        return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


def upload_file(filepath, api_key):
    """Upload video via resumable upload protocol, return file name."""
    file_size = os.path.getsize(filepath)
    if file_size > MAX_FILE_SIZE:
        sys.exit(f"Error: file too large ({file_size} bytes, max {MAX_FILE_SIZE})")

    ext = os.path.splitext(filepath)[1].lower()
    mime_map = {
        ".mp4": "video/mp4",
        ".mov": "video/quicktime",
        ".avi": "video/x-msvideo",
        ".webm": "video/webm",
        ".mkv": "video/x-matroska",
    }
    mime_type = mime_map.get(ext, "video/mp4")

    # Step 1: Initiate resumable upload
    display_name = os.path.basename(filepath)
    metadata = json.dumps({"file": {"display_name": display_name}}).encode()

    status, resp_headers, body = _http(
        "POST",
        f"{UPLOAD_URL}?key={api_key}",
        headers={
            "X-Goog-Upload-Protocol": "resumable",
            "X-Goog-Upload-Command": "start",
            "X-Goog-Upload-Header-Content-Length": str(file_size),
            "X-Goog-Upload-Header-Content-Type": mime_type,
            "Content-Type": "application/json",
        },
        data=metadata,
    )

    if status != 200:
        sys.exit(f"Error: upload init failed ({status}): {body.decode()}")

    upload_url = resp_headers.get("X-Goog-Upload-URL") or resp_headers.get("x-goog-upload-url")
    if not upload_url:
        sys.exit(f"Error: no upload URL in response headers: {resp_headers}")

    # Step 2: Upload file bytes
    with open(filepath, "rb") as f:
        file_data = f.read()

    status, _, body = _http(
        "PUT",
        upload_url,
        headers={
            "Content-Length": str(file_size),
            "X-Goog-Upload-Offset": "0",
            "X-Goog-Upload-Command": "upload, finalize",
        },
        data=file_data,
    )

    if status != 200:
        sys.exit(f"Error: upload failed ({status}): {body.decode()}")

    result = json.loads(body)
    file_info = result.get("file", {})
    file_name = file_info.get("name")
    if not file_name:
        sys.exit(f"Error: no file name in upload response: {json.dumps(result)}")

    return file_name, file_info


def poll_until_active(file_name, api_key):
    """Poll file status until ACTIVE or timeout."""
    # file_name is like "files/abc123" — use base URL to avoid /files/files/
    url_base = f"{BASE_URL}/v1beta"
    start = time.time()
    while time.time() - start < POLL_TIMEOUT:
        status, _, body = _http("GET", f"{url_base}/{file_name}?key={api_key}")
        if status != 200:
            sys.exit(f"Error: status check failed ({status}): {body.decode()}")

        info = json.loads(body)
        state = info.get("state", "UNKNOWN")

        if state == "ACTIVE":
            return info.get("uri", "")

        if state == "FAILED":
            sys.exit(f"Error: file processing failed: {json.dumps(info)}")

        print(f"Waiting for file processing... state={state}", file=sys.stderr)
        time.sleep(POLL_INTERVAL)

    sys.exit(f"Error: timeout ({POLL_TIMEOUT}s) waiting for file to become ACTIVE")


def delete_file(file_name, api_key):
    """Delete a file from Gemini File API."""
    url_base = f"{BASE_URL}/v1beta"
    status, _, body = _http("DELETE", f"{url_base}/{file_name}?key={api_key}")
    if status not in (200, 204):
        print(f"Warning: delete failed ({status}): {body.decode()}", file=sys.stderr)
        return False
    return True


def main():
    if len(sys.argv) < 2:
        print("Usage: upload-to-gemini.py <video_file> [--delete <file_name>]", file=sys.stderr)
        sys.exit(1)

    api_key = load_api_key()

    # Handle delete mode
    if sys.argv[1] == "--delete" and len(sys.argv) >= 3:
        file_name = sys.argv[2]
        success = delete_file(file_name, api_key)
        print(json.dumps({"deleted": success, "file_name": file_name}))
        return

    filepath = sys.argv[1]
    if not os.path.isfile(filepath):
        sys.exit(f"Error: file not found: {filepath}")

    # Upload
    file_name, file_info = upload_file(filepath, api_key)
    print(f"Uploaded as {file_name}, polling status...", file=sys.stderr)

    # Poll until active
    file_uri = poll_until_active(file_name, api_key)

    # Output JSON with file details
    output = {
        "file_name": file_name,
        "file_uri": file_uri,
        "mime_type": file_info.get("mimeType", ""),
        "state": "ACTIVE",
    }
    print(json.dumps(output))


if __name__ == "__main__":
    main()
