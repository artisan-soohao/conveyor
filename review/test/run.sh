#!/usr/bin/env bash
# Deterministic engine tests with a stubbed claude. Usage: bash review/test/run.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; ENGINE="$HERE/../engine.js"; FAKE="$HERE/fake-claude.js"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0; check() { if [ "$1" = "$2" ]; then echo "ok   - $3"; else echo "FAIL - $3 (got '$1', want '$2')"; fail=1; fi; }
calls() { grep -c "$1" "$2.json.calls" 2>/dev/null; true; }
status_of() { node -e 'const l=JSON.parse(require("fs").readFileSync(0,"utf8"));const i=l.items.find(x=>x.id===process.argv[1]);console.log(i?i.status:"none")' "$1"; }

cd "$T" && git init -q -b main && git config user.email t@t && git config user.name t
echo 'a' > f.js && git add . && git commit -qm base && git checkout -qb agmo/kb-1
echo 'b' > f.js && git commit -qam one
echo '{"goals":[{"id":"G1","claim":"x is rejected","proof":{"type":"test","detail":"test_x"}}]}' > goals.json
export CONVEYOR_REVIEW=1 KB_REVIEW_CLAUDE="$FAKE" KB_REVIEW_TEST_CMD="node --test" KB_REVIEW_TEST_CWD="."
run() { FAKE_CLAUDE_SCRIPT="$T/$1.json" node "$ENGINE" run --repo . --base main --head HEAD --key agmo/kb-1 --ticket KB-1 --require-goals --state-dir "$T/st" >/dev/null 2>&1; echo $?; }
node "$ENGINE" goals --repo . --ticket KB-1 --file goals.json --state-dir "$T/st" 2>/dev/null

PASSING='[{"command":"node --test --test-name-pattern=test_x","output":"# pass 1\n# fail 0"}]'

# 1. Verifier claims proven with a test it never ran -> harness downgrades, auditor not called.
echo '{"verifier":{"bash":[],"out":{"items":[{"id":"G1","status":"proven","evidence":"trust me","test_ref":"test_x"}]}}}' > r1.json
check "$(run r1)" 1 "claimed-but-unrun test blocks"
check "$(node "$ENGINE" status --repo . --key agmo/kb-1 --state-dir "$T/st" | status_of G1)" unproven "G1 unproven after fake claim"
check "$(calls auditor r1)" 0 "auditor skipped when nothing proven"
check "$(calls reviewer r1)" 1 "first round does a code review"

# 2. Fix round: test really ran and passed, but auditor rejects the proof -> still blocked, no code review.
echo 'c' > f.js && git commit -qam two
echo "{\"verifier\":{\"bash\":$PASSING,\"out\":{\"items\":[{\"id\":\"G1\",\"status\":\"proven\",\"evidence\":\"ran it\",\"test_ref\":\"test_x\"}]}},\"auditor\":{\"out\":{\"audits\":[{\"id\":\"G1\",\"verdict\":\"reject\",\"reason\":\"asserts no exception class\"}]}}}" > r2.json
check "$(run r2)" 1 "rejected proof blocks"
check "$(node "$ENGINE" status --repo . --key agmo/kb-1 --state-dir "$T/st" | status_of G1)" unproven "G1 reopened by auditor"
check "$(calls auditor r2)" 1 "auditor called on fresh proof"
check "$(calls reviewer r2)" 0 "fix round is not code-reviewed"

# 3. Fix round: proof ran, passed, auditor accepts -> PASS + tree pass cache.
echo 'd' > f.js && git commit -qam three
echo "{\"verifier\":{\"bash\":$PASSING,\"out\":{\"items\":[{\"id\":\"G1\",\"status\":\"proven\",\"evidence\":\"ran it\",\"test_ref\":\"test_x\"}]}},\"auditor\":{\"out\":{\"audits\":[{\"id\":\"G1\",\"verdict\":\"accept\",\"reason\":\"exercises scenario\"}]}}}" > r3.json
check "$(run r3)" 0 "accepted proof passes"
check "$(calls reviewer r3)" 0 "still no code review on fix round"
FAKE_CLAUDE_SCRIPT=x node "$ENGINE" pass-cached --repo . --head HEAD --state-dir "$T/st"; check "$?" 0 "tree pass cache written"

# 4. New work after a PASS -> code review runs again.
echo 'e' > g.js && git add g.js && git commit -qm four
cp r3.json r4.json   # goals are re-proven on any new work
check "$(run r4)" 0 "new work after pass: goal re-proven, review clean"
check "$(calls reviewer r4)" 1 "code review runs on new work after a PASS"

# 5. Test-evidence parsing: ANSI-coloured summaries, ";"-joined multi-test refs, re-runs.
#    Each case gets fresh state and a fresh commit, so only the verifier's evidence decides.
n=0
proof() { # $1 = verifier bash runs (JSON), $2 = test_ref  -> prints G1's status
  local st="$T/st5-$n"
  node "$ENGINE" goals --repo . --ticket KB-1 --file goals.json --state-dir "$st" 2>/dev/null
  printf '{"verifier":{"bash":%s,"out":{"items":[{"id":"G1","status":"proven","evidence":"ran it","test_ref":"%s"}]}},"auditor":{"out":{"audits":[{"id":"G1","verdict":"accept","reason":"ok"}]}}}' "$1" "$2" > "r5-$n.json"
  FAKE_CLAUDE_SCRIPT="$T/r5-$n.json" node "$ENGINE" run --repo . --base main --head HEAD --key agmo/kb-1 --ticket KB-1 --require-goals --state-dir "$st" >/dev/null 2>&1
  node "$ENGINE" status --repo . --key agmo/kb-1 --state-dir "$st" | status_of G1
}
next() { n=$((n+1)); echo "p$n" > f.js && git commit -qam "proof $n"; }
A_OK='{"command":"php artisan test --filter=A::t1","output":"Tests: 1 passed"}'
B_OK='{"command":"php artisan test --filter=B::t2","output":"Tests: 1 passed"}'
B_BAD='{"command":"php artisan test --filter=B::t2","output":"Tests: 1 failed, 1 passed"}'
A_FUMBLED='{"command":"php artisan test --filter=A::t1","output":"No tests found"}'
A_ANSI='{"command":"php artisan test --filter=A::t1","output":"Tests:  \u001b[32;1m2 passed\u001b[0m"}'
next; check "$(proof "[$A_ANSI]" 'A::t1')" proven "ANSI-coloured pass summary counts as passed"
next; check "$(proof "[$A_OK,$B_OK]" 'A::t1 ; B::t2')" proven "multi-test ref: all run and passed"
next; check "$(proof "[$A_OK]" 'A::t1 ; B::t2')" unproven "multi-test ref: one never run"
next; check "$(proof "[$A_OK,$B_BAD]" 'A::t1 ; B::t2')" unproven "multi-test ref: one failed"
next; check "$(proof "[$A_FUMBLED,$A_OK]" 'A::t1')" proven "fumbled run then passing re-run counts"
next; check "$(proof "[$A_OK]" 'A::t1')" proven "single test ref unchanged"

# device switch: off (no flag, CONVEYOR_REVIEW unset) -> skipped, exit 0, no agent call
H="$T/home-off"; mkdir -p "$H"
HOME="$H" USERPROFILE="$H" CONVEYOR_REVIEW= FAKE_CLAUDE_SCRIPT=/nonexistent node "$ENGINE" run --repo . --base main --head HEAD --key agmo/kb-1 --json "$T/skip.json" --state-dir "$T/st-off" >/dev/null 2>&1
check "$?" 0 "review off on device: run exits 0"
check "$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1])).verdict)' "$T/skip.json")" skipped "review off on device: verdict skipped"

exit $fail
