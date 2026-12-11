#!/bin/bash

# The launcher's inline arithmetic: the pure-JS parser behind "= 33", and the
# row it puts on top of the list with the answer Enter copies.
#
# The parser is a recursive-descent one over a token list, never eval() or
# Function(): the query is a string the user typed, and handing it to the JS
# engine would run whatever it contains rather than the sum it looks like. The
# cases below pin both halves of that -- what the grammar accepts, and what it
# refuses -- along with the two formatting ends that a scale-and-round loses.

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

run_node_test <<'JS'
const menu = requireFromRoot('shell/plugins/menu/MenuModel.js')

// --- the grammar ---------------------------------------------------------
assertEqual(menu.evaluateCalc('12+7*3'), '33', 'the calculator multiplies before it adds')
assertEqual(menu.evaluateCalc('(12+7)*3'), '57', 'the calculator honours parentheses')
assertEqual(menu.evaluateCalc('2^10'), '1024', 'the calculator raises to a power')
assertEqual(menu.evaluateCalc('2^3^2'), '512', 'powers associate to the right')
assertEqual(menu.evaluateCalc('7%4'), '3', 'the calculator takes a remainder')
assertEqual(menu.evaluateCalc('10-2-3'), '5', 'the calculator subtracts left to right')
assertEqual(menu.evaluateCalc('100/4/5'), '5', 'the calculator divides left to right')
assertEqual(menu.evaluateCalc('-5+8'), '3', 'a leading sign is part of the first number')
assertEqual(menu.evaluateCalc('2*-3'), '-6', 'a sign after an operator is part of the number')
assertEqual(menu.evaluateCalc('((1+2))*3'), '9', 'nested parentheses resolve')
assertEqual(menu.evaluateCalc(' 12 + 7 * 3 '), '33', 'spaces are not a syntax error')

// --- what is not an expression -------------------------------------------
assertEqual(menu.evaluateCalc('123'), null, 'a plain number is not an expression')
assertEqual(menu.evaluateCalc('-5'), null, 'a negative number is not an expression')
assertEqual(menu.evaluateCalc(''), null, 'an empty query is not an expression')
assertEqual(menu.evaluateCalc('   '), null, 'a blank query is not an expression')
assertEqual(menu.evaluateCalc('50%'), null, 'a trailing operator is not an expression')
assertEqual(menu.evaluateCalc('12+'), null, 'a missing operand is not an expression')
assertEqual(menu.evaluateCalc('(12+7'), null, 'an unclosed parenthesis is not an expression')
assertEqual(menu.evaluateCalc('12+7)'), null, 'an unopened parenthesis is not an expression')
assertEqual(menu.evaluateCalc('1.2.3+1'), null, 'a number has one decimal point')
assertEqual(menu.evaluateCalc('1+2+'), null, 'a dangling operator is not an expression')

// --- division by zero, and answers that are not numbers -------------------
assertEqual(menu.evaluateCalc('7/0'), null, 'a division by zero has no answer to offer')
assertEqual(menu.evaluateCalc('7%0'), null, 'a remainder of zero has no answer to offer')
assertEqual(menu.evaluateCalc('2^1024'), null, 'an infinite answer has no row to offer')
assertEqual(menu.evaluateCalc('0/0'), null, 'an undefined answer has no row to offer')

// --- formatting ----------------------------------------------------------
// Doubles carry binary-float noise; 0.1 + 0.2 must read back as the 0.3 the
// user meant, and a price and a tax rate must not show fourteen digits of it.
assertEqual(menu.evaluateCalc('0.1+0.2'), '0.3', 'the calculator rounds binary-float noise away')
assertEqual(menu.evaluateCalc('0.1+0.7'), '0.8', 'another sum that lands off the decimal grid')
assertEqual(menu.evaluateCalc('1480*1.085'), '1605.8', 'a percentage sum comes out clean')
assertEqual(menu.evaluateCalc('0.1-0.1'), '0', 'a sum that cancels is exactly zero')
assertEqual(menu.evaluateCalc('1/3'), '0.333333333333333', 'a repeating decimal is cut at double precision')

// Very small numbers used to be rounded to a literal "0" by the 1e10 scale,
// which is not the answer to 1/100000000000.
assertEqual(menu.evaluateCalc('1/100000000000'), '1e-11', 'a tiny answer keeps its magnitude')
assertEqual(menu.evaluateCalc('1/1000000000000'), '1e-12', 'a tinier answer keeps its magnitude')
assertEqual(menu.evaluateCalc('0.000001*0.000001'), '1e-12', 'a product of two tiny numbers keeps its magnitude')
assert(menu.evaluateCalc('1/100000000000') !== '0', 'a tiny answer is never rounded to zero')

// And very large finite ones used to come back null: the same scale overflowed
// to Infinity before it was rounded.
assertEqual(menu.evaluateCalc('10^300'), '1e+300', 'a huge answer is shown, not refused')
assertEqual(menu.evaluateCalc('10^15'), '1000000000000000', 'a large answer stays readable')
assertEqual(menu.evaluateCalc('10^21'), '1e+21', 'a huge answer switches to exponential notation')
assert(menu.evaluateCalc('10^300') !== null, 'a huge answer is never refused for overflowing')

// --- injection refusals --------------------------------------------------
assertEqual(menu.evaluateCalc('1; rm -rf /'), null, 'shell syntax is not an expression')
assertEqual(menu.evaluateCalc('$(id)'), null, 'a command substitution is not an expression')
assertEqual(menu.evaluateCalc('`id`'), null, 'a backtick is not an expression')
assertEqual(menu.evaluateCalc('require("child_process")'), null, 'code is not an expression')
assertEqual(menu.evaluateCalc('alert(1)'), null, 'a call is not an expression')
assertEqual(menu.evaluateCalc('process.exit(1)'), null, 'a member call is not an expression')
assertEqual(menu.evaluateCalc('1+process.exit(1)'), null, 'an operator does not launder code')
assertEqual(menu.evaluateCalc('"12+7"'), null, 'a quoted sum is a phrase, not a sum')
assertEqual(menu.evaluateCalc('1+2 # comment'), null, 'a comment is not an expression')
assertEqual(menu.evaluateCalc('1+2\\n3'), null, 'a second line is not an expression')
assertEqual(menu.evaluateCalc('1e3+1'), null, 'exponential input is not part of the grammar')
assertEqual(menu.evaluateCalc('0x10+1'), null, 'hexadecimal is not part of the grammar')
JS

# The row itself, in a real menu: the sum on top of the list, Enter copying it
# through wl-copy with no shell in between.
require_quickshell "menu calculator row"

qml_fixture_scratch

# Every value the menu copies is logged as the argv wl-copy received, one
# argument per line, so an argument that a shell would have re-split shows up
# as the two arguments it came as.
cat >"$QML_FIXTURE_TMP/bin/wl-copy" <<'SH'
#!/bin/bash
printf '%s\n' "$@" >>"${WL_COPY_LOG:?}"
printf -- '--\n' >>"${WL_COPY_LOG:?}"
SH
chmod +x "$QML_FIXTURE_TMP/bin/wl-copy"

copy_log="$QML_FIXTURE_TMP/copies.log"
: >"$copy_log"

WL_COPY_LOG="$copy_log" \
  run_qml_fixture menu-calc "the calculator's row sits on top and copies its answer" Ui Commons

fixture_log=$QML_FIXTURE_LOG

[[ -s $fixture_log ]] || fail "the calculator fixture logged its run"
if grep -qiE "Cannot assign|Unable to assign|TypeError|ReferenceError|is not a function|Failed to start" "$fixture_log"; then
  sed -n '1,120p' "$fixture_log" >&2
  fail "the calculator row raises no QML errors"
fi
pass "the calculator row raises no QML errors"

copies=$(<"$copy_log")
# Enter on the row: the answer, as one argument, after the type flag.
grep -qxF -- '--type' <<<"$copies" || fail "the copy names a clipboard type" "$copies"
grep -qxF -- 'text/plain' <<<"$copies" || fail "the copy is plain text" "$copies"
grep -qxF -- '33' <<<"$copies" || fail "Enter copies the calculator's answer" "$copies"
pass "Enter copies the calculator's answer"

# Ctrl+Shift+C on the same row copies the same answer, and one copy per press.
sum_rows=$(grep -cxF -- '33' <<<"$copies")
if (( sum_rows != 2 )); then
  printf '%s\n' "$copies" >&2
  fail "Enter and Ctrl+Shift+C each copy the answer once" "$sum_rows copies of 33"
fi
pass "Enter and Ctrl+Shift+C each copy the answer once"
