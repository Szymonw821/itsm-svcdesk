#!/usr/bin/env bash
# ai-generated: 60% - the course's send.sh, with jq replaced by python3 (jq is not installed here) by Claude Code
# send.sh - Stretch 2 (DATA-SPEC.md D-22): sends every line of requests.jsonl to Alternator with curl, in order, and
# prints each answer's body on one line - responses.jsonl's line i is the answer to requests.jsonl's line i.
#   bash stretch/alternator/send.sh < stretch/alternator/requests.jsonl > stretch/alternator/responses.jsonl
set -euo pipefail
url=${1:-http://127.0.0.1:8000/}
while IFS= read -r line || [[ -n $line ]]; do
  [[ -z ${line//[[:space:]]/} ]] && continue
  target=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["target"])' "$line")
  body=$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["body"], separators=(",",":")))' "$line")
  curl -sS "$url" -H "X-Amz-Target: $target" -H 'Content-Type: application/x-amz-json-1.0' -d "$body"
  echo
done
