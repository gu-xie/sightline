#!/bin/bash
# Exercise the release entry point with a disposable Git config and a fake
# notarytool. There is no real app, signing identity, profile or upload here.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage="$(mktemp -d "$PWD/.build/packaging-test.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/scripts" "$stage/bin"
cp scripts/{package-macos.sh,check-notary.py} "$stage/scripts/"
cd "$stage"
unset NOTARY_PROFILE TEST_RESULT GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_CONFIG GIT_CONFIG_COUNT
unset GIT_CONFIG_PARAMETERS GIT_OBJECT_DIRECTORY GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q
export PATH="$stage/bin:$PATH" DEVELOPER_ID_APPLICATION=0000000000000000000000000000000000000000
cat >bin/uname <<'SH'
#!/bin/bash
if [[ $1 == -s ]]; then echo Darwin; else echo arm64; fi
SH
cat >bin/xcrun <<'SH'
#!/bin/bash
echo "$*" >>calls
[[ $# == 7 && $1 == notarytool && $2 == history && $3 == --keychain-profile ]] || exit 99
echo "private submission history"
case "${TEST_RESULT:-}" in
    locked) echo 'No Keychain password item found for profile (private detail)' >&2; exit 69 ;;
    rejected) echo 'App Store Connect rejected credentials' >&2; exit 1 ;;
    transient) if [[ $(wc -l <calls) -eq 1 ]]; then echo 'Could not connect' >&2; exit 1; fi ;;
esac
exit 0
SH
printf '%s\n' '#!/bin/bash' 'echo building >>calls' 'exit 42' >scripts/build-app.sh
chmod +x bin/* scripts/build-app.sh

run_package() {
    local expected=$1 result=0
    shift
    : >calls
    ./scripts/package-macos.sh "$@" >output 2>&1 || result=$?
    if [[ $result != "$expected" ]] || grep -q 'private' output; then cat output; exit 1; fi
}

run_package 1 --check-notary
test ! -s calls
run_package 42
test "$(cat calls)" = building
git config --local sightline.notaryProfile 'test profile'
run_package 0 --check-notary
test "$(cat calls)" = 'notarytool history --keychain-profile test profile --no-progress --output-format json'
run_package 42
test "$(wc -l <calls)" -eq 2
test "$(tail -1 calls)" = building
NOTARY_PROFILE=another run_package 0 --check-notary
grep -q 'keychain-profile another ' calls
NOTARY_PROFILE='' run_package 42
test "$(cat calls)" = building
TEST_RESULT=locked run_package 1
grep -q 'Unlock this Mac' output
test "$(wc -l <calls)" -eq 1
TEST_RESULT=rejected run_package 1
grep -q 'Check its access' output
test "$(wc -l <calls)" -eq 1
TEST_RESULT=transient run_package 0 --check-notary
test "$(wc -l <calls)" -eq 2
run_package 2 --check-notary unexpected
test ! -s calls
run_package 2 --unknown
test ! -s calls
echo "Offline notarization checks passed"
