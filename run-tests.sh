#!/bin/zsh
# Builds once, then runs every test in its own process at the same time.
cd "${0:h}" || exit 1
swift build --build-tests 2>&1 | grep -E "error:|warning:|Build complete" | sort -u
bundle=$(ls -d .build/debug/*.xctest) || exit 1
logs=$(mktemp -d)
tests=($(grep -hoE "^final class \w+|func test\w+" Tests/QuickShareKitTests/*.swift | awk '/class/{c=$3} /func/{print c"/"$2}'))
print -l $tests | xargs -P 6 -I{} zsh -c 'f="$2/${1//\//.}"; xcrun xctest -XCTest "$1" "$3" >"$f" 2>&1 && grep -q "Executed 1 test, with 0 failures" "$f" && echo "ok    $1" || { echo "FAIL  $1"; grep -E "error|crash|signal" "$f" | head -5 }' _ {} $logs $bundle | tee $logs/summary
echo "$(grep -c '^ok' $logs/summary) of ${#tests} passed"
! grep -q '^FAIL' $logs/summary
