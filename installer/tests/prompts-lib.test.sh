#!/bin/bash
# Unit tests for installer/lib/prompts.sh (run: bash installer/tests/prompts-lib.test.sh)
set -u
LIB="$(cd "$(dirname "$0")/.." && pwd)/lib/prompts.sh"
pass=0; fail=0
t() { if "$@" >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $*"; fi; }
tn() { if ! "$@" >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL(expected nonzero): $*"; fi; }
# unattended yes/no from key
t bash -c "VERDIKTA_UNATTENDED=1 VA_X=y; export VERDIKTA_UNATTENDED VA_X; source $LIB; ask_yes_no 'Q?' '' VA_X"
tn bash -c "VERDIKTA_UNATTENDED=1 VA_X=no; export VERDIKTA_UNATTENDED VA_X; source $LIB; ask_yes_no 'Q?' '' VA_X"
# unattended default
t bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; ask_yes_no 'Q?' '' VA_UNSET y"
tn bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; ask_yes_no 'Q?' n VA_UNSET"
# missing -> exit 65
bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; ask_yes_no 'Q?' '' VA_UNSET" >/dev/null 2>&1; [ $? -eq 65 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: missing exit code"; }
# bad value -> 65
bash -c "export VERDIKTA_UNATTENDED=1 VA_X=maybe; source $LIB; ask_yes_no 'Q?' '' VA_X" >/dev/null 2>&1; [ $? -eq 65 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: bad value exit"; }
# re-ask -> 65
bash -c "export VERDIKTA_UNATTENDED=1 VA_X=abc; source $LIB; prompt_value 'P: ' V VA_X; prompt_value 'P: ' V VA_X" >/dev/null 2>&1; [ $? -eq 65 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: reask"; }
# same key, DIFFERENT prompts = a per-item loop (one answer for every item): both answered, no 65 (#56)
out=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X=n; source $LIB; ask_yes_no 'Install a?' '' VA_X; r1=\$?; ask_yes_no 'Install b?' '' VA_X; r2=\$?; echo \"r=\$r1,\$r2\"" 2>/dev/null | tail -1); [ "$out" = "r=1,1" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: per-item loop re-ask ($out)"; }
# same key, SAME prompt = a validation loop: still 65
bash -c "export VERDIKTA_UNATTENDED=1 VA_X=n; source $LIB; ask_yes_no 'Install a?' '' VA_X; ask_yes_no 'Install a?' '' VA_X" >/dev/null 2>&1; [ $? -eq 65 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: identical re-ask not caught"; }
# value set
out=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X=hello; source $LIB; prompt_value 'P: ' V VA_X; echo \"got=\$V\"" | tail -1); [ "$out" = "got=hello" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: value $out"; }
# unset value -> empty (Enter semantics)
out=$(bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; prompt_value 'P: ' V VA_UNSET; echo \"got=[\$V]\"" | tail -1); [ "$out" = "got=[]" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: empty $out"; }
# secret never echoed
out=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_S=supersecret; source $LIB; prompt_secret 'K: ' V VA_S; echo done"); echo "$out" | grep -q supersecret && { fail=$((fail+1)); echo "FAIL: secret leaked"; } || pass=$((pass+1))
# interactive: piped answers
out=$(printf 'y\n' | bash -c "source $LIB; ask_yes_no 'Q?' && echo yes"); echo "$out" | grep -q yes && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: interactive yes"; }
out=$(printf '\n' | bash -c "source $LIB; ask_yes_no 'Q?' y && echo yes"); echo "$out" | grep -q yes && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: interactive default"; }
# interactive EOF -> exits 65 (no infinite loop)
bash -c "source $LIB; ask_yes_no 'Q?'" </dev/null >/dev/null 2>&1; [ $? -eq 65 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: eof"; }
# load_answers_file
tmp=$(mktemp); echo 'VA_A="1"' > $tmp; out=$(bash -c "source $LIB; load_answers_file $tmp; bash -c 'echo \$VA_A-\$VERDIKTA_UNATTENDED'"); [ "$out" = "1-1" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: load $out"; }
# unattended announcements go to STDERR, so helpers are safe inside $(...) (issue #17:
# install.sh's LOG_LEVEL=$(get_log_level) captured the announcement + a newline and sed died)
out=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X=info; source $LIB; f(){ local c; prompt_value 'P: ' c VA_X; echo \"\$c\"; }; v=\$(f); printf '%s' \"\$v\"" 2>/dev/null); [ "$out" = "info" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: prompt_value polluted capture: [$out]"; }
out=$(bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; f(){ local c; prompt_value 'P: ' c VA_UNSET dflt; echo \"\$c\"; }; v=\$(f); printf '%s' \"\$v\"" 2>/dev/null); [ "$out" = "dflt" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: prompt_value default polluted capture: [$out]"; }
out=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X=y; source $LIB; f(){ ask_yes_no 'Q?' '' VA_X && echo yes; }; v=\$(f); printf '%s' \"\$v\"" 2>/dev/null); [ "$out" = "yes" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: ask_yes_no polluted capture: [$out]"; }
out=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_S=sekrit; source $LIB; f(){ local c; prompt_secret 'K: ' c VA_S; echo \"\${#c}\"; }; v=\$(f); printf '%s' \"\$v\"" 2>/dev/null); [ "$out" = "6" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: prompt_secret polluted capture: [$out]"; }
# ...and the announcement is still visible (on stderr, which the job log captures 2>&1)
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X=info; source $LIB; prompt_value 'P: ' V VA_X" 2>&1 >/dev/null); echo "$err" | grep -q 'P: info  \[unattended: VA_X\]' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: announcement missing from stderr: [$err]"; }

# An address is never written by an unattended run (2026-12-29: the two RPC lists of an install
# were in the job log with the provider's key). STANDIN is in the place of a key in a path, as
# Infura's is: 32 hex characters, put together here so that no line of this file holds one.
STANDIN=$(printf '%s' 0123456789abcdef 0123456789abcdef)
HTTP_LIST="https://rpc.example.test/v3/$STANDIN;https://other.example.test/base?apikey=$STANDIN"
WS_LIST="wss://rpc.example.test/ws/v3/$STANDIN;wss://user:$STANDIN@other.example.test/ws"
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_RPC_HTTP_URLS='$HTTP_LIST'; source $LIB; prompt_value 'Enter HTTP RPC URLs (semicolon-separated): ' V VA_RPC_HTTP_URLS; echo \"got=\$V\"" 2>&1)
echo "$err" | grep -q "Enter HTTP RPC URLs (semicolon-separated): (provided, ${#HTTP_LIST} chars)  \[unattended: VA_RPC_HTTP_URLS\]" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: an address list is not shown as a secret is: [$(echo "$err" | sed "s/$STANDIN/KEY/g")]"; }
echo "$err" | grep -q "got=$HTTP_LIST" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: the masked answer is not the value the caller gets"; }
[ "$(echo "$err" | grep -c "$STANDIN")" = 1 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: the key is in the announcement, not only in the caller's own echo"; }
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_RPC_WS_URLS='$WS_LIST'; source $LIB; prompt_value 'Enter WS RPC URLs (semicolon-separated): ' V VA_RPC_WS_URLS" 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: a ws address list leaked"; } || pass=$((pass+1))
# The question's own text: the upgrade and update-rpc-endpoints.sh put the CURRENT addresses in it.
err=$(bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; prompt_value 'Enter HTTP RPC URLs (semicolon-separated) [$HTTP_LIST]: ' V VA_UNSET" 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: the addresses in a question's text leaked"; } || pass=$((pass+1))
echo "$err" | grep -q 'Enter HTTP RPC URLs (semicolon-separated) \[(address hidden);(address hidden)\]: (default)  \[unattended: VA_UNSET\]' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: the question is not shown without its addresses: [$(echo "$err" | sed "s/$STANDIN/KEY/g")]"; }
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X=y; source $LIB; ask_yes_no 'Keep $HTTP_LIST?' '' VA_X" 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: a yes/no question's address leaked"; } || pass=$((pass+1))
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_S=sekrit; source $LIB; prompt_secret 'Key for $HTTP_LIST: ' V VA_S" 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: a secret question's address leaked"; } || pass=$((pass+1))
# ...and where the run stops for an answer it does not have, or one that was rejected twice.
err=$(bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; ask_yes_no 'Replace [$HTTP_LIST]?' '' VA_UNSET" 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: the failure message leaked an address"; } || pass=$((pass+1))
echo "$err" | grep -q 'cannot answer the question: Replace \[(address hidden);(address hidden)\]?' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: the failure message lost its question: [$(echo "$err" | sed "s/$STANDIN/KEY/g")]"; }
err=$(bash -c "source $LIB; prompt_value 'Enter [$HTTP_LIST]: ' V" </dev/null 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: the closed-stdin message leaked an address"; } || pass=$((pass+1))
# A webhook holds its token the same way; a plain answer is still shown, which is what the log is for.
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_W='https://hooks.example.test/services/$STANDIN'; source $LIB; prompt_value 'Alerts webhook URL: ' V VA_W" 2>&1)
echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: a webhook address leaked"; } || pass=$((pass+1))
err=$(bash -c "export VERDIKTA_UNATTENDED=1 VA_X='133 5555'; source $LIB; prompt_value 'Classes: ' V VA_X" 2>&1)
echo "$err" | grep -q 'Classes: 133 5555  \[unattended: VA_X\]' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: a plain answer is no longer shown: [$err]"; }
# public_url keeps what says which endpoint it was; log_url is that in an unattended run only.
out=$(bash -c "source $LIB; public_url 'https://rpc.example.test/v3/$STANDIN'; echo; public_url 'wss://user:$STANDIN@other.example.test:8546/ws?k=$STANDIN'; echo; public_url 'https://plain.example.test'; echo; public_url '$STANDIN'")
[ "$out" = "https://rpc.example.test/...
wss://other.example.test:8546/...
https://plain.example.test
(address hidden)" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: public_url: [$(echo "$out" | sed "s/$STANDIN/KEY/g")]"; }
out=$(bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; log_url 'https://rpc.example.test/v3/$STANDIN'"); [ "$out" = "https://rpc.example.test/..." ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: log_url unattended"; }
# The rule is where the lines go, not how the questions are answered (review 2026-12-30): an
# interactive run whose output is piped or redirected writes a log too, and wrote the endpoints
# whole. Here the output is a pipe, as under "install.sh 2>&1 | tee install.log".
out=$(bash -c "source $LIB; log_url 'https://rpc.example.test/v3/$STANDIN'"); [ "$out" = "https://rpc.example.test/..." ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: log_url in a piped interactive run shows the address whole"; }
out=$(bash -c "source $LIB; _va_prompt 'Enter HTTP URLs [$HTTP_LIST]: '"); echo "$out" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: a piped interactive run's question shows its addresses"; } || pass=$((pass+1))
echo "$out" | grep -q 'Enter HTTP URLs \[(address hidden)' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: the question lost more than its addresses: [$(echo "$out" | sed "s/$STANDIN/KEY/g")]"; }
# The three kinds of question go through it. bash shows a question (read -p) only when the
# answers come from a terminal, so this is the real case: the keyboard is a terminal and the
# output is piped. (With the answers piped too, nothing is shown at all, and a first version of
# this test passed with the masking taken out.)
typed() { # typed COMMAND: run it with a pseudo-terminal as standard input, output through a pipe
    python3 - "$LIB" "$1" <<'PY'
import os, pty, subprocess, sys
lib, command = sys.argv[1], sys.argv[2]
master, slave = pty.openpty()
proc = subprocess.Popen(["bash", "-c", "source %s; %s" % (lib, command)], stdin=slave,
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, close_fds=True)
os.close(slave)
os.write(master, b"y\n")
try:
    out, _ = proc.communicate(timeout=20)
except subprocess.TimeoutExpired:
    proc.kill(); out, _ = proc.communicate()
os.close(master)
sys.stdout.write(out.decode("utf-8", "replace"))
PY
}
if python3 -c 'import pty' 2>/dev/null; then
    for q in "ask_yes_no 'Keep [$HTTP_LIST]?' y" "prompt_value 'Enter [$HTTP_LIST]: ' V" "prompt_secret 'Key for [$HTTP_LIST]: ' V"; do
        err=$(typed "$q")
        echo "$err" | grep -q "$STANDIN" && { fail=$((fail+1)); echo "FAIL: a piped interactive question leaked an address: ${q%% *}"; } || pass=$((pass+1))
        # ... and the question itself was shown: this case looks at something.
        echo "$err" | grep -q '(address hidden)' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: the question was not shown, so nothing was checked: ${q%% *}: [$(echo "$err" | sed "s/$STANDIN/KEY/g" | tr -d '\r')]"; }
    done
fi
# At a terminal the operator sees the address they typed, and the question as it is.
out=$(bash -c "source $LIB; _VA_OUTPUT_IS_TERMINAL=1; log_url 'https://rpc.example.test/v3/$STANDIN'"); [ "$out" = "https://rpc.example.test/v3/$STANDIN" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: log_url at a terminal changed what the operator sees"; }
out=$(bash -c "source $LIB; _VA_OUTPUT_IS_TERMINAL=1; _va_prompt 'Enter [$HTTP_LIST]: '"); [ "$out" = "Enter [$HTTP_LIST]: " ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: a question at a terminal changed"; }
# ... but never in an unattended run, whatever the output is.
out=$(bash -c "export VERDIKTA_UNATTENDED=1; source $LIB; _VA_OUTPUT_IS_TERMINAL=1; log_url 'https://rpc.example.test/v3/$STANDIN'"); [ "$out" = "https://rpc.example.test/..." ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: an unattended run at a terminal shows the address whole"; }
# What "a terminal" is: this script's own standard output AND standard error, read when the
# library is sourced. Under a real pseudo-terminal it is one; with either of the two piped it is not.
tty_says() { python3 - "$LIB" "$1" <<'PY'
import os, pty, sys
lib, redirect = sys.argv[1], sys.argv[2]
out = []
def read(fd):
    data = os.read(fd, 4096)
    out.append(data)
    return b""
try:
    pty.spawn(["bash", "-c", "source %s; echo IS=$_VA_OUTPUT_IS_TERMINAL >/dev/tty %s" % (lib, redirect)], read)
except OSError:
    pass
sys.stdout.write(b"".join(out).decode("utf-8", "replace"))
PY
}
if python3 -c 'import pty' 2>/dev/null && [ -e /dev/tty ]; then
    echo "$(tty_says '')" | grep -q 'IS=1' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: at a real terminal the output is not taken for one: [$(tty_says '' | tr -d '\r')]"; }
    # The library is sourced with standard error redirected: the lines go to a file, so no address is shown.
    out=$(python3 - "$LIB" <<'PY'
import os, pty, sys
out = []
def read(fd):
    out.append(os.read(fd, 4096))
    return b""
try:
    pty.spawn(["bash", "-c", "exec 2>/dev/null; source %s; echo IS=$_VA_OUTPUT_IS_TERMINAL" % sys.argv[1]], read)
except OSError:
    pass
sys.stdout.write(b"".join(out).decode("utf-8", "replace"))
PY
)
    echo "$out" | grep -q 'IS=0' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: with standard error redirected the output is still taken for a terminal: [$(echo "$out" | tr -d '\r')]"; }
fi
out=$(bash -c "source $LIB; echo IS=\$_VA_OUTPUT_IS_TERMINAL"); [ "$out" = "IS=0" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: a piped run is taken for a terminal: [$out]"; }
# No install-path script prints an RPC address but through log_url (the lines 2026-12-29 found, and their kin).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
leaks=$(grep -nE '(HTTP|WS)( [0-9$()+a-z]*)?[: =]+ *\$\{?(url|HTTP_URL_ARRAY|WS_URL_ARRAY|_display_http|_display_ws)' "$ROOT/bin/install.sh" "$ROOT/bin/setup-environment.sh" "$ROOT/bin/upgrade-arbiter.sh" "$ROOT/util/update-rpc-endpoints.sh" || true)
[ -z "$leaks" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: an address is printed whole: $leaks"; }
echo "pass=$pass fail=$fail"
# Until 2026-12-29 this file ended with the line above, and a failed case never failed the run.
[ "$fail" -eq 0 ]
