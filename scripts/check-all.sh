#!/usr/bin/env bash
# 저장소 게이트. CI 가 없으므로 병합 전 macOS 에서 직접 돌린다(AGENTS.md).
#
# 이 저장소는 brew 로 나가는 CLI(Bun 코어 + Swift Apple 헬퍼)와 plug-hole 에 등록된
# 에이전트 플러그인을 배포한다. 게이트는 둘 다 본다.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly REPO_ROOT
readonly LOG_SCOPE="check:repository"

log() { printf '%s [%s] %s\n' "$1" "$2" "$3" >&2; }
fail() { log error "$LOG_SCOPE:failure" "$1"; exit 1; }

log info "$LOG_SCOPE:start" "root=${REPO_ROOT##*/}"
# 0. 도구 판(bunny-holes/sherpa#71). 소유자 결정(2026-11-22)은 도구와 의존성을 늘 최신 안정판으로, 정확한 판으로
#    고정해 두는 것이다(AGENTS.md). 코어는 core/package.json 의 devEngines.packageManager 가 적은 Bun 하나로
#    설치·시험·빌드하고, bun build --compile 은 그 런타임을 dist/sherpa 에 넣는다. Bun 은 이 필드를 읽지 않는다.
#    1.4.5 의 bun install 은 판이 달라도, onFail 이 error 여도 말없이 설치했고, 이 필드를 읽는 것은 Vite+ 의 vp 다
#    (live-evidence.md 2026-11-22). 그래서 PATH 의 첫 bun 이 선언한 판이 아니면 아무것도 빌드하기 전에 멈춘다.
#    확인은 scripts/lib/bun-pin.sh 한 곳에 있고 scripts/package.sh 도 그것을 쓴다.
. "$REPO_ROOT/scripts/lib/bun-pin.sh"
log info "check:environment:start" "manifest=core/package.json"
bun_pin_require "$REPO_ROOT" || fail "$BUN_PIN_FAILURE"
# 고정이 실제로 거부하는지도 본다. 다른 판을 답하는 가짜 bun 을 PATH 앞에 두면 package.sh 는 아무것도 빌드하기 전에
# 게이트와 같은 이름으로 멈춰야 한다. 가짜는 --version 밖의 호출에 실패하므로 확인을 건너뛴 package.sh 는 다른 이름으로
# 멈춘다. 같은 가짜를 컴파일한 코어로 넘기면 다른 런타임을 품은 코어이므로 core_runtime_mismatch 여야 한다.
pin_probe="$(mktemp -d)"
cat >"$pin_probe/bun" <<'SH'
#!/bin/sh
[ "$1" = --version ] && { echo 0.0.1; exit 0; }
exit 97
SH
chmod +x "$pin_probe/bun"
if package_refusal="$(PATH="$pin_probe:$PATH" SHERPA_DIST="$pin_probe/dist" bash "$REPO_ROOT/scripts/package.sh" 2>&1 >/dev/null)"; then
  rm -rf "$pin_probe"
  fail "reason=package_ignored_bun_pin"
fi
case "$package_refusal" in
  *"[release:package:failure] reason=bun_version_mismatch expected=$BUN_PIN_VERSION actual=0.0.1 path="*) ;;
  *)
    printf '%s\n' "$package_refusal" | tail -5 >&2
    rm -rf "$pin_probe"
    fail "reason=package_bun_refusal_unexpected"
    ;;
esac
runtime_refusal=accepted
bun_pin_verify_runtime "$pin_probe/bun" probe || runtime_refusal="$BUN_PIN_FAILURE"
rm -rf "$pin_probe"
[ "$runtime_refusal" = "reason=core_runtime_mismatch expected=$BUN_PIN_VERSION actual=0.0.1 file=probe" ] \
  || fail "reason=runtime_check_unexpected result=${runtime_refusal%% *}"
xcode_version="$(xcodebuild -version 2>/dev/null | awk 'NR == 1 { v = $2 } NR == 2 { b = $3 } END { print v "/" b }')" \
  || xcode_version=unknown
swift_version="$(swift --version 2>&1 | sed -nE 's/.*Swift version ([0-9.]+).*/\1/p')" || swift_version=unknown
log info "check:environment:success" "bun=$BUN_PIN_VERSION xcode=$xcode_version swift=${swift_version:-unknown}"

# 새 릴리스 알림. 바깥 릴리스로 같은 커밋의 결과가 바뀌면 안 되므로 warn 만 내고 게이트를 실패시키지 않는다.
# 출처와 한도는 스크립트에 적었다.
python3 "$REPO_ROOT/scripts/checks/notify_new_releases.py" "$REPO_ROOT" "$BUN_PIN_VERSION" \
  || log warn "check:currency:failure" "reason=notifier_exit_$? — new releases are UNCHECKED"

# 1. Swift 서식(bunny-holes/sherpa#70). 기준은 저장소 루트의 .swift-format 하나다. swift-format 은 파일의 폴더에서
#    위로 올라가며 가장 가까운 .swift-format 을 읽으므로 이 파일이 저장소의 모든 Swift 파일에 걸린다. Git 이 보는
#    Swift 파일(추적한 것과 무시하지 않은 새 파일) 전부를 Xcode 도구 사슬의 swift format 으로 본다. 도구 사슬이
#    바뀌어 출력이 달라지면 swift format --in-place 로 다시 맞춘 style: 커밋을 만들고 .git-blame-ignore-revs 에
#    적는다. 몇 초면 끝나므로 빌드보다 먼저 돈다.
swift_format_version="$(swift format --version)" || fail "reason=swift_format_unavailable"
log info "check:swift-format:start" "version=$swift_format_version config=.swift-format"
swift_sources=()
while IFS= read -r -d '' source; do
  # 지웠지만 아직 색인에 남은 파일은 건너뛴다.
  if [ -f "$REPO_ROOT/$source" ]; then swift_sources+=("$source"); fi
done < <(git -C "$REPO_ROOT" ls-files -z --cached --others --exclude-standard -- '*.swift')
[ "${#swift_sources[@]}" -gt 0 ] || fail "reason=swift_sources_missing"
format_log="$(mktemp)"
if ! (cd "$REPO_ROOT" && swift format lint --strict --parallel -- "${swift_sources[@]}") 2>"$format_log"; then
  head -40 "$format_log" >&2
  findings="$(grep -c ': error: ' "$format_log" || true)"
  rm -f "$format_log"
  fail "reason=swift_format_violation findings=$findings"
fi
rm -f "$format_log"
log info "check:swift-format:success" "files=${#swift_sources[@]}"

# 2. Swift 패키지 전부. eventkit-service 만 돌리던 시절, worker-protocol 과
#    foundation-models-service 의 테스트 34 개가 아무도 돌리지 않는 채로 남아 있었다.
#    돌리지 않는 테스트는 없는 테스트다.
#    foundation-models-service 는 CLI 가 부르지 않는다 — 의도적으로 배선하지 않은 채
#    보존한다(승인된 계약 둘의 유일한 구현. docs/roadmap/README.md Phase 2).
#    이 패키지가 platforms: [.macOS(.v26)] 이라 게이트 전체가 macOS 26 이상을 요구한다.
#    sherpa-app 은 앱과 중계의 라이브러리, 패키지의 sherpa-relay 와 그 시험 프로그램이다. 프로세스 시험이
#    swift build 가 만든 DEBUG 실행 파일을 ad-hoc 서명해 띄우므로 build 가 test 보다 먼저다(계약 §13.2).
#    Sherpa.app 번들은 코어를 빌드한 뒤 3.1 에서 Xcode 프로젝트가 만든다.
readonly SWIFT_PACKAGES="worker-protocol foundation-models-service eventkit-service sherpa-app"
for package in $SWIFT_PACKAGES; do
  log info "check:swift:start" "package=$package"
  swift build --package-path "$REPO_ROOT/apple/$package" >/dev/null \
    || fail "reason=swift_build_failed package=$package"
  # 실패하면 어느 시험이 왜 실패했는지 남긴다. 한 번 실패하고 다시 돌리면 통과하는 시험은 출력이 없으면
  # 찾을 수 없다.
  test_log="$(mktemp)"
  if ! swift test --package-path "$REPO_ROOT/apple/$package" >"$test_log" 2>&1; then
    grep -E '✘|error:|Expectation failed' "$test_log" | tail -40 >&2
    rm -f "$test_log"
    fail "reason=swift_test_failed package=$package"
  fi
  rm -f "$test_log"
done

log info "check:swift:success" "packages=4"

# 릴리스 빌드는 실행 경로, 소켓 경로, 서명 요건을 바꾸는 시험용 변수를 읽지 않는다(계약 §2, §13.2).
# 같은 사용자의 아무 프로세스나 launchctl setenv 로 그 값을 앱에 넣을 수 있기 때문이다. DEBUG 빌드에
# 있는 이름이 릴리스 빌드에서 사라졌는지 본다. DEBUG 쪽에 이름이 없으면 이 검사는 아무것도 보지 못하므로
# 그것도 실패로 친다. Swift 는 15 바이트 이하의 문자열 리터럴을 명령어 안에 넣어 grep 이 찾지 못하므로
# 이름은 16 바이트 이상이어야 한다. 여기서는 패키지의 중계를 보고, 번들의 앱과 중계는 3.1 에서 본다.
readonly APP_PACKAGE="$REPO_ROOT/apple/sherpa-app"
readonly RELAY_TEST_VARIABLES="SHERPA_APP_SOCKET SHERPA_APP_REQUIREMENT"
readonly APP_TEST_VARIABLES="SHERPA_APP_SOCKET SHERPA_TEST_CORE_BIN SHERPA_RELAY_REQUIREMENT SHERPA_CORE_REQUIREMENT SHERPA_TEST_STATE_FOLDER"
# 이름이 DEBUG 실행 파일에는 있고 릴리스 실행 파일에는 없어야 한다. 인자: 이름표, DEBUG 파일, 릴리스 파일, 이름들.
check_test_variables() {
  local label="$1" debug_file="$2" release_file="$3" name
  shift 3
  for name in "$@"; do
    [ "$(printf '%s' "$name" | LC_ALL=C wc -c | tr -d ' ')" -ge 16 ] \
      || fail "reason=test_variable_name_too_short product=$label name=$name"
    LC_ALL=C grep -q -a -F "$name" "$debug_file" \
      || fail "reason=debug_variable_missing product=$label name=$name"
    if LC_ALL=C grep -q -a -F "$name" "$release_file"; then
      fail "reason=release_reads_test_variable product=$label name=$name"
    fi
  done
}
log info "check:app-release:start" "package=sherpa-app"
for product in sherpa-relay sherpa-app-testhost; do
  swift build -c release --package-path "$APP_PACKAGE" --product "$product" >/dev/null \
    || fail "reason=app_release_build_failed product=$product"
done
check_test_variables sherpa-relay "$APP_PACKAGE/.build/debug/sherpa-relay" "$APP_PACKAGE/.build/release/sherpa-relay" \
  $RELAY_TEST_VARIABLES

# 릴리스 중계에 시험용 변수를 줘도 기본 경로로 간다. 가짜 앱(식별자 dev.xiyo.sherpa 로 ad-hoc 서명한
# 사본)을 다른 경로에 띄우고, 같은 변수를 준 DEBUG 중계가 거기 붙어 0 으로 끝나는 것을 먼저 본 뒤, 릴리스 중계는
# 거기 붙지 않고 기본 경로에서 69(앱 없음) 또는 77(실행 중인 앱이 이 중계를 거부)로 끝나야 한다.
app_probe="$(mktemp -d)"
printf '%s\n' '{"sherpa_app":1,"status":"ready","reason":null,"version":"0.0.0"}' >"$app_probe/preface"
cp "$APP_PACKAGE/.build/debug/sherpa-fake-app" "$app_probe/sherpa-fake-app"
codesign --force --sign - --identifier dev.xiyo.sherpa "$app_probe/sherpa-fake-app" 2>/dev/null   || { rm -rf "$app_probe"; fail "reason=fake_app_sign_failed"; }
"$app_probe/sherpa-fake-app" "$app_probe/app.sock" "$app_probe/preface" echo 2>"$app_probe/fake-app.log" &
fake_app=$!
stop_fake_app() { kill "$fake_app" 2>/dev/null || true; wait "$fake_app" 2>/dev/null || true; rm -rf "$app_probe"; }
for _ in $(seq 50); do
  grep -q 'fake-app: listening' "$app_probe/fake-app.log" && break
  sleep 0.1
done
grep -q 'fake-app: listening' "$app_probe/fake-app.log" || { stop_fake_app; fail "reason=fake_app_not_listening"; }
probe_relay() {
  LOG_LEVEL=debug SHERPA_APP_SOCKET="$app_probe/app.sock" SHERPA_APP_REQUIREMENT='identifier "dev.xiyo.sherpa"' \
    "$1" </dev/null >/dev/null 2>"$app_probe/relay.log"
}
probe_relay "$APP_PACKAGE/.build/debug/sherpa-relay" \
  || { stop_fake_app; fail "reason=debug_relay_ignored_test_variables"; }
[ "$(grep -c 'fake-app: accepted' "$app_probe/fake-app.log")" = 1 ] \
  || { stop_fake_app; fail "reason=debug_relay_not_accepted"; }
release_exit=0
probe_relay "$APP_PACKAGE/.build/release/sherpa-relay" || release_exit=$?
grep -q '\[relay:socket:connect\] socket=default' "$app_probe/relay.log" \
  || { stop_fake_app; fail "reason=release_relay_used_override"; }
[ "$(grep -c 'fake-app: accepted' "$app_probe/fake-app.log")" = 1 ] \
  || { stop_fake_app; fail "reason=release_relay_reached_override"; }
case "$release_exit" in
  69 | 77) ;;
  *) stop_fake_app; fail "reason=release_relay_unexpected_exit exit=$release_exit" ;;
esac
stop_fake_app

# 릴리스 앱 쪽도 돌려 본다. 시험 호스트는 앱과 같은 AppServerConfiguration.resolve 를 쓰고
# --print-configuration 으로 그 결과를 쓴다. 시험용 변수를 모두 주면 DEBUG 빌드는 그 값을 쓰고(대조),
# 릴리스 빌드는 하나도 쓰지 않고 번들 배치와 운영 요건을 쓴다.
config_probe="$(mktemp -d)"
injected_requirement='identifier "gate.injected"'
print_configuration() {
  SHERPA_APP_SOCKET="$config_probe/injected.sock" SHERPA_TEST_CORE_BIN="$config_probe/injected-core" \
    SHERPA_RELAY_REQUIREMENT="$injected_requirement" SHERPA_CORE_REQUIREMENT="$injected_requirement" \
    "$1" --print-configuration 2>/dev/null
}
debug_configuration="$(print_configuration "$APP_PACKAGE/.build/debug/sherpa-app-testhost")" \
  || { rm -rf "$config_probe"; fail "reason=debug_configuration_failed"; }
release_configuration="$(print_configuration "$APP_PACKAGE/.build/release/sherpa-app-testhost")" \
  || { rm -rf "$config_probe"; fail "reason=release_configuration_failed"; }
for line in "socket=$config_probe/injected.sock" "core=$config_probe/injected-core" \
  "core_requirement=$injected_requirement" "relay_requirement=$injected_requirement"; do
  printf '%s\n' "$debug_configuration" | grep -qxF "$line" \
    || { rm -rf "$config_probe"; fail "reason=debug_ignored_test_variable field=${line%%=*}"; }
  if printf '%s\n' "$release_configuration" | grep -qxF "$line"; then
    rm -rf "$config_probe"; fail "reason=release_reads_test_variable field=${line%%=*}"
  fi
done
rm -rf "$config_probe"
for line in "socket_override=false" "core=$APP_PACKAGE/.build/release/sherpa-core" \
  'core_requirement=anchor apple generic and certificate leaf[subject.OU] = "FN2KZ2J47B" and identifier "dev.xiyo.sherpa.core"' \
  'relay_requirement=anchor apple generic and certificate leaf[subject.OU] = "FN2KZ2J47B" and identifier "dev.xiyo.sherpa.relay"'; do
  printf '%s\n' "$release_configuration" | grep -qxF "$line" \
    || fail "reason=release_configuration_unexpected field=${line%%=*}"
done
log info "check:app-release:success" "release_relay_exit=$release_exit"

# 3. Bun + TypeScript 코어(ADR-0008). 포맷·린트·타입 검사, Bun 런타임 위의 vitest,
#    그리고 배포와 같은 단일 실행 파일 빌드. 테스트를 `vp test` 로 돌리면 Node 에서 돌아
#    bun:sqlite 를 못 읽는다.
readonly CORE="$REPO_ROOT/core"
log info "check:core:start" "root=core"
(cd "$CORE" && bun install --frozen-lockfile >/dev/null) || fail "reason=core_install_failed"
(cd "$CORE" && "$CORE/node_modules/.bin/vp" check >/dev/null) || fail "reason=core_check_failed"
# 단위 시험의 planner 스키마 시험은 2 에서 빌드한 헬퍼에 권한이 필요 없는 요청만 넣어
# protocol.invalid_payload 가 아님을 본다(app-connection-v1 §13.1).
export SHERPA_APPLE_BIN="$REPO_ROOT/apple/eventkit-service/.build/debug/sherpa-apple"
(cd "$CORE" && bun run test >/dev/null) || fail "reason=core_test_failed"
(cd "$CORE" && bun run build >/dev/null) || fail "reason=core_build_failed"
# MCP stdio 명령 시험: 빌드한 dist/sherpa app serve 를 가짜 앱이 프레임으로 몬다(§13.1).
# 30초 확인 대기와 5초 발견 대기를 실제 시계로 돌아 40초쯤 걸린다.
(cd "$CORE" && bun run test:stdio >/dev/null) || fail "reason=core_stdio_test_failed"

# --version 출력 형식은 계약이다. Formula 의 test 가 이 모양을 파싱한다.
binary="$CORE/dist/sherpa"
raw="$("$binary" --version)"
printf '%s' "$raw" | grep -Eq '^sherpa [0-9]+\.[0-9]+\.[0-9]+$' \
  || fail "reason=version_format_broken output=$raw"
cli_version="$(printf '%s' "$raw" | awk '{print $2}')"

# 빌드한 코어를 DEBUG 앱 시험 호스트가 띄운다(§13.3): 중계 셋의 MCP 세션, 앱이 여는 채팅 채널, 그 채널 위의 채팅
# 세션. 채널 시험은 제공자에 묻기 전에 코어가 답하는 것만 보고, 세션 시험의 요청은 아무도 듣지 않는 루프백 포트로
# 가므로 이 Mac 밖으로 나가는 것이 없다.
readonly APP_CORE_TESTS="servesThreeConcurrentMCPClientsThroughTheBuiltCore servesChatChannelsThroughTheBuiltCore runsAChatSessionThroughTheBuiltCore"
log info "check:app-core:start" "filter=ThroughTheBuiltCore tests=3"
integration_log="$(mktemp)"
if ! SHERPA_INTEGRATION_CORE="$binary" SHERPA_INTEGRATION_VERSION="$cli_version" \
  swift test --skip-build --package-path "$APP_PACKAGE" --filter ThroughTheBuiltCore >"$integration_log" 2>&1; then
  grep -E '✘|error:|Expectation failed' "$integration_log" | tail -40 >&2
  rm -f "$integration_log"
  fail "reason=app_core_integration_failed"
fi
# 걸러진 시험이 없어도 swift test 는 0 으로 끝난다. 이름이 바뀐 시험이 말없이 빠지지 않도록 셋이 돌아 통과했는지 본다.
for name in $APP_CORE_TESTS; do
  if ! grep -qF "Test $name() passed" "$integration_log"; then
    rm -f "$integration_log"
    fail "reason=app_core_integration_not_run test=$name"
  fi
done
rm -f "$integration_log"
log info "check:app-core:success" "filter=ThroughTheBuiltCore tests=3"

[ "$("$SHERPA_APPLE_BIN" --version)" = "sherpa-apple $cli_version" ] \
  || fail "reason=helper_version_mismatch cli=$cli_version"

# 코어가 품은 Bun 런타임도 0 에서 확인한 판이어야 한다(bunny-holes/sherpa#71).
bun_pin_verify_runtime "$binary" core/dist/sherpa || fail "$BUN_PIN_FAILURE"

# 실패는 이름 있는 오류 코드로 끝나야 한다. 최상위 catch 가 알 수 없는 실패를 stdout·stderr
# 0 바이트로 끝내던 것을 이 호출로 재현했다. {} 는 봉투 검사에서 거부되므로 EventKit 과
# 기록부에 닿기 전에 끝난다. 코어가 헬퍼에 넘기고 헬퍼의 응답과 종료 코드를 그대로 돌려줘야 한다.
if probe="$(printf '{}' | "$binary" planner request 2>/dev/null)"; then
  fail "reason=invalid_request_accepted"
fi
python3 -c 'import json, sys; assert json.loads(sys.argv[1]) == {"status": "failed", "error": "protocol.invalid_envelope"}' "$probe" \
  || fail "reason=failure_unnamed output=$probe"

# 헬퍼는 권한 책임을 놓고(disclaim) 자신을 한 번 다시 띄워 macOS 권한의 주체가 된다. 그래야
# Calendar 사용 설명이 없는 호스트(Claude 데스크톱)에서도 권한 창이 뜬다(2026-11-20 실측). 다시
# 띄운 자식의 출력과 종료 코드가 그대로 돌아오는지, 실제로 다시 띄웠는지를 본다.
relaunch_log="$(mktemp)"
if relaunch="$(printf '{}' | LOG_LEVEL=debug "$SHERPA_APPLE_BIN" planner request 2>"$relaunch_log")"; then
  rm -f "$relaunch_log"; fail "reason=helper_relaunch_accepted_invalid_request"
fi
grep -q 'relaunched with responsibility disclaimed' "$relaunch_log" \
  || { rm -f "$relaunch_log"; fail "reason=helper_not_relaunched"; }
rm -f "$relaunch_log"
printf '%s' "$relaunch" | grep -q '"protocol.invalid_envelope"' \
  || fail "reason=helper_relaunch_lost_output output=$relaunch"

# 응답이 한도를 넘는 경로를 명령으로 지난다. 8 MiB 짜리 캘린더 없이 닿도록
# SHERPA_APPLE_RESPONSE_LIMIT_BYTES 로 한도만 낮춘다(올릴 수는 없다). 권한이 필요 없는
# capabilities 읽기는 10 KB 쯤이라 1 KiB 한도를 넘는다. 읽기는 효과 없이 failed 이고,
# 종료 코드 0 의 프로토콜 응답이어야 한다. 받아들일 수 없는 값은 무시되어 그대로 성공한다.
capabilities='{"kind":"request","protocol_version":"2.0.0","application_contract":"sherpa.planner.v2","request_id":"gate-1","operation_id":"gate-1","capability":"capabilities","payload":{"schema":"sherpa.planner.capabilities.request.v2"},"deadline_ms":30000,"idempotency_key":"gate-1","policy":{"effect":"read","required_evidence":"none","artifact_directory":null}}'
oversized="$(printf '%s' "$capabilities" | SHERPA_APPLE_RESPONSE_LIMIT_BYTES=1024 "$binary" planner request 2>/dev/null)" \
  || fail "reason=oversized_read_exit_nonzero"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert len(sys.argv[1].encode()) <= 1024
assert d["status"] == "failed" and d.get("result") is None and d["operation_id"] == "gate-1"
assert d["error"] == {"code": "protocol.result_too_large", "retry": "never"}
assert d["effect"] == {"kind": "none", "state": "not_applicable"}
' "$oversized" || fail "reason=oversized_read_misreported output=$oversized"
ignored="$(printf '%s' "$capabilities" | SHERPA_APPLE_RESPONSE_LIMIT_BYTES=1 "$binary" planner request 2>/dev/null)" \
  || fail "reason=rejected_limit_override_failed"
python3 -c 'import json, sys; assert json.loads(sys.argv[1])["status"] == "succeeded"' "$ignored" \
  || fail "reason=rejected_limit_override_applied"
log info "check:core:success" "cli_version=$cli_version"

# 3.1 Sherpa.app 번들. apple/sherpa-app/Sherpa.xcodeproj 가 앱과 sherpa-relay 를 빌드하고, Embed Core
#     단계가 방금 빌드한 core/dist/sherpa 를 확인해 넣는다(계약 §2). Xcode 의 스크립트 PATH 에는 bun 이
#     없어 코어는 그 전에 빌드해야 한다. 서명은 소유자의 Developer ID 인증서로 한다.
readonly XCODE_DERIVED="$APP_PACKAGE/.build/xcode"
log info "check:app-bundle:start" "project=Sherpa.xcodeproj"
security find-identity -v -p codesigning | grep -q '"Developer ID Application: .*(FN2KZ2J47B)"' \
  || fail "reason=developer_id_identity_missing team=FN2KZ2J47B"
xcode_log="$(mktemp)"
xcode_build() {
  xcodebuild build -project "$APP_PACKAGE/Sherpa.xcodeproj" -scheme Sherpa -configuration "$1" \
    -destination 'generic/platform=macOS' -derivedDataPath "$XCODE_DERIVED" "${@:2}" >"$xcode_log" 2>&1
}
# 실패해야 할 빌드가 성공하면 로그에 error: 줄이 없다. 그러면 grep 이 1 로 끝나 set -e 가 fail 보다 먼저 게이트를
# 멈추고 실패 이유가 빠졌다(2026-11-22 재현). 그래서 grep 의 결과는 보지 않는다.
xcode_failed() { grep -E 'error:' "$xcode_log" | tail -20 >&2 || true; rm -f "$xcode_log"; fail "$1"; }
# 증분 빌드는 서명 설정만 바뀐 중계를 번들에 다시 복사하지 않았다(2026-11-21 실측). 처음부터 빌드한다.
rm -rf "$XCODE_DERIVED"

# 낡은 코어 거부. #44 전의 낡은 core/dist/sherpa 가 번들에 들어가 앱이 코어를 다섯 번 띄우다 멈춘 것을
# 2026-11-21 에 재현했다. 그 코어처럼 `app serve` 를 모르는 가짜 코어를 SHERPA_CORE 로 넘기면 빌드가
# core_not_mux 로 실패하고, 번들에는 서명도 실행 파일도 남지 않아야 한다.
stale_probe="$(mktemp -d)"
cat > "$stale_probe/core" <<'SH'
#!/bin/sh
echo '{"ok":false,"error":{"code":"invalidRequest"}}'
exit 64
SH
chmod +x "$stale_probe/core"
if xcode_build Debug SHERPA_CORE="$stale_probe/core"; then
  rm -rf "$stale_probe"; xcode_failed "reason=app_bundle_accepted_stale_core"
fi
rm -rf "$stale_probe"
grep -q 'reason=core_not_mux' "$xcode_log" || xcode_failed "reason=app_bundle_stale_core_unnamed"
debug_app="$XCODE_DERIVED/Build/Products/Debug/Sherpa.app"
if [ -e "$debug_app/Contents/_CodeSignature" ] || [ -n "$(ls -A "$debug_app/Contents/MacOS" 2>/dev/null)" ]; then
  xcode_failed "reason=app_bundle_built_with_stale_core"
fi

# 다른 Bun 런타임을 품은 코어 거부(bunny-holes/sherpa#71). Embed Core 단계는 인사를 본 뒤 0 에서 확인한 판을
# BUN_BE_BUN=1 로 코어에 묻는다. 인사는 맞고 런타임만 0.0.1 이라고 답하는 가짜 코어를 SHERPA_CORE 로 넘기면
# 빌드가 core_runtime_mismatch 로 실패하고, 번들에는 서명도 실행 파일도 남지 않아야 한다.
runtime_probe="$(mktemp -d)"
cat >"$runtime_probe/core" <<SH
#!/bin/sh
[ "\${BUN_BE_BUN:-}" = 1 ] && [ "\$1" = --version ] && { echo 0.0.1; exit 0; }
[ "\$1" = app ] && [ "\$2" = serve ] && { printf '0\thello\t{"mux":3,"version":"%s"}\n' "$cli_version"; exit 0; }
exit 64
SH
chmod +x "$runtime_probe/core"
if xcode_build Debug SHERPA_CORE="$runtime_probe/core"; then
  rm -rf "$runtime_probe"; xcode_failed "reason=app_bundle_accepted_runtime_mismatch"
fi
rm -rf "$runtime_probe"
grep -qF "reason=core_runtime_mismatch expected=$BUN_PIN_VERSION actual=0.0.1 file=SHERPA_CORE" "$xcode_log" \
  || xcode_failed "reason=app_bundle_runtime_mismatch_unnamed"
if [ -e "$debug_app/Contents/_CodeSignature" ] || [ -n "$(ls -A "$debug_app/Contents/MacOS" 2>/dev/null)" ]; then
  xcode_failed "reason=app_bundle_built_with_runtime_mismatch"
fi

xcode_build Debug || xcode_failed "reason=app_debug_build_failed"
xcode_build Release || xcode_failed "reason=app_release_build_failed"
rm -f "$xcode_log"
release_app="$XCODE_DERIVED/Build/Products/Release/Sherpa.app"
check_test_variables Sherpa "$debug_app/Contents/MacOS/Sherpa" "$release_app/Contents/MacOS/Sherpa" \
  $APP_TEST_VARIABLES
check_test_variables Sherpa.app/sherpa-relay "$debug_app/Contents/MacOS/sherpa-relay" \
  "$release_app/Contents/MacOS/sherpa-relay" $RELAY_TEST_VARIABLES

# 릴리스 번들의 배치, Info.plist, 서명. 셋 다 계약 §2 의 식별자와 hardened runtime 이고, 지정 요건이 팀을
# 이름한다(§4). 권한 항목은 앱만 갖는다. 보안 타임스탬프는 내보내기(-exportArchive)가 붙인다.
[ "$(ls "$release_app/Contents/MacOS" | LC_ALL=C sort | tr '\n' ' ')" = "Sherpa sherpa-core sherpa-relay " ] \
  || fail "reason=app_bundle_layout_unexpected"
python3 - "$release_app/Contents/Info.plist" "$cli_version" <<'PY' || fail "reason=app_info_plist_unexpected"
import plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
expected = {"CFBundleIdentifier": "dev.xiyo.sherpa", "CFBundleExecutable": "Sherpa", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": sys.argv[2], "CFBundleVersion": sys.argv[2], "LSUIElement": True,
            "CFBundleInfoDictionaryVersion": "6.0", "CFBundleSupportedPlatforms": ["MacOSX"]}
wrong = [key for key, value in expected.items() if info.get(key) != value]
wrong += [key for key in ("NSCalendarsFullAccessUsageDescription", "NSRemindersFullAccessUsageDescription",
                          "NSAppleEventsUsageDescription", "DTXcode", "DTSDKName") if not info.get(key)]
sys.exit(f"Info.plist: {', '.join(wrong)}" if wrong else 0)
PY
codesign --verify --strict --deep "$release_app" 2>/dev/null || fail "reason=app_bundle_signature_invalid"
entitlement_keys() {
  codesign -d --entitlements - --xml "$1" 2>/dev/null | python3 -c '
import plistlib, sys
data = sys.stdin.buffer.read()
print(" ".join(sorted(plistlib.loads(data))) if data.strip() else "")'
}
for entry in "Sherpa:dev.xiyo.sherpa:com.apple.security.automation.apple-events com.apple.security.personal-information.calendars" \
  "sherpa-relay:dev.xiyo.sherpa.relay:" "sherpa-core:dev.xiyo.sherpa.core:"; do
  name="${entry%%:*}"
  rest="${entry#*:}"
  identifier="${rest%%:*}"
  executable="$release_app/Contents/MacOS/$name"
  details="$(codesign -dv "$executable" 2>&1)"
  printf '%s\n' "$details" | grep -qx "Identifier=$identifier" || fail "reason=identifier_mismatch file=$name"
  printf '%s\n' "$details" | grep -q '^CodeDirectory .*flags=.*(runtime)' || fail "reason=runtime_missing file=$name"
  requirement="$(codesign -d -r- "$executable" 2>&1)"
  for clause in "identifier \"$identifier\"" 'anchor apple generic' 'certificate leaf[subject.OU] = FN2KZ2J47B'; do
    printf '%s' "$requirement" | grep -qF "$clause" || fail "reason=requirement_unexpected file=$name clause=$clause"
  done
  [ "$(entitlement_keys "$executable")" = "${rest#*:}" ] || fail "reason=entitlements_unexpected file=$name"
done
[ "$("$release_app/Contents/MacOS/sherpa-relay" --version)" = "sherpa-relay $cli_version" ] \
  || fail "reason=bundled_relay_version_mismatch cli=$cli_version"
# 번들에 든 코어도 0 에서 확인한 Bun 런타임을 품어야 한다(bunny-holes/sherpa#71).
bun_pin_verify_runtime "$release_app/Contents/MacOS/sherpa-core" Sherpa.app/sherpa-core || fail "$BUN_PIN_FAILURE"
log info "check:app-bundle:success" "version=$cli_version configuration=Release signed=developer_id"

# 4. 에이전트 플러그인. 스킬은 Sherpa.app 의 MCP 도구를 부른다. 코어의 도구 등록부에서 이름을 뽑아
#    넘겨 스킬이 적은 도구가 서버에 실제로 있는지 확인시키고, 방금 빌드한 바이너리를 넘겨 스킬이
#    사용자에게 안내하는 명령(kakaotalk setup)이 있는지 확인시킨다.
mcp_tools="$(mktemp "${TMPDIR:-/tmp}/sherpa-mcp-tools.XXXXXX")"
(cd "$CORE" && bun -e '
const { plannerEntries } = await import("./src/mcp/registry.ts");
const { coreEntries } = await import("./src/mcp/core-tools.ts");
for (const entry of [...plannerEntries, ...coreEntries]) console.log(entry.name);
' > "$mcp_tools") || { rm -f "$mcp_tools"; fail "reason=mcp_tool_list_failed"; }
SHERPA_BINARY="$binary" SHERPA_MCP_TOOLS="$mcp_tools" bash "$REPO_ROOT/plugins/sherpa/scripts/check.sh" \
  || { rm -f "$mcp_tools"; fail "reason=plugin_check_failed"; }
rm -f "$mcp_tools"

# 5. 자체 카탈로그가 다시 생기면 같은 플러그인이 두 목록에 보인다.
for catalog in "$REPO_ROOT/.claude-plugin/marketplace.json" "$REPO_ROOT/.agents/plugins/marketplace.json"; do
  [ ! -e "$catalog" ] || fail "reason=duplicate_marketplace_present file=${catalog#"$REPO_ROOT/"}"
done
log info "check:marketplace:success" "source=plug-hole"

# 6. 문서 구조. 제목 앞에 본문이 오면 렌더러가 제목 없는 문서로 읽는다.
python3 "$REPO_ROOT/scripts/checks/verify_docs.py" "$REPO_ROOT" || fail "reason=doc_structure_invalid"
# 사용 문서가 안내하는 명령이 실제로 있는가. 0.7.1 의 live-validation.md 가 없는 명령을 안내했다.
help_snapshot="$(mktemp "${TMPDIR:-/tmp}/sherpa-help.XXXXXX")"
"$binary" --help > "$help_snapshot"
python3 "$REPO_ROOT/scripts/checks/verify_doc_commands.py" "$REPO_ROOT" "$help_snapshot" \
  || { rm -f "$help_snapshot"; fail "reason=doc_names_unknown_command"; }
rm -f "$help_snapshot"
log info "check:docs:success" "structure, links and commands"

# 7. 릴리스 경로. brew 가 없으면 건너뛰되 건너뛴 사실을 남긴다.
#    SHERPA_SKIP_RELEASE=1 로 명시적으로 끌 수 있다 — 반복 실행에서 느리기 때문이다.
if [ "${SHERPA_SKIP_RELEASE:-0}" = "1" ]; then
  log warn "check:release:skipped" "reason=explicitly_disabled — release path is UNVERIFIED"
elif command -v brew >/dev/null 2>&1; then
  bash "$REPO_ROOT/scripts/check-release.sh" || fail "reason=release_check_failed"
else
  log warn "check:release:skipped" "reason=no_brew — release path is UNVERIFIED"
fi

log info "$LOG_SCOPE:success" "cli=$cli_version plugin=1"
