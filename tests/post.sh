#!/usr/bin/env bash
# Runs the "Post the review" step of review.yml against a fake gh and checks what it would post.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT

yq '.jobs.review.steps[] | select(.name == "Post the review") | .run' "$root/.github/workflows/review.yml" > "$work/step.sh"
[ "$(cat "$work/step.sh")" != null ] && [ -s "$work/step.sh" ] || { echo "no 'Post the review' step in review.yml"; exit 1; }

[ "$(yq '.jobs.review.steps[] | select(.name == "Post the review") | .shell' "$root/.github/workflows/review.yml")" = bash ] || { echo "the step must name shell: bash, which runs it with pipefail as this test does"; exit 1; }

mkdir "$work/bin"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Records each call with its argument boundaries, keeps what a POST sends and fails it with the
# HTTP status post_rc gives for that call, and answers a GET from the fixture for its endpoint
# through the caller's own --jq.
{ printf '%s\t' "$@"; printf '\n'; } >> "$FAKE/calls"
method=GET input= filter= args="$*"
while [ $# -gt 0 ]; do
  case "$1" in
    -X|--method) method=$2; shift 2 ;;
    --input) input=$2; shift 2 ;;
    --jq|-q) filter=$2; shift 2 ;;
    *) shift ;;
  esac
done
# The status comment is kept apart from the reviews: created through the issue's comments,
# rewritten through the comment's own id.
case "$method $args" in
  "POST "*issues/7/comments*|"PATCH "*issues/comments/*)
    cat > "$FAKE/status.json"
    echo "$args" > "$FAKE/status_call"
    exit 0 ;;
esac
if [ "$method" = POST ]; then
  n=$(($(cat "$FAKE/posts") + 1)); echo "$n" > "$FAKE/posts"
  if [ -z "$input" ] || [ "$input" = - ]; then cat > "$FAKE/payload.$n.json"; else cp "$input" "$FAKE/payload.$n.json"; fi
  status=$(sed -n "${n}p" "$FAKE/post_rc")
  [ -z "$status" ] && exit 0
  echo "gh: refused (HTTP $status)" >&2
  exit 1
fi
case "$args" in
  *pulls/7/reviews*) src="$FAKE/reviews.json" ;;
  *issues/7/comments*) src="$FAKE/issue_comments.json" ;;
  *) src="$FAKE/comments.json" ;;
esac
if [ -n "$filter" ]; then jq -r "$filter" "$src"; else cat "$src"; fi
EOF
chmod +x "$work/bin/gh"

# src/a.txt: line 2 is an added line that reads like a file header, lines 5-10 sit between the
# hunks, and the second hunk ends at line 13 after a removed line and a no-newline note.
# gone.txt has no line on the new side. The last file's header ends with the tab git adds for
# a path with a space.
cat > "$work/pr.diff" <<'EOF'
diff --git a/src/a.txt b/src/a.txt
index 1111111..2222222 100644
--- a/src/a.txt
+++ b/src/a.txt
@@ -1,3 +1,4 @@
 one
+++ b/src/trap.txt
 two
 three
@@ -10,3 +11,3 @@
-old ten
 ten
+eleven
-twelve
\ No newline at end of file
+twelve
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
--- a/gone.txt
+++ /dev/null
@@ -1,2 +0,0 @@
-x
-y
EOF
printf 'diff --git a/dir/my file.txt b/dir/my file.txt\nindex 1111111..2222222 100644\n--- a/dir/my file.txt\t\n+++ b/dir/my file.txt\t\n@@ -1 +1 @@\n-a\n+b\n' >> "$work/pr.diff"

fails=0
ok() { echo "ok - $1"; }
ng() { echo "NOT OK - $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else ng "$1"; fi; }

# run_step <the model's last reply; empty for a run cut off before it> [review comments on the
#          PR as JSON] [reviews on the PR as JSON] [HTTP status each POST fails with, one per
#          line; an empty line succeeds] [comments on the PR's conversation as JSON]
run_step() {
  export FAKE="$work/fake"
  rm -rf "$FAKE"; mkdir "$FAKE"
  echo 0 > "$FAKE/posts"; : > "$FAKE/calls"
  # An earlier remark with a brace of its own comes before the reply, as in a real run.
  {
    echo '{"type":"step_start","part":{}}'
    echo '{"type":"text","part":{"text":"最後に {\"findings\": []} の形で返します。まず diff を読みます"}}'
    echo '{"type":"tool_use","part":{"tool":"read"}}'
    echo '{"type":"step_finish","part":{"reason":"tool-calls"}}'
    echo '{"type":"step_start","part":{}}'
    [ -z "$1" ] || jq -nc --arg t "$1" '{type: "text", part: {text: $t}}'
    jq -nc --arg r "${FINISH:-stop}" '{type: "step_finish", part: {reason: $r}}'
  } > "$work/events.jsonl"
  printf '%s' "${2:-[]}" > "$FAKE/comments.json"
  printf '%s' "${3:-[]}" > "$FAKE/reviews.json"
  printf '%s' "${4:-}" > "$FAKE/post_rc"
  printf '%s' "${5:-[]}" > "$FAKE/issue_comments.json"
  : > "$work/summary.md"
  rc=0
  PATH="$work/bin:$PATH" GH_TOKEN=t REPO=o/r PR=7 HEAD_SHA=abc123def MODEL=prov/model-x \
    EVENTS="$work/events.jsonl" DIFF="$work/pr.diff" GITHUB_STEP_SUMMARY="$work/summary.md" \
    bash -eo pipefail "$work/step.sh" > "$work/step.out" 2>&1 || rc=$?
  posts=$(cat "$FAKE/posts")
}
payload() { jq -e "$2" "$FAKE/payload.$1.json" > /dev/null; }
# body_line <n> <line>: the n-th posted review's body has exactly this line.
body_line() { jq -r .body "$FAKE/payload.$1.json" | grep -qxF -- "$2"; }

# keys_review <keys JSON> <marker>: a review by the workflow that carries only the keys line.
keys_review() { jq -nc --argjson k "$1" --arg m "$2" '{user: {login: "github-actions[bot]"}, body: ("x\n\n<!-- openrouter-review-keys " + ($k | tojson) + " -->\n" + $m)}'; }
bot='"user":{"login":"github-actions[bot]"}'
mine='<!-- openrouter-review prov/model-x -->'
item7='- `src/a.txt:7` B-seven body'
item13='- `src/a.txt:13` B13 body'
comments='[{'"$bot"',"path":"src/a.txt","line":2,"body":"old '$mine'"},
  {'"$bot"',"path":"src/a.txt","line":13,"body":"from another model <!-- openrouter-review other/model -->"},
  {"user":{"login":"someone"},"path":"src/a.txt","line":13,"body":"copied marker '$mine'"},
  {'"$bot"',"path":"src/a.txt","line":4,"body":"outdated '$mine'","position":null},
  {'"$bot"',"path":"src/a.txt","line":null,"body":"outdated '$mine'"}]'

run_step 'ここまで見ました。
```json
{"findings": [
  {"path": "src/a.txt", "line": 13, "body": "B13 body"},
  {"path": "src/a.txt", "line": 7, "body": "B-seven body"},
  {"path": "src/a.txt", "line": 14, "body": "B14 body"},
  {"path": "gone.txt", "line": 1, "body": "BGONE body"},
  {"path": "src/a.txt", "line": 2, "body": "B2 body"}
]}
```' "$comments"
check "findings: exits 0" '[ "$rc" = 0 ]'
check "findings: one review posted" '[ "$posts" = 1 ]'
check "findings: existing comments are read from the PR" 'grep -q "repos/o/r/pulls/7/comments" "$FAKE/calls"'
check "findings: both lists are read through every page" \
  '[ "$(grep -c "^api'$'\t''--paginate'$'\t''repos/o/r/pulls/7/\(comments\|reviews\)'$'\t''--jq" "$FAKE/calls")" = 2 ]'
check "findings: the review is posted to the PR" 'grep -q "POST'$'\t''repos/o/r/pulls/7/reviews'$'\t''" "$FAKE/calls"'
check "findings: review is a comment on the event head" 'payload 1 ".commit_id == \"abc123def\" and .event == \"COMMENT\""'
check "findings: the one line in the diff becomes the one inline comment" \
  'payload 1 "(.comments | length) == 1 and .comments[0].path == \"src/a.txt\" and .comments[0].line == 13 and .comments[0].side == \"RIGHT\""'
check "findings: the inline comment carries the finding and the marker" \
  'payload 1 ".comments[0].body | contains(\"B13 body\") and contains(\"<!-- openrouter-review prov/model-x -->\")"'
check "findings: the review body carries the marker" 'payload 1 ".body | contains(\"<!-- openrouter-review prov/model-x -->\")"'
check "findings: a line between hunks goes to the review body with its place" 'body_line 1 "$item7"'
check "findings: a deleted file goes to the review body" 'payload 1 ".body | contains(\"BGONE body\")"'
check "findings: a removed line and a no-newline note do not move the numbering" 'payload 1 ".body | contains(\"B14 body\")"'
check "findings: the body names the model" 'payload 1 ".body | contains(\"prov/model-x\")"'
check "findings: a line this reviewer already commented on is dropped" '! grep -q "B2 body" "$FAKE/payload.1.json"'
check "findings: the summary has the head, the model and the counts" \
  'grep -qx "abc123d prov/model-x 行コメント 1 件 / diff の外 3 件 / 既出で省略 1 件" "$work/summary.md"'
check "findings: with no status comment yet, one is created on the PR" 'grep -q "POST.*repos/o/r/issues/7/comments" "$FAKE/status_call"'
check "findings: the status comment is the summary line and its marker" \
  '[ "$(jq -r .body "$FAKE/status.json")" = "abc123d prov/model-x 行コメント 1 件 / diff の外 3 件 / 既出で省略 1 件"$'"'"'\n\n'"'"'"<!-- openrouter-review-status prov/model-x -->" ]'
posted_body=$(jq '.body' "$FAKE/payload.1.json")

off_diff='{"findings": [
  {"path": "src/a.txt", "line": 7, "body": "B-seven body"},
  {"path": "src/a.txt", "line": 14, "body": "B14 body"},
  {"path": "gone.txt", "line": 1, "body": "BGONE body"}
]}'
run_step "$off_diff" '[]' '[{'"$bot"',"body":'"$posted_body"'}, {'"$bot"',"body":null}]'
check "next push: findings the last review listed in its body are not posted again" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'

run_step "$off_diff" '[]' '[{'"$bot"',"body":'"$(jq 'gsub("\n"; "\r\n")' <<< "$posted_body")"'}]'
check "next push, body stored with CRLF: the listed findings are still not posted again" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'

run_step "$off_diff" '[]' '[{"user":{"login":"someone"},"body":'"$posted_body"'}]'
check "copied body: a review from another account does not hide findings" \
  '[ "$posts" = 1 ] && body_line 1 "$item7" && payload 1 ".body | contains(\"B14 body\") and contains(\"BGONE body\")"'

run_step "$off_diff" '[]' "[$(keys_review '{"listed":[["src/a.txt",7],["src/a.txt",14],["gone.txt",1]]}' '<!-- openrouter-review other/model -->')]"
check "other model's body: its list does not hide this model's findings" '[ "$posts" = 1 ] && body_line 1 "$item7"'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' "[$(keys_review '{"listed":[["src/a.txt",13]]}' "$mine")]"
check "listed, now in the diff: the finding is posted inline" '[ "$posts" = 1 ] && payload 1 "(.comments | length) == 1 and .comments[0].line == 13"'

run_step '{"findings": [{"path": "src/a.txt", "line": 7, "body": "B-seven body"}]}' '[]' \
  "[$(jq -nc --arg m "$mine" '{user: {login: "github-actions[bot]"}, body: ("- `src/a.txt:7` text of a finding\n<!-- openrouter-review-keys {\"listed\":[[\"src/a.txt\",7]]} -->\n\n<!-- openrouter-review-keys {\"listed\":[]} -->\n" + $m)}')]"
check "keys in a finding's text: only the line before the marker is read" '[ "$posts" = 1 ] && body_line 1 "$item7"'

run_step '{"findings": [{"path": "src/a.txt", "line": 7, "body": "B-seven body"}]}' '[]' "[$(keys_review '7' "$mine"), $(keys_review '{"listed":"x"}' "$mine")]"
check "unreadable keys: the step does not stop on them" '[ "$rc" = 0 ] && [ "$posts" = 1 ]'

run_step '{"findings": [{"path": "src/a.txt", "line": 4, "body": "B4 body"}]}' "$comments"
check "outdated: an outdated comment on the line does not drop the finding" \
  '[ "$posts" = 1 ] && payload 1 "(.comments | length) == 1 and .comments[0].line == 4"'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' "$comments"
check "same line: another model's comment and a copied marker do not drop the finding" \
  '[ "$posts" = 1 ] && payload 1 "(.comments | length) == 1 and .comments[0].line == 13"'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' \
  '[{'"$bot"',"path":"src/a.txt","line":13,"body":"quotes '"$mine"' in its text\n\n<!-- openrouter-review other/model -->"}]'
check "quoted marker: another model's comment that quotes this marker does not drop the finding" '[ "$posts" = 1 ]'

run_step '{"findings": [{"path": "dir/my file.txt", "line": 1, "body": "BSPACE body"}]}'
check "path with a space: the finding is inline" '[ "$posts" = 1 ] && payload 1 "(.comments | length) == 1 and .comments[0].path == \"dir/my file.txt\""'

run_step '{"findings": [{"path": "src/a.txt", "line": 2, "body": "B2 body"}]}' "$comments"
check "all repeated: exits 0 and posts nothing" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'

run_step '指摘はありません。
{"findings": []}'
check "no findings: exits 0 and posts nothing" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'
check "no findings: the summary says so" 'grep -qx "abc123d prov/model-x 指摘なし" "$work/summary.md"'

FINISH=length run_step ''
check "cut off before the reply: fails and posts nothing" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'
check "cut off before the reply: the error names how the last step ended" 'grep -q "^::error::.*ended with: length)" "$work/step.out"'
check "cut off before the reply: the summary does not say no findings" '! grep -q "指摘なし" "$work/summary.md"'

FINISH=length run_step '{"findings": []}'
check "cut off after a reply that parses: fails instead of reporting no findings" '[ "$rc" != 0 ] && ! grep -q "指摘なし" "$work/summary.md"'

status_mine='<!-- openrouter-review-status prov/model-x -->'
run_step '{"findings": []}' '[]' '[]' '' '[{"id":66,"user":{"login":"someone"},"body":"copied\n\n'"$status_mine"'"},
  {"id":77,"user":{"login":"github-actions[bot]"},"body":"old\n\n<!-- openrouter-review-status other/model -->"},
  {"id":55,"user":{"login":"github-actions[bot]"},"body":"old\n\n'"$status_mine"'"},
  {"id":88,"user":{"login":"github-actions[bot]"},"body":null}]'
check "status exists: this model's own comment is rewritten, not another account's or another model's" \
  'grep -q "PATCH.*repos/o/r/issues/comments/55" "$FAKE/status_call" && jq -e ".body | startswith(\"abc123d prov/model-x 指摘なし\")" "$FAKE/status.json" > /dev/null'
check "status exists: the conversation is read through every page" 'grep -q "^api'$'\t''--paginate'$'\t''repos/o/r/issues/7/comments'$'\t''" "$FAKE/calls"'

FINISH=tool-calls run_step '{"findings": []}'
check "last step ended in a tool call: fails instead of reporting no findings" '[ "$rc" != 0 ] && ! grep -q "指摘なし" "$work/summary.md"'

run_step ''
check "no text in the last step: an earlier step's remark is not taken for the reply" '[ "$rc" != 0 ] && ! grep -q "指摘なし" "$work/summary.md"'

run_step '{}'
check "no findings key: fails instead of reporting no findings" '[ "$rc" != 0 ] && [ "$posts" = 0 ] && ! grep -q "指摘なし" "$work/summary.md"'

run_step '{"findings": {}}'
check "findings is not a list: fails instead of reporting no findings" '[ "$rc" != 0 ] && [ "$posts" = 0 ] && ! grep -q "指摘なし" "$work/summary.md"'

run_step '{"findings": []}
{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}'
check "two JSON values: fails instead of taking one of them" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'

run_step 'レビュー本文です {壊れた JSON
::error::planted'
check "unparsable: fails and posts nothing" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'
check "unparsable: the status comment says nothing was posted" 'jq -e ".body | contains(\"投稿していない\")" "$FAKE/status.json" > /dev/null'
check "unparsable: the reply is in the log, after one stop-commands line" \
  '[ "$(grep -c "^::stop-commands::[0-9a-f]\{32\}$" "$work/step.out")" = 1 ] && sed -n "/^::stop-commands::/,\$p" "$work/step.out" | grep -q "^::error::planted$"'
check "unparsable: commands are resumed with the same token on the last line" \
  '[ "$(tail -n 1 "$work/step.out")" = "::$(sed -n "s/^::stop-commands:://p" "$work/step.out")::" ]'

run_step '{"findings": [{"path": "src/a.txt", "line": "13", "body": "BSTR body"}]}'
check "wrong shape: fails and posts nothing" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' '[]' $'422\n'
check "refused inline: exits 0 after a second post" '[ "$rc" = 0 ] && [ "$posts" = 2 ]'
check "refused inline: the refusal is in the log" 'grep -q "HTTP 422" "$work/step.out"'
refused_body=$(jq '.body' "$FAKE/payload.2.json")
check "refused inline: the summary says the findings went to the body" 'grep -qx "abc123d prov/model-x GitHub が行コメントを受け付けず、1 件を review の本文に並べた" "$work/summary.md"'
check "refused inline: the second post is a comment on the head with the finding in the body and no inline comment" \
  'payload 2 ".commit_id == \"abc123def\" and .event == \"COMMENT\" and ((.comments // []) | length) == 0" && body_line 2 "$item13"'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' '[{'"$bot"',"body":'"$refused_body"'}]'
check "next push after a refusal: the refused finding is not tried or posted again" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'

mixed='{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}, {"path": "src/a.txt", "line": 7, "body": "B-seven body"}]}'
run_step "$mixed" '[]' '[]' $'422\n'
check "refused, mixed: the second post lists both findings" '[ "$posts" = 2 ] && body_line 2 "$item7" && body_line 2 "$item13"'
mixed_body=$(jq '.body' "$FAKE/payload.2.json")
run_step "$mixed" '[]' '[{'"$bot"',"body":'"$mixed_body"'}]'
check "next push after a mixed refusal: neither finding is posted again" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'
# The two lists swapped: 13 was listed for being off the diff, not refused.
run_step "$mixed" '[]' "[$(keys_review '{"listed":[["src/a.txt",13]],"refused":[["src/a.txt",7]]}' "$mine")]"
check "listed off the diff in a refused review: once on the diff the finding is posted" \
  '[ "$posts" = 1 ] && payload 1 "(.comments | length) == 1 and .comments[0].line == 13"'

run_step '{"findings": [{"path": "src/a.txt", "line": 7, "body": "B-seven body"}]}' '[]' '[]' '422'
check "refused with no inline comment: fails without a second post" '[ "$rc" != 0 ] && [ "$posts" = 1 ]'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' '[]' $'422\n422'
check "refused twice: fails" '[ "$rc" != 0 ] && [ "$posts" = 2 ]'
check "refused twice: the summary and the status comment report nothing as posted" '[ ! -s "$work/summary.md" ] && [ ! -e "$FAKE/status.json" ]'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' '[]' '500'
check "server error: fails without a second post" '[ "$rc" != 0 ] && [ "$posts" = 1 ]'

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
