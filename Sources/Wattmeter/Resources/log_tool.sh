#!/bin/sh
# Opt-in usage counts. Never persist commands, contents, tool responses or raw events.
exec 2>/dev/null
umask 077
case "$1" in pre|post) ;; *) exit 0 ;; esac
out="${0%/*}/../wattmeter_tools.jsonl"
jq -ce --arg phase "$1" '
  (.tool_name // .tool) as $tool | select($tool | type == "string") |
  {ts: (now | todateiso8601), phase: $phase, tool: $tool,
   filePath: (.tool_input.file_path // .tool_input.path // .tool_input.filename // null),
   invocation: .tool_use_id}
' >> "$out"
exit 0
