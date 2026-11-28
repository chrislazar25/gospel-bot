#!/usr/bin/env bash
# Keeps a private record of what the agent did in a Benny run.
#
#   trace.sh pack STAGE OUTCOME   In the agent's job: bundle and encrypt the trace and hand it on as job outputs.
#   trace.sh render BUNDLE        Print a bundle as a readable Markdown page.
#   trace.sh save                 In a job that runs no agent: push the bundles to the private traces repository.
#   trace.sh credit STAGE FILE    Print the line that names the harness, model and reasoning level of a run.
#   trace.sh url STAGE            Print where this run's trace for STAGE is saved.
#   trace.sh open KEY             Decrypt a packed bundle from stdin with the private key file KEY.
#
# The repository is public, so a trace never goes to the log or to an artifact. It travels as a job output, and the
# consuming step prints its env in the public log, so the bundle is encrypted to trace-key.pem first. Only the save
# job holds the private half and the traces repository's deploy key, and it runs no agent.
set -euo pipefail
umask 077

here=$(dirname -- "$0")
# GitHub's published SSH host key for github.com.
github_host_key='github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'

seal() {
  local pass
  pass=$(openssl rand -hex 32)
  printf '%s' "$pass" | openssl pkeyutl -encrypt -pubin -inkey "${BENNY_TRACE_PUBLIC_KEY:-$here/trace-key.pem}" \
    -pkeyopt rsa_padding_mode:oaep | base64 | tr -d '\n'
  printf '.'
  gzip -9 | BENNY_TRACE_PASS="$pass" openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:BENNY_TRACE_PASS | base64 | tr -d '\n'
}

unseal() {
  local sealed="$1" key="$2" pass
  pass=$(printf '%s' "${sealed%%.*}" | base64 -d | openssl pkeyutl -decrypt -inkey "$key" -pkeyopt rsa_padding_mode:oaep)
  printf '%s' "${sealed#*.}" | base64 -d | BENNY_TRACE_PASS="$pass" openssl enc -d -aes-256-cbc -pbkdf2 -pass env:BENNY_TRACE_PASS |
    gzip -dc | head -c 20000000
}

trace_path() { printf 'issues/%s/run-%s-%s-%s.md' "$ISSUE" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$1"; }
trace_url() { printf 'https://github.com/%s/blob/main/%s' "$TRACES_REPO" "$(trace_path "$1")"; }

pack() {
  local stage="$1" outcome="$2" dir="$RUNNER_TEMP/benny" out="$RUNNER_TEMP/benny-trace"
  local events="$dir/$stage.ndjson" stderr="$dir/$stage.stderr" run="$dir/$stage-run.json"
  # Without run details OpenCode never started, so there is nothing to keep.
  [[ -s "$run" ]] || { echo "Benny kept no $stage trace because the agent never started."; return 0; }
  mkdir -p "$out"
  touch "$events" "$stderr"
  local withheld=false
  if ! bash "${BENNY_SCAN_SECRETS:-$here/scan-secrets.sh}" "$events" "$stderr"; then
    withheld=true
    : > "$events"
    : > "$stderr"
  fi
  # The save job reads a bundle from one environment variable, and Linux caps one string at 128 KiB.
  # Long strings are cut until the bundle fits, so a trace of a long run keeps every step but less of each.
  local cap
  for cap in 0 4000 1000 250 60; do
    jq -Rn --slurpfile run "$run" --rawfile stderr "$stderr" --arg stage "$stage" --arg outcome "$outcome" \
      --argjson withheld "$withheld" --argjson cap "$cap" '
      def cut: if $cap > 0 then walk(if type == "string" and length > $cap then .[0:$cap] + " [cut]" else . end) else . end;
      {run: ($run[0] + {stage: $stage, outcome: $outcome}), withheld: $withheld, cut: (if $cap > 0 then $cap else null end),
       stderr: ($stderr | .[-8000:] | cut),
       events: [inputs | fromjson? // {type: "unparsed", part: {text: .}} | cut]}' "$events" |
      seal > "$out/$stage.b64"
    (( $(wc -c < "$out/$stage.b64") <= 120000 )) && break
  done
  if (( $(wc -c < "$out/$stage.b64") > 120000 )); then
    jq -n --slurpfile run "$run" --arg stage "$stage" --arg outcome "$outcome" \
      '{run: ($run[0] + {stage: $stage, outcome: $outcome}), withheld: false, too_large: true, stderr: "", events: []}' |
      seal > "$out/$stage.b64"
  fi
  {
    echo "trace=$(cat "$out/$stage.b64")"
    echo "run_info=$(jq -c --arg stage "$stage" '. + {stage: $stage}' "$run" | base64 | tr -d '\n')"
  } >> "$GITHUB_OUTPUT"
  jq -Rrn '[inputs | fromjson? // empty] as $e
    | ($e | map(select(.type == "step_finish") | .part)) as $steps
    | "Benny trace: \($steps | length) steps, \($e | map(select(.type == "tool_use")) | length) tool calls, "
      + "\($steps | map(.tokens.input // 0) | add // 0) tokens in, \($steps | map(.tokens.output // 0) | add // 0) out, "
      + "cost $\(($steps | map(.cost // 0) | add // 0) * 10000 | round / 10000). The full trace is saved privately."' "$events"
  if [[ "$withheld" == true ]]; then echo "::warning::The $stage trace looked like it held a secret, so only its run details were kept."; fi
}

render() {
  jq -r --arg run_url "${RUN_URL:-}" --arg issue "${ISSUE:-}" '
    def pre: "<pre>" + (tostring | @html) + "</pre>";
    def quote: split("\n") | map("> " + .) | join("\n");
    (.events | map(.timestamp // empty) | min // 0) as $t0
    | (.events | map(select(.type == "step_finish") | .part)) as $steps
    | (.events | map(select(.type == "tool_use")) | length) as $tools
    | [ "# Benny \(.run.stage) for issue #\($issue)", "",
        "| | |", "|---|---|",
        "| Harness | \(.run.harness) \(.run.version) |",
        "| Model | `\(.run.model)` |",
        "| Reasoning | \(.run.reasoning) |",
        "| Outcome | \(.run.outcome) |",
        "| Steps | \($steps | length) |",
        "| Tool calls | \($tools) |",
        "| Tokens | \($steps | map(.tokens.input // 0) | add // 0) in, \($steps | map(.tokens.output // 0) | add // 0) out, \($steps | map(.tokens.cache.read // 0) | add // 0) cached |",
        "| Cost | $\(($steps | map(.cost // 0) | add // 0) * 10000 | round / 10000) |",
        "| Workflow run | \($run_url) |", "",
        (if .withheld then "**The trace looked like it held a secret, so only the run details were kept.**\n" else empty end),
        (if .too_large then "**The trace was too large to hand on, so only the run details were kept.**\n" else empty end),
        (if .cut then "Strings longer than \(.cut) characters were cut so the trace fits in one job output.\n" else empty end),
        "## Timeline", "" ]
      + [ .events as $events | foreach range(0; $events | length) as $i ({step: 0};
            ($events[$i]) as $e | .step += (if $e.type == "step_start" then 1 else 0 end) | .e = $e;
            .e as $e | (if $e.timestamp then "+\((($e.timestamp - $t0) / 1000) | floor)s " else "" end) as $at
            | if $e.type == "step_start" then "### Step \(.step)\n"
              elif $e.type == "reasoning" then "<details><summary>\($at)Thinking</summary>\n\n\($e.part.text | pre)\n</details>\n"
              elif $e.type == "text" then "\($at)**Reply**\n\n\($e.part.text | quote)\n"
              elif $e.type == "tool_use" then
                ($e.part.state // {}) as $s
                | "\($at)**Tool `\($e.part.tool)`**, \($s.status // "unknown")\n\n\($s.input // {} | tojson | pre)\n"
                  + (if $s.error then "Error:\n\n\($s.error | pre)\n"
                     else "<details><summary>Output (\($s.output // "" | tostring | length) characters)</summary>\n\n\($s.output // "" | pre)\n</details>\n" end)
              elif $e.type == "step_finish" then
                "<sub>\($at)Step ended: \($e.part.reason // "done"), \($e.part.tokens.input // 0) tokens in, \($e.part.tokens.output // 0) out</sub>\n"
              elif $e.type == "error" then "\($at)**Error**\n\n\($e.error | pre)\n"
              else "\($at)**\($e.type)**\n\n\($e.part.text // $e | pre)\n" end ) ]
      + (if (.stderr | length) > 0 then ["## OpenCode stderr", "", (.stderr | pre)] else [] end)
    | join("\n")' "$1"
}

save() {
  local work key known pushed=false
  work=$(mktemp -d)
  trap 'rm -rf "$work"' RETURN
  [[ -n "${TRIAGE_TRACE:-}${FIX_TRACE:-}" ]] || { echo 'No trace reached this job.'; return 0; }
  key="$work/key" known="$work/known_hosts"
  printf '%s\n' "$DEPLOY_KEY" > "$key"
  printf '%s\n' "$DECRYPT_KEY" > "$work/decrypt.pem"
  printf '%s\n' "$github_host_key" > "$known"
  export GIT_SSH_COMMAND="ssh -i $key -o IdentitiesOnly=yes -o UserKnownHostsFile=$known -o StrictHostKeyChecking=yes"
  git clone --quiet --depth 1 "git@github.com:$TRACES_REPO.git" "$work/repo"
  local name b64 stage page
  for name in TRIAGE_TRACE FIX_TRACE; do
    b64="${!name:-}"
    [[ -n "$b64" ]] || continue
    # A bundle came from a job that ran the agent, so it is read as data and capped as it is unpacked.
    unseal "$b64" "$work/decrypt.pem" > "$work/bundle.json" || { echo "::warning::Could not decrypt $name."; continue; }
    jq -e '.run | (.stage | IN("triage", "fix", "editorial"))' "$work/bundle.json" > /dev/null || {
      echo "::warning::$name was not a Benny trace bundle."; continue; }
    stage=$(jq -r '.run.stage' "$work/bundle.json")
    page="$work/repo/$(trace_path "$stage")"
    mkdir -p "$(dirname -- "$page")"
    render "$work/bundle.json" > "$page"
    jq . "$work/bundle.json" > "${page%.md}.json"
  done
  git -C "$work/repo" add -A
  if git -C "$work/repo" diff --cached --quiet; then echo 'No Benny trace was saved.'; return 0; fi
  git -C "$work/repo" -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit --quiet -m "Benny traces for issue #$ISSUE, run $GITHUB_RUN_ID attempt $GITHUB_RUN_ATTEMPT"
  # Runs for other issues push here too, so a rejected push replays this commit on theirs.
  for _ in 1 2 3 4 5; do
    if git -C "$work/repo" push --quiet origin HEAD:main; then pushed=true; break; fi
    git -C "$work/repo" pull --quiet --rebase origin main
  done
  [[ "$pushed" == true ]] || { echo '::error::Could not save the Benny traces.'; return 1; }
  echo "Saved the Benny traces privately under issues/$ISSUE in $TRACES_REPO."
}

credit() {
  local stage="$1" file="$2"
  # The details came from a job that ran the agent, so each one must look like a plain name before it is shown.
  jq -er --arg url "$(trace_url "$stage")" '
    def plain: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9 ._/:+-]{0,79}$");
    if (.harness | plain) and (.version | plain) and (.model | plain) and (.reasoning | plain)
    then "Ran on \(.harness) \(.version), `\(.model)`, reasoning \(.reasoning). [Private trace](\($url))"
    else error("unexpected run details") end' "$file" 2>/dev/null ||
    printf '[Private trace](%s)\n' "$(trace_url "$stage")"
}

case "${1:-}" in
  pack) pack "$2" "$3" ;;
  render) render "$2" ;;
  save) save ;;
  credit) credit "$2" "$3" ;;
  url) trace_url "$2"; echo ;;
  open) unseal "$(cat)" "$2" ;;
  *) echo 'Usage: trace.sh pack STAGE OUTCOME | render BUNDLE | save | credit STAGE FILE | url STAGE | open KEY' >&2; exit 2 ;;
esac
