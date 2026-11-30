# sherpa HANDOFF — 2026-12-01 03:51 KST

## 목표

macOS 권한 주체인 `Sherpa.app`에서 플래너를 돌리고, 외부 에이전트는 서명된 중계의 MCP로 연결한다(ADR-0010·0011). 앱 안
채팅은 별도의 Mux 채널에서 제공자 HTTPS와 같은 도구를 쓴다(ADR-0012). 소유자가 2026-11-30에 앱을 직접 쓰는 이 길을 이어
가라고 했다. 채팅의 코드는 창까지 들어갔다. 남은 것은 키 저장소의 프로필 몫(#65), 소유자가 창을 앞에 두고 볼 것(계약
§13.4), 통합과 소유자 유료 실기(#68), 공증·cask 배포(#31)다.

## 끝난 것 (커밋·태그·실측 근거)

- CLI 0.8.6은 #94가 배포했다. ADR-0012 단계 1·2·4(#63·#64·#66)는 `main` `198f98c`까지 들어갔다. 코어는 채팅 채널, 모델
  목록, 글 차례, 도구, 다시 보내기, 대화 한도, 상태 이어 쓰기, 미결 변경 복구를 갖는다.
- 단계 3(#65) 가운데 프로필 없이 되는 몫은 PR #119(`ad59088`)다. `SherpaAppChat`이 비밀 저장소 포트, data protection
  keychain 구현, API 키 항목, 기록 키를 갖는다.
- 단계 5(#67)의 앞 네 몫은 병합됐다. PR #120(`04aff3e`)은 서버의 채팅 채널, #121(`e214991`)은 `sherpa.chat.v1`을 쓰고
  읽는 코드와 기록 저장소, #122(`49ec309`)는 채팅 하나를 모는 `ChatSession`, #123(`9dc848c`)은 창이 그릴
  모델(`ChatDesk`, `ChatPreferences`, `ChatMarkdown`)이다.
- 다섯째 몫(채팅 창)은 브랜치 `feat/chat-window`에 있고 이 파일과 함께 올린다. 근거는 계약 §2 "첫 화면"·"채팅 창",
  §7.11, §9, §13.2, §13.4, §16 과 ADR-0012·ADR-0010 의 2026-12-01 정정이다.
  - 앱 대상이 `SherpaAppChat`을 부른다(`App/ChatScreenModel.swift`의 `makeDesk`). `AppModel`이 데스크를 시작하고
    24시간마다 `prune()`을 부르며, 끝날 때 서버보다 먼저 `shutdown()`한다.
  - 첫 화면은 두 타일이다(`StatusSections.swift`의 `ChatTile`·`MCPTile`). 채팅 창은 `ChatWindow.swift`,
    `ChatConversation.swift`, `ChatComposerView.swift`, `ChatSettings.swift`, `ChatWording.swift`이고 데스크의 스냅숏만
    그린다. 앱은 상태 창이나 채팅 창이 열린 동안에만 Dock 과 Cmd-Tab 에 보인다(`AppWindows.swift`의 `WindowPresence`).
  - 데스크가 화면에 더 내놓는다. `ChatDeskSnapshot.composer`(입력 자리의 다섯 모습)와 `isConnected`,
    `ChatSnapshot.closingDone`과 `noticeIsInTranscript`다.
  - DEBUG 시험 상태: `SHERPA_TEST_STATE_FOLDER=<절대 경로>`가 있으면 키는 메모리에, 저장한 채팅은 `<폴더>/chats`에,
    설정은 defaults 도메인 `dev.xiyo.sherpa.test-state`(뜰 때 비운다)에 둔다. 릴리스 빌드는 읽지 않고 게이트가 그것을
    본다(계약 §13.2).
  - 가짜 코어가 대본대로 채팅에 답한다(`fake-core.json`의 `chat`). `ScriptedChatTests`가 MCP 가 꺼진 채 차례, 확인,
    멈추기, 다시 열기를 서버와 세션으로 끝까지 본다.
  - 함께 고친 것: 권한 단추는 누르면 설정이 열리는 상태에서 "Open Settings"라고 쓴다. `NSAppleEventsUsageDescription`이
    Messages 도 말한다. 계약 §3 "채팅 설정"의 깨진 표를 고쳤다. 플러그인의 두 README 가 상태 창의 타일을 따른다(플러그인
    0.9.3).
  - 패키지 전체 시험은 42 + 57 + 26 + 171개가 통과했다(Swift 6.4.2).
- 2026-12-01 실기(live-evidence 맨 위): 이 DEBUG 빌드를 시험 상태와 대본 가짜 코어로 열두 번 띄워 창을 앞으로 가져오지
  않고 몰았다. 첫 화면, 모델 팝오버, 동의, 흐르는 답과 끝 따라가기, 멈추기, MCP 가 꺼진 채 뜨는 확인 창, 실패 두 가지,
  단계 한도, 저장한 채팅, 키 저장과 지우기, TERM 종료를 봤고 화면 결함 여덟을 고쳤다. 제공자 요청은 없었다.
- 소유자 결정(2026-11-30): 보관 기한은 기본 30일이고 고르는 값은 1·7·30·90일이다. 채팅 창이나 상태 창이 열린 동안에만
  앱이 Dock 과 Cmd-Tab 에 보인다. 프로필(#65)은 나중에 만든다. 변경은 게이트가 통과하면 올려 PR 을 열고 손으로 병합한다.
- 2026-11-30 실측: 프로필 없는 실행 파일에서 data protection keychain 의 쓰기는 -34018, 없는 항목의 읽기는 -25300
  이었다. 같은 날 `198f98c`의 DEBUG 빌드로 시작, 번들 중계의 MCP, 코어 SIGKILL 뒤 재시작, 두 가지 종료를 봤고, 메뉴
  막대가 찬 이 Mac 에서는 앱의 항목이 가려진 쪽에 있었다(live-evidence).

## 진행 중

- 코드로 진행 중인 것은 없다. 프로필이 없어, 시험 상태 없이 띄운 앱의 채팅은 "쓸 수 없음"이다(타일의
  `Not available in this build`). 지금 채팅을 써 볼 수 있는 것은 시험 상태로 띄운 DEBUG 빌드뿐이다.
- #29와 #84의 배포 번들 실기가 남았다. 설치된 `/Applications/Sherpa.app`은 0.8.5(Mux 2 이전 판)이고 꺼져 있다.

## 하지 말 것 (실패한 시도, 되돌린 것)

- 시험 상태 없이 DEBUG 앱을 띄워 화면을 보지 않는다. 소유자의 defaults(`dev.xiyo.sherpa`)에 창 자리와
  `statusWindowShown`을 쓴다. 시험 상태에서도 화면에서 바꿔 볼 설정은 실행 인자(`-chatProvider …`)로 주지 않는다. 인자가
  저장한 값을 가려 화면이 바뀌지 않는다.
- 창을 앞으로 가져오지 않는 실기에서 확인 창이나 알림을 띄우지 않는다. 확인 창은 앱을 활성화해 화면 가운데로 나오고,
  알림 뒤에는 앱이 맨 앞이 됐다. 소유자가 화면을 쓰는 중이면 먼저 묻는다.
- SwiftUI 대화의 스크롤을 접근성으로 스크롤 막대 값을 옮겨 재지 않는다. SwiftUI 는 그것을 사람의 스크롤로 보지 않아
  다음에 자랄 때 끝으로 되돌아간다. 휠 스크롤로 잰다. 이것을 결함으로 읽고 넣었던 고침은 되돌렸다.
- `.defaultScrollAnchor(.bottom)`만으로 끝을 따라가게 두지 않는다. 내용이 자랄 때는 따라가지만 보이는 높이가
  줄면(입력란이 커지면) 끝이 가려진다.
- 표가 든 문단을 줄바꿈 도구에 넣지 않는다. 계약 §3 의 표 행이 접혀 깨졌었다. 표는 한 줄에 한 행이다.
- 채팅 메시지를 코어 출력을 읽는 스레드 밖에서 수신자에게 넘기지 않는다. `state`가 저장되기 전에 그 뒤의 작업 요청이
  실행된다. 수신자는 그 스레드를 오래 잡지 않는다.
- 세션의 자물쇠 차례는 서버의 넘기기, 세션의 `saving`, 세션의 `lock`이다. `line.close()`를 세션의 자물쇠를 쥔 채 부르지
  않는다. 메인 스레드는 `lock`만 잡는다. 데스크도 자물쇠를 쥔 채 세션을 부르지 않는다.
- 모델 목록을 물으려고 채널을 열 때 잘린 차례를 버리지 않는다. 엇갈려 온 `state`를 잃는다. 다른 채널에 `resume`이나
  `turn`을 보낼 때 버린다.
- 대화를 갖지 않은 채널(첫 `turn`을 보내지도 `resumed`를 받지도 않은 채널)의 `state`를 받지 않는다. 저장한 상태를
  덮는다.
- 기록의 쓰는 쪽을 저장할 때에야 맡지 않는다. 한 번도 저장하지 않은 닫힌 채팅이 "모두 지우기" 뒤에 되살아났다. 같은
  까닭으로 데스크는 "모두 지우기"가 끝난 뒤에 새 채팅을 연다.
- 서버가 옮겨 간 OpenAI 호환 기록에 세션을 만들지 않는다. 화면이 입력만 막으면 세션의 `listModels()`가 옛 출처로 간다.
- 목록을 다시 읽을 때를 남긴 항목 수로 판단하지 않는다. `writes`로 본다. 기한이 지난 열린 채팅은 "앞 목록에 있었고 뒤
  목록에 없음"으로 본다. 아직 저장하지 않은 채팅도 목록에 없다.
- 세션 시험에서 기록 키를 잠가 저장 실패를 만들지 않는다. 저장소가 키를 쥐고 있어 둘째 세션부터는 실패하지 않는다.
  폴더를 링크로 바꿔 만든다.
- 기록 파일을 `Data.write(options: .atomic)`으로 쓰지 않는다. 0644 로 만들고 백업 제외 표시를 지운다(ADR-0012). 시작할
  때 `chats/`를 만들지 않는다. 기록 키를 읽지 못했다고 기록을 지우지 않는다. 지우는 것은 쓸 수 있는 키체인이 키가 없다고
  답할 때뿐이다.
- typed throws 의 `do` 블록은 `do throws(ChatHistoryFailure) { … }`로 적는다. 블록 안에 `throw .x` 문이 있거나 블록이
  클로저 안에 있으면 `catch`의 오류가 `any Error`로 풀린다.
- 문서에 주소가 `javascript:`·`file:` 같은 마크다운 링크를 예로 적지 않는다. 코드 스팬 안이어도 `verify_docs.py`가 죽은
  링크로 읽는다.
- 셸이 설명자를 물려받았는지를 `: >&N` 리디렉션으로 묻지 않는다. `/bin/sh`에서 `[ -e /dev/fd/N ]`으로 묻는다.
- 키체인 읽기의 -25300 만 보고 기록 키나 API 키가 없다고 판단하지 않는다. 프로필 없는 빌드도 -25300 으로 답한다.
- 메뉴 막대 항목을 `CGWindowList`로 찾지 않는다. macOS 27 은 그 항목을 `MenuBarAgent`가 그린다. 접근성 API와 앱 안의
  `NSApp.windows`로 본다.
- 이 Mac 은 Developer mode 가 꺼져 있다. `lldb`·`heap`·`sample`을 붙이면 인증 창이 뜨므로 로그와 접근성으로 본다.
- 실제 에이전트의 협상 규격을 손으로 보낸 `initialize` 결과로 판정하지 않는다. Claude Code 실패·고정 캐시는 설치된 서버
  이름이 아닌 시험 이름과 임시 프로필에서 잰다. 2026-07-28의 확인 호출에서 `getClientVersion()`을 쓰지 않는다.
- KakaoTalk plist의 날짜·데이터를 `plutil -convert json`으로 변환하지 않는다. 통합 파서와 바이너리 변환을 쓴다.
- 코어 시험은 `bun run test`와 빌드 뒤 `bun run test:stdio`로 돌린다. `vp test`는 코어의 Bun SQLite를 읽지 못한다.
- 번들 서명 판단에는 깨끗한 Xcode derived data를 쓴다. 실행 중인 앱 종료에는 메뉴의 Quit와 같은 TERM 경로를 쓴다.

## 막힌 것 · 오너 결정 대기

- 소유자가 창을 앞에 두고 볼 것(계약 §13.4 "채팅 창과 첫 화면"): Dock 아이콘과 Cmd-Tab, 확인 창의 글과 Allow·Decline
  뒤의 대화와 포커스, 한글 조합 중의 Return, 답의 링크 시트와 "Open Link", 말줄임표 단추와 목록의 "Delete…",
  모델·제공자·보관 기한 고르기, 고정 출처 제공자의 키 흐름, 주 메뉴와 복사·붙여넣기, 프로필 없는 빌드의
  `Not available in this build`, macOS 14 다. 배경 조작으로는 재지 못했다.
- 시험이 없는 화면 동작(계약 §13.4 의 마지막 항목, §16): 입력란이 커질 때의 끝, 굴려 올린 자리, 입력란의 커서, 머리의
  높이, 빈 키 칸의 Return, 짧은 대화의 자리, 목록의 날짜다. 창을 고칠 때마다 다시 본다.
- 소유자가 볼 것: 세션은 제공자의 거절(`provider_rejected` 등)로 대화를 읽기 전용으로 두지 않는다. ADR-0012 "이어
  쓰기"의 글과 다르다. 키나 결제를 고치면 다시 보낼 수 있고 코어가 `resend`로 알리기 때문이다. 달리 정하면 화면이
  막는다.
- #65: 명시 App ID `dev.xiyo.sherpa`의 Developer ID provisioning profile 이 필요하고, 소유자가 나중에 만들기로
  했다(2026-11-30). 프로필이 오면 번들에 담고, 권한 항목과 게이트의 권한 항목 검사를 고치고, 내보낸 앱으로 실제 키체인과
  공증·기존 권한 이어짐을 잰다. 실제 `chats/`의 `tmutil isexcluded`도 그때 잰다.
- 미확인(데스크·세션·기록, 계약 §16): 실제 키체인과 실제 코어로 데스크를 돌린 적이 없다. 차례가 도는 중에 기한이 지나
  파일이 지워지고 그 차례가 `state` 없이 끝나면 그 채팅은 파일 없이 화면에 남는다. 빌드한 코어로 엇갈린 `state`의 경합을
  일으킨 적이 없다. 차례 중에 닫은 채팅의 세션은 코어가 끝날 때까지 보이는 대화를 쥔다. 찬 채팅에 글을 보낸 직후에
  닫으면 기록에 그 글과 끊김 표시가 남는다. `rename` 뒤의 폴더 항목이 전원 손실에도 남는지 재지 않았다.
- 미확인: #83 을 잴 때 패키지 전체 실행 12번 가운데 1번이 실패했고 출력이 잘려 원인을 모른다.
- #68: 소유자 키로 네 제공자의 실제 흐름·도구·이어 쓰기·유료 취소 동작을 확인한다. #39: 런처 허용 목록의 저장 위치,
  서명되지 않은 래퍼 정책, 앱 승인 UX와 철회 범위. #31: 공증·cask 배포.
- 계약·제품 미확인 항목의 원본은 연결 계약 §16과 ADR-0012를 따른다. #29·#30·#34·#35·#36·#43도 열려 있다.

## 다음 행동

1. 소유자가 화면을 본다. 코어를 빌드해 두고(`core/`에서 `bun run build`)
   `xcodebuild build -project apple/sherpa-app/Sherpa.xcodeproj -scheme Sherpa -configuration Debug`에
   `-derivedDataPath <폴더>`를 붙여 앱을 빌드한다. 앱은 `<폴더>/Build/Products/Debug/Sherpa.app`이다.
   `open -n -a <그 앱> --env SHERPA_TEST_STATE_FOLDER=/tmp/sherpa-chat`에
   `--env SHERPA_APP_SOCKET=/tmp/sherpa-chat/run/app.sock`을 붙여 띄운다. 둘째 변수는 설치 앱의 실행 폴더를 건드리지
   않게 한다. 이대로면 번들의 실제 코어가 돌므로, 설정에 넣은 키로 보내는 차례는 제공자에게 가는 유료 요청이다(#68 의
   몫). 요청 없이 보려면 가짜 코어의 변수 셋을 더한다(live-evidence 2026-12-01 의 명령, 계약 §13.2).
2. 프로필을 받으면 #65의 나머지를 하고, 설치 앱을 Mux 3 으로 바꾸는 실기와 #68을 잇는다.

## 저장소·세션 상태 (브랜치, 미커밋, 미푸시, pane)

- 원격은 `bunny-holes/sherpa`, Formula 탭은 `XIYO/homebrew-tap`, 플러그인 마켓플레이스는 `bunny-holes/plug-hole`이다.
- 작업 워크트리는 `.claude/worktrees/app-chat`이다. 이 파일을 쓰는 시점에 `feat/chat-window`는 `main` `9dc848c` 위에
  있고 올리기 직전이다. 병합됐는지는 `git log origin/main`으로 확인한다. 소유자의 체크아웃은 `main` `f8db38b`로
  `origin/main`보다 뒤다.
- 푸시하면 `.githooks/pre-push`가 그 커밋의 깨끗한 워크트리(`.claude/worktrees/pre-push.*`)에서 게이트 전체를 돌린다. 이
  Mac 에서 4~5분 걸린다. 따로 돌린 게이트가 없어도 PR 본문에는 그 실행의 결과를 적을 수 있다.
- 원격에 병합된 옛 브랜치 여덟이 남아 있다(`feat/chat-pending`, `feat/chat-resume` 등). 지우지 않았다. 이 세션이 올린
  브랜치는 병합 뒤에 지웠다.
- Homebrew CLI 0.8.6, Bun 1.4.5(`~/.bun/bin`), Xcode 27.2(27B52), Swift 6.4.2, Claude Code 2.1.332, Codex 0.172.0 이다.
  실측 기록의 에이전트 판(2.1.330, 0.171.0)보다 새 판이라 에이전트 실기는 다시 재야 한다.
- 이 세션은 Orca 의 Claude Code 이고 toolbox 의 `handoff` 스킬이 실리지 않아, 이 파일은 그 스킬의 형식을 읽고 손으로
  썼다.
