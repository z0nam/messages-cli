# messages-cli (`msg` / `messages`)

macOS **메시지(Messages)** 앱 대화를 **읽고 보내는** CLI. stdlib만 사용(외부 의존성 0).
읽기는 `chat.db`를 read-only로 보고, 보내기는 Messages.app을 osascript로 구동한다(chat.db에 쓰지 않음).
Claude Code·Codex 양쪽에서 호출할 single source of truth(SKILL.md 심링크)를 목표로 한다.

## 설치
실물 파일은 `~/dev/messages-cli/msg`. PATH에는 심링크 두 개로 노출:

```
~/.local/bin/msg      -> ~/dev/messages-cli/msg
~/.local/bin/messages -> ~/dev/messages-cli/msg
```

`~/.local/bin`은 이미 PATH에 있음. 권한: 터미널 앱에 **Full Disk Access** 필요
(System Settings > Privacy & Security > Full Disk Access). 없으면 친절한 안내 후 종료.

### 탭 자동완성 (zsh)
`msg read <TAB>`에서 연락처 이름·업체명을 자동완성. `~/.zshrc`에 한 줄(설치 시 자동 추가됨):
```
source ~/dev/messages-cli/completions/msg.zsh
```

### AI 에이전트 스킬 (SSOT)
하나의 `SKILL.md`(`.claude/skills/messages/SKILL.md`)를 Claude Code·Codex 양쪽에 심링크:
```
~/.claude/skills/messages -> ~/dev/messages-cli/.claude/skills/messages
~/.codex/skills/messages   -> ~/dev/messages-cli/.claude/skills/messages
```

## 사용
```
msg threads [--limit N] [--json]            # 최근 대화 스레드 목록 (기본 20)
msg read <identifier> [--limit N] [--media] [--open] [--json]  # 스레드 메시지 (첨부 경로 해석)
msg unread [--limit N] [--all] [--json]     # 안 읽은 메시지만 (Messages 메인 파란 점; --all=필터 폴더까지)
msg search <query> [--from ID] [--since D] [--until D] [-n N] [--json]   # 전체 본문 검색
msg send <identifier> <text…>               # 보내기 (미리보기+확인; --force/--dry-run/--sms/--imessage)
msg reply <identifier> <text…>              # send의 별칭
msg write <identifier>                       # $EDITOR로 작성해서 보내기
msg draft <identifier> <text…>              # Messages 앱 드래프트로 저장 (안 보냄)
msg watch <identifier> [--timeout 4h] [--interval 15s] [--json]  # 상대 답장이 오면 출력하고 종료
msg watch --any [--all] [--timeout …]       # 아무 대화방이나 새 수신이 오면 종료
msg complete [prefix]                        # 자동완성 후보 출력 (셸 completion용)
```
`<identifier>`: **연락처 이름**·전화번호(끝 8자리 느슨 매칭, `010…`/`+8210…` 무관)·이메일·
표시이름·`chat_identifier`·그룹 guid. 같은 사람은 **이름·번호·이메일 어느 것으로 쳐도** 같은 대화.

예 (이름·번호·이메일은 예시용 가짜 값):
```
msg threads -n 10
msg read 홍길동              # 연락처 이름으로
msg read 821012345678       # 같은 사람을 번호로 (동일 결과)
msg read 12345678            # 끝 8자리 suffix 매칭 (+821012345678)
msg read hong@example.com    # → 발신자가 연락처 이름으로 표시됨
```

출력(사람용):
```
[2026-06-24 18:46] 나: 내일 봐요
[2026-06-25 10:30] +821012345678 (SMS): [Web발신] …
```
`--json`: `{date, from, handle, contact, is_from_me, service, text, has_attachment}` 배열.
`from`=표시명(이름 or 핸들), `handle`=원본 번호/이메일, `contact`=연락처 이름(없으면 `""`).

보내기 (⚠️ 실제 전송):
```
msg send 홍길동 "내일 봬요"          # 미리보기 → y/N 확인 → 전송, 후 is_sent 확인
msg send 홍길동 "..." --dry-run      # 미리보기만(안 보냄)
msg send 홍길동 "..." --force        # 확인 생략하고 바로
msg send 821012345678 "..." --sms    # SMS로 강제 (기본은 메시지 앱이 방식 선택)
msg send +14155550100 "..." --allow-intl   # 국외 번호 허용 (기본은 차단)
```
같은 사람의 여러 핸들은 자동으로 하나 고르고(iMessage·최근 우선), 서로 다른 사람이 매칭되면
번호로 고르라고 되묻는다(오발송 방지). Automation 권한 필요(System Settings > Privacy &
Security > Automation > 터미널 → Messages).

**전송 방식(iMessage/RCS/SMS)**: `--sms`/`--imessage`가 없고 기존 1:1 대화가 있으면 그 대화창
(`chat id "any;-;<handle>"`)으로 보내고 방식은 **메시지 앱이 고른다**(미리보기 `서비스: 자동(메시지 앱 선택)`).
iMessage에서 안드로이드·RCS로 옮긴 상대에게 iMessage를 지정하면 오류 22 → SMS도 실패하던 문제 때문이다.
보낸 뒤 chat.db에 실제 기록된 service·오류·전달 여부를 보고하고, 오류면 실패(exit≠0)로 끝낸다 —
자동 재전송·SMS 폴백은 하지 않는다(중복 발송 방지). 실패한 말풍선은 지우고 아이폰에서 보낸다.
메시지 앱이 iMessage를 골라 보냈는데(is_sent=1) 30초(`_IMESSAGE_DELIVERY_WAIT`) 안에 전달(is_delivered=1)이 안 되면
`⚠️ iMessage 보냄, 전달 안 됨`으로 실패 처리한다(폰을 바꿔 등록만 남은 iMessage). RCS·SMS의 전달 미확인은 경고 없이 표시만 한다. `--no-verify`면 기다리지 않는다.
기존 대화가 없는 새 상대와 `--sms`/`--imessage` 강제는 예전처럼 서비스를 지정해 보낸다(새 상대 iMessage 실패 시 SMS 1회 폴백).
본인(`me` 또는 본인 번호)은 항상 iMessage로 보낸다(본인 대화창은 메시지 앱이 SMS를 골라 전달이 안 된다).

**국외 번호 차단**: 해석된 대상이 +82가 아닌 국가번호의 전화번호면(예: `+86…` 중국) 기본적으로
보내지 않고 오류로 멈춘다(아이폰 "문자로 응답"이 010 번호에 +86을 붙여 만든 스레드로 잘못 가는 사고 방지).
정말 국외 번호로 보내야 하면 `--allow-intl`(MCP `messages_send`는 `allow_international=true`,
원격 HTTP 경로도 같은 인자)을 붙인다 — 그래도 미리보기에 `⚠️ 국외 번호(+86 중국)` 경고가 뜬다.
`+8210…`(또는 `010…`)으로 지정했는데 정확히 같은 대화는 없고 끝자리만 같은 국외 번호 대화(`+86…`)만 있으면,
그쪽으로 보내지 않고 입력한 번호(+82)로 **새 대화**를 만든다. 미리보기에 `⚠️ 새 대화`와
`끝자리가 같은 +86… 대화는 무시함`이 표시된다. 이메일 대상·본인(`me`)·`draft`는 해당 없음.

## 설계 노트 (헤맨 지점 = 미래의 함정 방지)
- **읽기 전용 보장 + 최신 메시지**: live `chat.db`는 WAL 잠금/최신 누락이 있어
  `chat.db`+`-wal`+`-shm` 3개를 temp로 복사한 뒤 **`mode=ro`(immutable 아님)**로 열고,
  끝나면 temp 정리. 원본은 절대 안 건드림(복사만 함).
  ⚠️ **함정**: `immutable=1`을 쓰면 SQLite가 `-wal`을 무시해서, main 파일로 체크포인트되기
  전의 **최근 메시지(보통 가장 최신 몇 건)가 통째로 안 보인다.** 실제로 이것 때문에
  threads/read/unread가 최신 메시지를 놓치는 버그가 있었다. WAL을 읽으려면 immutable을 빼야 함.
  (복사본은 우리만 읽으므로 `mode=ro`로 충분히 안전하고 WAL까지 본다.)
- **본문은 99.9%가 `attributedBody`**: 이 Mac 기준 `message.text`는 0.1%만 채워져 있고
  나머지는 NSAttributedString typedstream 바이너리. 의존성 없이 `NSString` 런의
  `\x84\x01+`(UTF-8 타입태그) 뒤 길이 프리픽스(0x81=int16LE, 0x82=int32LE, 0x83=int64LE,
  signed)를 읽어 **바이트를 먼저 자르고 UTF-8 디코드**(decode-먼저는 한글/이모지 깨짐).
  전체 24.3만 행 감사 결과 96.7% 본문 추출, 나머지는 첨부/리액션/개행 등 원래 빈 메시지.
  → pytypedstream 같은 라이브러리 불필요. (필요해지면 그때 도입.)
- **날짜**: Apple Cocoa epoch 나노초. `unix = date/1e9 + 978307200`. 단 아주 오래된 행(2010년대)은
  초 단위일 수 있어 자릿수(`>1e11`)로 가드. 표시는 localtime. (2010년 SMS까지 정확히 디코드 확인.)
- **전화번호 매칭**: 숫자만 추출해 끝 8자리 suffix 매칭(국가코드 무관). iMessage+SMS가
  서로 다른 chat으로 나뉘어도 같은 사람이면 합쳐서 읽음.
- **연락처 이름(AddressBook)**: `~/Library/Application Support/AddressBook/**/*.abcddb`를
  읽기 전용으로 읽어 핸들↔이름 매핑. 표시명은 macOS 방식(한국어=성+이름)으로 조합
  (`ZNAME`이 비어 있어 `ZFIRSTNAME`/`ZLASTNAME`/닉네임/조직으로 직접 조합). 전화는 끝 8자리,
  이메일은 소문자 매칭. 이름으로 검색하면 그 연락처의 모든 핸들을 가진 대화를 찾음.
  AddressBook 못 읽으면 조용히 원본 핸들로 fallback. 소스 DB가 여러 개(iCloud/Google 등)면 병합.
- **탭 자동완성**: `msg complete`가 연락처 이름+채팅 표시이름을 부분일치로 출력(라이브 DB를
  복사 없이 ro로 열어 빠름, ~0.08s). `completions/msg.zsh`가 `compadd -U`로 노출.
  조합 중(미확정) 한글은 빈 단어로 와서 전체를 쏟으므로 **빈 입력 가드**로 막음(밑줄 사라진 뒤 Tab).
- **`unread` = Messages 메인 파란 점**: `is_from_me=0 AND is_read=0 AND
  date > chat.last_read_message_timestamp AND chat.is_filtered = 0`.
  - `is_read`만 보면 옛 행에 stale하게 0이 남아 과다 포착(2019년 메시지 섞임),
    `last_read_message_timestamp`만 보면 한 번도 안 연 대화가 과다 포착 → **둘을 AND**.
  - `chat.is_filtered`: **0=메인 받은편지함**, **1=알 수 없는 발신자**, **2=필터됨(프로모션 등)**.
    1·2는 앱 메인 목록에 뱃지가 안 뜨므로 기본 숨김(footer로 건수 안내), `--all`로 포함.
    → 스팸/택배/광고가 unread를 더럽히던 문제를 **chat.db 쓰기 없이**(읽기 전용 유지) 해결.
- **출력 줄바꿈**: 메시지 본문의 `\r`(CR)을 LF로 접음 — 안 그러면 터미널에서 커서가 줄 앞으로
  돌아가 글자가 겹쳐 깨진다(특히 `[Web발신]` CRLF 문자).
- **발신자/서비스**: `is_from_me`→"나", 아니면 `handle.id`. `service`가 iMessage가 아니면
  `(SMS)`/`(RCS)` 라벨. 그룹은 `chat_handle_join`→`handle.id`로 참여자 매핑.
- **첨부**: `cache_has_attachments` 또는 본문에 U+FFFC가 있으면 첨부로 본다. `read`는
  `attachment`/`message_attachment_join`을 조인해 **실제 파일 경로**(`~/Library/Messages/Attachments/...`,
  expanduser)·원본명·mime·크기를 해석. 디스크에 없으면(미다운로드) `(파일 없음)` 표시.
  `--media`(첨부만)·`--open`(macOS `open`으로 열기). JSON엔 `attachments[]`.
- **검색(`search`)**: 본문 99.9%가 attributedBody(바이너리)라 SQL로 직접 못 본다. 트릭 —
  텍스트는 blob 안에 **UTF-8 바이트 그대로** 들어 있으므로 `instr(attributedBody, <질의 bytes>)`로
  1차 필터(전 행 디코드 없이)한 뒤, 후보만 디코드해 `질의 in 본문`으로 확정(attribute 이름 등
  오탐 제거). 24만 행에서 ~0.5s. `--from/--since/--until`로 좁힘.
- **보내기**: `osascript`로 Messages.app 구동 — 기존 대화는 `send "<text>" to chat id "<guid>"`(방식 자동),
  새 상대·강제 지정은 `send "<text>" to buddy "<handle>" of <service>`.
  핸들·본문은 argv로 넘겨 이스케이프 문제 회피. 서비스는 런타임에 `service type`으로 탐색.
  전송은 chat.db에 직접 안 쓰고, 전송 후 `is_sent`/`error`를 다시 읽어 결과 확인.
  자기 번호로 SMS는 단말 특성상 `is_sent=0`(Not Delivered) — 타 번호는 정상.
- **드래프트(`draft`)**: Messages 앱의 `~/Library/Messages/Drafts/<handle>/composition.plist`에
  직접 쓴다. `text` 키는 **NSKeyedArchiver로 아카이브된 NSMutableAttributedString**(평문) —
  `plistlib`로 순수 파이썬 생성(pyobjc 불필요). 기존 드래프트는 `.msgbak`으로 백업 후 덮어쓰고,
  쓴 뒤 round-trip 검증. 앱이 캐시해서 재시작 전엔 안 보일 수 있음.

## 답장 기다리기 (`watch`)
에이전트가 상대 회신을 기다릴 때 쓰는 **읽기 전용** 감시 명령(mail-skill `mailskill watch`와 같은 종료 코드 규약).
- 시작 시점 chat.db의 최대 ROWID를 기준으로, 그 뒤에 **상대가 보낸(`is_from_me=0`)** 메시지가 생기면 발신자·시각·본문을 찍고 끝난다. 기존 안 읽은 메시지는 "새 메시지"로 치지 않는다.
- 종료 코드: **0 도착 · 1 대상 해석 실패(없음·여러 명·그룹·옵션 오류) · 2 시간 초과** · 130 Ctrl-C.
- 대상 해석은 `send`와 같은 로직(`resolve_send_target`). 여러 명이면 대화형 선택 없이 exit 1 — 번호/이메일로 정확히 지정.
- 매칭: 해석된 handle + 연락처상 같은 사람의 다른 handle(번호·이메일). `+82…`처럼 국가코드가 붙은 번호는 **숫자 완전 일치**만 인정(끝자리가 같은 `+86…` 혼동 방지, #5).
- `--any`는 필터됨/알 수 없는 발신자 폴더(스팸)를 기본 제외, `--all`로 포함. `--from-them-only`는 기본 동작과 같아 명시용.
- chat.db가 바뀌었을 때(`chat.db`/`-wal`의 mtime·크기)만 temp 복사를 다시 떠서 읽는다. 에이전트에서는 백그라운드로 띄우고 종료를 기다리면 된다.
```
msg watch 홍길동 --timeout 2h          # 도착하면 exit 0
msg watch +821012345678 --json --interval 30s
```

## 테스트
stdlib `unittest`만 사용(의존성 0). **합성 chat.db 픽스처**(temp/메모리)라 실제 메시지 데이터는 안 건드림.
```
python3 tests/test_msg.py            # 또는: python3 -m unittest discover -s tests
```
43개 테스트: attributedBody 디코더(한글/이모지/길이 0x81/마커없음), 날짜(ns·초 epoch·end-of-day),
이름 조합(CJK 성+이름/라틴/닉/조직), unread 뱃지(is_read·last_read·is_filtered·`--all`), 검색(blob/필터),
첨부 경로 해석, 전송 대상 해석(동일인 collapse·신규·--sms), watch(도착·시간초과·해석실패·스팸 폴더·+86 혼동).

## 검증 메모
- `attributedBody` 디코더: 알고 있는 최근 메시지로 정답 대조(한글/이모지/멀티라인 포함).
- 한글·이모지·긴 메시지·멀티라인 정상. 전체 DB 디코드 실패율 사실상 0(빈 메시지 제외).
- 보내기: iMessage·SMS 실수신자 대상 `is_sent=1` 확인. `msg send` 미리보기+확인·`--dry-run` 동작.

## MCP 서버 (다른 에이전트에서 쓰기)
`mcp_server.py`는 `msg` CLI를 얇게 감싼 **stdio MCP 서버**(stdlib-only, 의존성 0). Claude Code·Codex·
Gemini CLI·Claude Desktop·Cursor 등 MCP stdio 클라이언트 어디서든 붙는다. 노출 툴:
`messages_threads` · `messages_read` · `messages_unread` · `messages_search` · `messages_send` · `messages_draft`.
- **send 게이트**: `messages_send`는 `confirm=true`일 때만 실제 전송. 그 외엔 `--dry-run` 미리보기만
  돌려준다(CLI 자체도 TTY 없으면 `--force` 없이는 안 보냄 — 이중 안전).
  국외 번호(+82 외)는 `allow_international=true`일 때만 보낸다(→ `--allow-intl`).
- 등록:
  ```
  claude mcp add -s user messages -- python3 /path/to/messages-cli/mcp_server.py   # Claude Code
  # Codex: ~/.codex/config.toml 에 [mcp_servers.messages] command="python3" args=["…/mcp_server.py"]
  ```
- 로컬 데이터(각자 맥의 chat.db)라 서버는 그 맥에서 돌아야 한다.

### 원격/폰 표면 (HTTP + Bearer)
`http_server.py` — 같은 CLI 코어 위의 **MCP Streamable-HTTP + Bearer** 서버(stdlib-only). 폰의
ChatGPT/Claude 앱을 커스텀 커넥터로 붙여 내 맥 Messages를 원격 사용. 127.0.0.1 바인드 + cloudflared
TLS 터널(`msg.namun.net`)로 노출.
- **read는 Bearer로 바로**, **send는 폰 승인 게이트**: `confirm=true` → 대상 해석·미리보기 →
  ntfy 푸시(Approve/Deny 버튼) → 폰에서 Approve 탭 → `/approve`(HMAC 서명·1회용·TTL) → 실제 전송.
  프롬프트 인젝션으로 모델이 낚여도 **내 손가락 탭 없이는 안 나감**.
- 세팅·시크릿·터널·커넥터 등록·위협 모델은 **`SETUP-REMOTE.md`**. 시크릿은 repo 밖(`~/.config/msg/http.env`).

## 범위 밖 (다음)
그룹/첨부 전송, 그룹 대화방 watch·MCP `messages_watch`, `msg export`, 패키징·CI.
(읽기·연락처·검색·첨부 경로·탭완성·iMessage/SMS 1:1 보내기·write·draft·테스트는 구현됨. 계획은 `ROADMAP.md`.)
