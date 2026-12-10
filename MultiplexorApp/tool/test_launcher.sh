#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/bin:/bin:$PATH"

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TEMP_PARENT="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
TEMP_ROOT="$(mktemp -d "$TEMP_PARENT/multiplexor-launcher.XXXXXX")"
WORKSPACE="$TEMP_ROOT/workspace with spaces"
BIN_DIR="$TEMP_ROOT/bin"
APP_DIR="$WORKSPACE/MultiplexorApp"
HARNESS_DIR="$APP_DIR/tool/mineflayer"
passed=0
case "${1:-darwin}" in
  darwin) export FIXTURE_PLATFORM=Darwin FIXTURE_OSTYPE=darwin ;;
  linux) export FIXTURE_PLATFORM=Linux FIXTURE_OSTYPE=linux-gnu ;;
  *) printf 'Usage: %s [darwin|linux]\n' "$0" >&2; exit 2 ;;
esac

cleanup() {
  local resolved
  [[ -d "$TEMP_ROOT" ]] || return 0
  resolved="$(cd "$TEMP_ROOT" && pwd -P)"
  case "$resolved" in
    "$TEMP_PARENT"/multiplexor-launcher.*) rm -rf -- "$resolved" ;;
    *) printf 'Refusing cleanup outside test directory: %s\n' "$resolved" >&2 ;;
  esac
}

trap cleanup EXIT

assert_equal() {
  if [[ "$1" != "$2" ]]; then
    printf 'FAIL: %s (expected <%s>, got <%s>)\n' "$3" "$1" "$2" >&2
    exit 1
  fi
  passed=$((passed + 1))
  printf 'PASS: %s\n' "$3"
}

run_launcher() {
  OSTYPE="$FIXTURE_OSTYPE" "$BASH" "$WORKSPACE/start.sh" "$@" \
    >"$TEMP_ROOT/stdout" 2>"$TEMP_ROOT/stderr"
}

mkdir -p "$BIN_DIR" "$APP_DIR/lib" "$APP_DIR/bin" "$HARNESS_DIR/node_modules"
cp "$REPO_DIR/start.sh" "$WORKSPACE/start.sh"
printf 'name: launcher_fixture\n' >"$APP_DIR/pubspec.yaml"
printf '{}\n' >"$HARNESS_DIR/package.json"
printf '{}\n' >"$HARNESS_DIR/package-lock.json"
printf '{}\n' >"$HARNESS_DIR/node_modules/.package-lock.json"
touch -t 200001010000 "$APP_DIR/pubspec.yaml" "$HARNESS_DIR/package.json" "$HARNESS_DIR/package-lock.json"
touch -t 200101010000 "$HARNESS_DIR/node_modules/.package-lock.json"

for tool in bash dirname mkdir cp chmod touch cat cmp rm find sed mv mktemp; do
  ln -s "$(command -v "$tool")" "$BIN_DIR/$tool"
done
export PATH="$BIN_DIR"
export FIXTURE_ROOT="$TEMP_ROOT"
export FIXTURE_BIN="$BIN_DIR"
export FIXTURE_APP_TEMPLATE="$TEMP_ROOT/application"
export MULTIPLEXOR_NO_BOOTSTRAP=''
export MULTIPLEXOR_REBUILD=''
export FIXTURE_NPM_EXIT=0
export FIXTURE_DART_EXIT=0
export FIXTURE_APP_EXIT=0

cat >"$BIN_DIR/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FIXTURE_PLATFORM"
SH

cat >"$BIN_DIR/brew" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE_ROOT/brew.log"
printf '#!/usr/bin/env bash\nprintf "tmux fixture\\n"\n' >"$FIXTURE_BIN/tmux"
chmod +x "$FIXTURE_BIN/tmux"
SH

cat >"$BIN_DIR/npm" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE_ROOT/npm.log"
[[ "$FIXTURE_NPM_EXIT" == 0 ]] || exit "$FIXTURE_NPM_EXIT"
mkdir -p node_modules
printf '{}\n' >node_modules/.package-lock.json
SH

cat >"$TEMP_ROOT/dart" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$0 $*" >>"$FIXTURE_ROOT/dart.log"
[[ "$1" == pub ]] && exit 0
[[ "$1" == run && "$3" == --output ]] || exit 28
if [[ "$FIXTURE_DART_EXIT" != 0 ]]; then
  printf 'partial binary\n' >"$4"
  exit "$FIXTURE_DART_EXIT"
fi
cp "$FIXTURE_APP_TEMPLATE" "$4"
SH

cat >"$FIXTURE_APP_TEMPLATE" <<'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" >"$FIXTURE_ROOT/arguments"
printf 'fixture application\n'
exit "$FIXTURE_APP_EXIT"
SH

cat >"$TEMP_ROOT/forbidden" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$0" >>"$FIXTURE_ROOT/forbidden.log"
exit 90
SH

for tool in cygpath curl unzip tar sha256sum zstd; do
  cp "$TEMP_ROOT/forbidden" "$BIN_DIR/$tool"
done
for tool in node java git tmux; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN_DIR/$tool"
done
cp "$TEMP_ROOT/dart" "$BIN_DIR/dart"
cp "$FIXTURE_APP_TEMPLATE" "$WORKSPACE/multiplexor"
find "$BIN_DIR" -type f -exec chmod +x {} +
chmod +x "$WORKSPACE/multiplexor" "$FIXTURE_APP_TEMPLATE"

printf '%s launcher simulation using Bash %s\n' "$FIXTURE_PLATFORM" "$BASH_VERSION"
expected_args=(--command '/tellraw @s {"text":"ready"}' '' 'directory with spaces/' 'trailing\')
run_launcher "${expected_args[@]}"
printf '%s\0' "${expected_args[@]}" >"$TEMP_ROOT/expected-arguments"
cmp "$TEMP_ROOT/expected-arguments" "$TEMP_ROOT/arguments"
assert_equal 'fixture application' "$(cat "$TEMP_ROOT/stdout")" 'existing extensionless binary preserves arguments'
assert_equal 'absent' "$([[ -f "$TEMP_ROOT/dart.log" ]] && printf present || printf absent)" 'existing binary does not rebuild without pubspec.lock'

rm "$BIN_DIR/tmux"
if [[ "$FIXTURE_PLATFORM" == Darwin ]]; then
  run_launcher --version
  assert_equal 'install tmux' "$(cat "$TEMP_ROOT/brew.log")" 'missing Darwin tmux installs through Homebrew'
else
  cat >"$BIN_DIR/id" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FIXTURE_UID:-0}"
SH
  cat >"$TEMP_ROOT/package-manager" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${0##*/} $*" >>"$FIXTURE_ROOT/install.log"
printf '#!/usr/bin/env bash\nprintf "tmux fixture\\n"\n' >"$FIXTURE_BIN/tmux"
chmod +x "$FIXTURE_BIN/tmux"
SH
  chmod +x "$BIN_DIR/id" "$TEMP_ROOT/package-manager"
  for manager in apt-get dnf pacman; do
    cp "$TEMP_ROOT/package-manager" "$BIN_DIR/$manager"
    run_launcher --version
    case "$manager" in
      apt-get | dnf) expected="$manager install -y tmux" ;;
      pacman) expected='pacman -S --noconfirm tmux' ;;
    esac
    assert_equal "$expected" "$(cat "$TEMP_ROOT/install.log")" "Linux installs tmux through $manager as root"
    rm "$BIN_DIR/$manager" "$BIN_DIR/tmux" "$TEMP_ROOT/install.log"
  done
  cp "$TEMP_ROOT/package-manager" "$BIN_DIR/apt-get"
  FIXTURE_UID=1000 run_launcher --version
  assert_equal absent "$([[ -f "$TEMP_ROOT/install.log" ]] && printf present || printf absent)" 'unprivileged Linux does not run the package manager'
  assert_equal 'fixture application' "$(cat "$TEMP_ROOT/stdout")" 'missing privileges still permit commands without tmux'
  cat >"$BIN_DIR/sudo" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIXTURE_ROOT/sudo.log"
[[ "$1" == -n ]] || exit 91
shift
"$@"
SH
  chmod +x "$BIN_DIR/sudo"
  FIXTURE_UID=1000 run_launcher --version
  assert_equal '-n true
-n apt-get install -y tmux' "$(cat "$TEMP_ROOT/sudo.log")" 'Linux sudo installation remains noninteractive'
  assert_equal absent "$([[ -f "$TEMP_ROOT/brew.log" ]] && printf present || printf absent)" 'Linux never invokes Homebrew'
fi

run_launcher gameplay doctor
assert_equal 'absent' "$([[ -f "$TEMP_ROOT/npm.log" ]] && printf present || printf absent)" 'fresh installed lock skips npm'
rm "$HARNESS_DIR/node_modules/.package-lock.json"
run_launcher gameplay setup
assert_equal absent "$([[ -f "$TEMP_ROOT/npm.log" ]] && printf present || printf absent)" 'gameplay setup delegates its install to the executable'
run_launcher gameplay doctor
npm_arguments="$(cat "$TEMP_ROOT/npm.log")"
assert_equal 'ci --no-audit --no-fund --cache' "${npm_arguments% *}" 'missing installed lock uses npm ci with a temporary cache'
assert_equal absent "$([[ -e "${npm_arguments##* }" ]] && printf present || printf absent)" 'the temporary npm cache is removed after install'
rm "$TEMP_ROOT/npm.log"
mkdir -p "$WORKSPACE/.multiplexor"
printf '{"schema":1,"keepDownloads":true}\n' >"$WORKSPACE/.multiplexor/storage.json"
touch -t 200001010000 "$HARNESS_DIR/node_modules/.package-lock.json"
touch -t 200201010000 "$HARNESS_DIR/package-lock.json"
run_launcher gameplay doctor
assert_equal 'ci --no-audit --no-fund' "$(cat "$TEMP_ROOT/npm.log")" 'changed package lock refreshes npm dependencies through the kept npm cache'
rm "$WORKSPACE/.multiplexor/storage.json"

MULTIPLEXOR_REBUILD=1 run_launcher --version
assert_equal "$BIN_DIR/dart pub get
$BIN_DIR/dart run tool/build_exe.dart --output $WORKSPACE/multiplexor.building.$(sed -n 's/.*multiplexor\.building\.//p' "$TEMP_ROOT/dart.log")" "$(cat "$TEMP_ROOT/dart.log")" 'standalone Dart resolves packages and compiles beside the binary'
rm "$TEMP_ROOT/dart.log"
mkdir -p "$BIN_DIR/cache/dart-sdk/bin"
cp "$TEMP_ROOT/dart" "$BIN_DIR/cache/dart-sdk/bin/dart"
chmod +x "$BIN_DIR/cache/dart-sdk/bin/dart"
cp "$TEMP_ROOT/forbidden" "$BIN_DIR/dart"
MULTIPLEXOR_REBUILD=1 run_launcher --version
assert_equal "$BIN_DIR/cache/dart-sdk/bin/dart pub get
$BIN_DIR/cache/dart-sdk/bin/dart run tool/build_exe.dart --output $WORKSPACE/multiplexor.building.$(sed -n 's/.*multiplexor\.building\.//p' "$TEMP_ROOT/dart.log")" "$(cat "$TEMP_ROOT/dart.log")" 'Flutter uses its cached Dart SDK'

cp "$WORKSPACE/multiplexor" "$TEMP_ROOT/binary-before"
failure=0
FIXTURE_DART_EXIT=29 MULTIPLEXOR_REBUILD=1 run_launcher --version || failure=$?
cmp "$TEMP_ROOT/binary-before" "$WORKSPACE/multiplexor"
assert_equal 1 "$failure" 'failed compile returns failure and preserves the previous binary'
assert_equal '' "$(find "$WORKSPACE" -name 'multiplexor.building.*' -print)" 'failed compile removes its staging binary'

rm "$HARNESS_DIR/node_modules/.package-lock.json" "$TEMP_ROOT/arguments"
failure=0
FIXTURE_NPM_EXIT=31 run_launcher gameplay doctor || failure=$?
assert_equal 1 "$failure" 'failed npm install stops gameplay launch'
assert_equal absent "$([[ -f "$TEMP_ROOT/arguments" ]] && printf present || printf absent)" 'failed install never executes the binary'
failure=0
FIXTURE_NPM_EXIT=31 run_launcher bootstrap || failure=$?
assert_equal 1 "$failure" 'failed bootstrap returns failure'
assert_equal absent "$([[ -f "$TEMP_ROOT/forbidden.log" ]] && printf present || printf absent)" 'Unix never invokes Windows bootstrap tools or the Flutter wrapper'
assert_equal absent "$([[ -f "$WORKSPACE/multiplexor.exe" ]] && printf present || printf absent)" 'Unix retains the extensionless executable'
printf 'Passed %s launcher checks.\n' "$passed"
