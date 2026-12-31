#!/usr/bin/env python3
"""msg — read macOS Messages (메시지) conversations, read-only.

Subcommands:
  msg threads [--limit N] [--json]            최근 대화 스레드 목록
  msg read <identifier> [--limit N] [--json]  특정 스레드의 메시지
  msg watch <identifier>|--any [--timeout 4h] 새 수신 메시지가 오면 출력하고 종료

Reads macOS Messages chat.db (Library/Messages/chat.db under home).
Requires Full Disk Access for the terminal.
The live DB (+ -wal/-shm sidecars) is copied to a temp dir and opened
read-only/immutable; the originals are never touched.
"""
import argparse
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from datetime import datetime

COCOA_EPOCH = 978307200  # seconds between 1970-01-01 and 2001-01-01 UTC
DB_PATH = os.path.join(os.path.expanduser("~"), "Library", "Messages", "chat.db")

# "Send to myself" — resolves to the machine OWNER's own handle, read from
# per-user config (NEVER hardcoded), so on each person's Mac these words map to
# that person. Sources, in order: env MSG_SELF, then a `self=` line in
# ~/.config/msg/config. Self-sends must go over iMessage (the device can't SMS
# its own number → is_sent=0), so a matched self target is forced to iMessage.
SELF_KEYWORDS = {
    "me", "self", "myself", "나", "내", "본인",
    "나에게", "나한테", "내게", "내번호", "내 번호", "제번호", "제 번호",
}
SELF_CONFIG = os.path.expanduser("~/.config/msg/config")


def self_handle():
    """Owner's own handle from per-user config, or None if unset."""
    v = (os.environ.get("MSG_SELF") or "").strip()
    if v:
        return v
    try:
        with open(SELF_CONFIG, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line.startswith("self=") or line.startswith("self ="):
                    return line.split("=", 1)[1].strip()
    except OSError:
        pass
    return None


def is_self_identifier(identifier):
    """'me'/'나' keywords, or the configured self number typed out. The latter
    matters for chat-routed sends: Messages.app picks SMS for the self chat,
    which never delivers (error 4) — self must stay on the iMessage path."""
    q = (identifier or "").strip()
    if q.lower() in SELF_KEYWORDS:
        return True
    me = self_handle()
    if me and "@" not in q and len(digits(q)) >= 9 and "@" not in me:
        return _canon_phone(q) == _canon_phone(me)
    return False

# Make stdout UTF-8 regardless of locale so Korean never mojibakes.
try:
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
except Exception:
    pass


# --------------------------------------------------------------------------
# DB access (read-only, on a temp copy of chat.db + sidecars)
# --------------------------------------------------------------------------
def open_db():
    """Copy chat.db (+ -wal/-shm) to a temp dir and open it read-only.

    Returns (connection, tempdir). Caller cleans up tempdir.
    Exits with a friendly message on permission / missing-file errors.
    """
    if not os.path.exists(DB_PATH):
        _die(
            f"chat.db를 찾을 수 없습니다: {DB_PATH}\n"
            "이 Mac에서 메시지 앱을 한 번이라도 실행한 적이 있는지 확인하세요."
        )
    tmp = tempfile.mkdtemp(prefix="msg-")
    try:
        for suffix in ("", "-wal", "-shm"):
            src = DB_PATH + suffix
            if os.path.exists(src):
                shutil.copy2(src, os.path.join(tmp, "chat.db" + suffix))
    except PermissionError:
        shutil.rmtree(tmp, ignore_errors=True)
        _die_no_access()
    copy = os.path.join(tmp, "chat.db")
    try:
        # IMPORTANT: open read-only but NOT immutable. immutable=1 makes SQLite
        # ignore the -wal sidecar, so the newest messages (which often live only
        # in the WAL until macOS checkpoints them into the main file) would be
        # invisible. We copied all 3 files, so mode=ro reads the WAL and sees
        # the latest. The user's real DB is never opened — only file-copied.
        con = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
    except sqlite3.OperationalError as e:
        shutil.rmtree(tmp, ignore_errors=True)
        _die(f"chat.db를 열지 못했습니다: {e}")
    con.row_factory = sqlite3.Row
    return con, tmp


def _die_no_access():
    _die(
        "chat.db를 읽을 권한이 없습니다 (Full Disk Access 필요).\n"
        "System Settings > Privacy & Security > Full Disk Access 에서\n"
        "이 명령을 실행하는 터미널 앱(예: Ghostty, Terminal, iTerm)을 추가/활성화한 뒤\n"
        "그 앱을 완전히 종료했다가 다시 실행하세요."
    )


def _die(msg, code=1):
    print(msg, file=sys.stderr)
    sys.exit(code)


# --------------------------------------------------------------------------
# Field decoding
# --------------------------------------------------------------------------
def cocoa_to_local(date):
    """Apple Cocoa timestamp -> local datetime. Handles ns and (legacy) s."""
    if not date:
        return None
    # Modern rows are nanoseconds (~8e17); very old rows can be seconds.
    unix = (date / 1e9 if abs(date) > 1e11 else float(date)) + COCOA_EPOCH
    try:
        return datetime.fromtimestamp(unix)
    except (OverflowError, OSError, ValueError):
        return None


def fmt_dt(dt):
    return dt.strftime("%Y-%m-%d %H:%M") if dt else "????-??-?? ??:??"


def parse_user_date(s, end=False):
    """'YYYY-MM-DD' or 'YYYY-MM-DD HH:MM' -> Cocoa ns. None on failure.

    With end=True a date-only value snaps to the end of that day (inclusive).
    """
    s = (s or "").strip()
    for fmt in ("%Y-%m-%d %H:%M", "%Y-%m-%d", "%Y/%m/%d"):
        try:
            dt = datetime.strptime(s, fmt)
        except ValueError:
            continue
        unix = dt.timestamp()
        if end and ":" not in s:
            unix += 86400 - 1  # include the whole day
        return int((unix - COCOA_EPOCH) * 1_000_000_000)
    return None


def decode_attributed_body(blob):
    """Extract the message string from an NSAttributedString typedstream blob.

    Dependency-free: locate the NSString UTF-8 run (type tag '+', 0x2B),
    read its length prefix, then slice BYTES before decoding so multibyte
    (Korean/emoji) text is never split. Returns None if not found.
    """
    if not blob:
        return None
    i = blob.find(b"NSString")
    if i == -1:
        return None
    # The string run starts at the data marker + UTF-8 tag: b'\x84\x01+'.
    j = blob.find(b"\x84\x01+", i)
    if j == -1:
        return None
    p = j + 3  # now at the length prefix
    if p >= len(blob):
        return None
    b0 = blob[p]
    if b0 == 0x81:
        length = int.from_bytes(blob[p + 1:p + 3], "little", signed=True)
        p += 3
    elif b0 == 0x82:
        length = int.from_bytes(blob[p + 1:p + 5], "little", signed=True)
        p += 5
    elif b0 == 0x83:
        length = int.from_bytes(blob[p + 1:p + 9], "little", signed=True)
        p += 9
    elif b0 < 0x80:
        length = b0
        p += 1
    else:
        return None
    if length < 0 or p + length > len(blob):
        return None
    return blob[p:p + length].decode("utf-8", "replace")


def decode_message(text, attributed_body):
    """Return (clean_text, has_inline_attachment).

    Prefer plain text; fall back to attributedBody. Strips placeholder chars.
    U+FFFC (object replacement) means an attachment is inlined even when the
    cache_has_attachments flag is 0, so report it separately.
    """
    s = text if text else decode_attributed_body(attributed_body)
    if not s:
        return "", False
    had_attachment = "￼" in s
    # U+FFFC object-replacement (attachments), U+FFFE/FEFF noise -> drop.
    s = s.replace("￼", "").replace("￾", "").replace("﻿", "")
    # Normalize line breaks: bare \r returns the cursor to column 0 and
    # overwrites the line in a terminal (garbled output). Fold CRLF/CR -> LF.
    s = s.replace("\r\n", "\n").replace("\r", "\n")
    return s.strip(), had_attachment


def message_text(text, attributed_body):
    """Convenience: just the clean text (used by snippets/audits)."""
    return decode_message(text, attributed_body)[0]


def digits(s):
    return re.sub(r"\D", "", s or "")


def _canon_phone(h):
    """Digits of a phone handle in international form: a domestic Korean number
    (010…, no '+') becomes 8210…, so `+821011112222` and `01011112222` compare
    equal. Used only for exact-match checks."""
    h = (h or "").strip()
    d = digits(h)
    if not h.startswith("+") and d.startswith("0") and not d.startswith("00"):
        return "82" + d[1:]
    return d


# Country names for the international-number guard. Longest prefix wins, so
# 852 (홍콩) beats 85x and 1 (북미) only catches what nothing longer does.
_COUNTRY_NAMES = {
    "1": "미국/캐나다", "7": "러시아/카자흐스탄", "33": "프랑스", "34": "스페인",
    "39": "이탈리아", "44": "영국", "49": "독일", "60": "말레이시아",
    "61": "호주", "62": "인도네시아", "63": "필리핀", "64": "뉴질랜드",
    "65": "싱가포르", "66": "태국", "81": "일본", "84": "베트남", "86": "중국",
    "91": "인도", "850": "북한", "852": "홍콩", "853": "마카오", "855": "캄보디아",
    "856": "라오스", "880": "방글라데시", "886": "대만", "971": "아랍에미리트",
    "976": "몽골", "977": "네팔", "998": "우즈베키스탄",
}


def intl_country(handle):
    """For a phone handle with a non-Korean country code, return
    (country_code, country_name); otherwise None. Email handles and domestic
    numbers (010…, or +82…) are never international."""
    h = (handle or "").strip()
    if not h or "@" in h:
        return None
    if h.startswith("+"):
        d = digits(h)
    elif h.startswith("00"):
        d = digits(h)[2:]          # 00 international prefix
    else:
        return None                # domestic form → sent as +82
    if len(d) < 7 or d.startswith("82"):
        return None
    for n in (3, 2, 1):
        if d[:n] in _COUNTRY_NAMES:
            return d[:n], _COUNTRY_NAMES[d[:n]]
    return d[:3] if len(d) > 3 else d, "국외"


def _has_cjk(s):
    return any(
        "぀" <= ch <= "鿿" or "가" <= ch <= "힣"
        or "豈" <= ch <= "﫿"
        for ch in s
    )


def compose_name(first, last, nick, org):
    """Build a display name the way macOS shows it (CJK = last+first)."""
    first = (first or "").strip()
    last = (last or "").strip()
    if first or last:
        if _has_cjk(first + last):
            return (last + first) if (last and first) else (last or first)
        return (first + " " + last).strip()
    for alt in (nick, org):
        if alt and alt.strip():
            return alt.strip()
    return None


# --------------------------------------------------------------------------
# Contacts (macOS AddressBook) — resolve handle <-> name, read-only
# --------------------------------------------------------------------------
import glob  # noqa: E402  (kept local to the contacts feature)

ADDRESSBOOK_DIR = os.path.join(
    os.path.expanduser("~"), "Library", "Application Support", "AddressBook"
)
ADDRESSBOOK_GLOB = os.path.join(ADDRESSBOOK_DIR, "**", "AddressBook-v22.abcddb")


class Contacts:
    """Loads AddressBook DBs and maps phone/email handles to display names.

    Phone matching uses the last 8 digits (country-code agnostic), so
    +8210-1234-5678 and 010-1234-5678 resolve to the same person.
    Degrades gracefully (empty) if AddressBook is unreadable.
    """

    def __init__(self):
        self.by_email = {}        # lower email -> name
        self.by_phone8 = {}       # last-8 digits -> name
        self.name_handles = []    # [(name, {emails}, {phone8})] for search
        self._load()

    def _load(self):
        seen = set()
        paths = [p for p in glob.glob(ADDRESSBOOK_GLOB, recursive=True)
                 if os.path.exists(p)]
        # main DB (no Sources/) too
        main = os.path.join(ADDRESSBOOK_DIR, "AddressBook-v22.abcddb")
        if main not in paths and os.path.exists(main):
            paths.append(main)
        for db in paths:
            try:
                con = sqlite3.connect(f"file:{db}?mode=ro&immutable=1", uri=True)
            except sqlite3.Error:
                # Includes DatabaseError "authorization denied" that macOS TCC
                # raises when a background daemon lacks Contacts access. The
                # Messages read still works, just without contact-name mapping.
                continue
            try:
                self._load_one(con, seen)
            except sqlite3.Error:
                pass
            finally:
                con.close()

    def _load_one(self, con, seen):
        names = {}  # Z_PK -> composed name
        for pk, fn, ln, nick, org in con.execute(
            "SELECT Z_PK, ZFIRSTNAME, ZLASTNAME, ZNICKNAME, ZORGANIZATION "
            "FROM ZABCDRECORD"
        ):
            nm = compose_name(fn, ln, nick, org)
            if nm:
                names[pk] = nm
        rec_emails = {}
        rec_phones = {}
        for addr, owner in con.execute(
            "SELECT ZADDRESS, ZOWNER FROM ZABCDEMAILADDRESS WHERE ZADDRESS IS NOT NULL"
        ):
            nm = names.get(owner)
            if not nm:
                continue
            e = addr.strip().lower()
            self.by_email.setdefault(e, nm)
            rec_emails.setdefault(owner, set()).add(e)
        for num, owner in con.execute(
            "SELECT ZFULLNUMBER, ZOWNER FROM ZABCDPHONENUMBER WHERE ZFULLNUMBER IS NOT NULL"
        ):
            nm = names.get(owner)
            if not nm:
                continue
            d = digits(num)
            if not d:
                continue
            key = d[-8:]
            self.by_phone8.setdefault(key, nm)
            rec_phones.setdefault(owner, set()).add(key)
        # build per-record search rows (dedupe identical name+handles)
        for pk, nm in names.items():
            em = rec_emails.get(pk, set())
            ph = rec_phones.get(pk, set())
            if not em and not ph:
                continue
            sig = (nm, frozenset(em), frozenset(ph))
            if sig in seen:
                continue
            seen.add(sig)
            self.name_handles.append((nm, em, ph))

    def name_for(self, handle):
        """Resolve a chat.db handle id to a contact name, or None."""
        if not handle:
            return None
        if "@" in handle:
            return self.by_email.get(handle.strip().lower())
        d = digits(handle)
        if len(d) >= 8:
            return self.by_phone8.get(d[-8:])
        return self.by_phone8.get(d) if d else None

    def display(self, handle):
        """Contact name if known, else the raw handle."""
        return self.name_for(handle) or handle

    def search_handles(self, query):
        """Names containing query -> (emails set, phone8 set) to match chats."""
        ql = query.strip().lower()
        emails, phones8 = set(), set()
        for nm, em, ph in self.name_handles:
            if ql in nm.lower():
                emails |= em
                phones8 |= ph
        return emails, phones8


# --------------------------------------------------------------------------
# threads
# --------------------------------------------------------------------------
def cmd_threads(con, args, contacts):
    rows = con.execute(
        """
        SELECT c.ROWID            AS chat_id,
               c.chat_identifier  AS chat_identifier,
               c.display_name     AS display_name,
               c.service_name     AS service_name,
               m.date             AS date,
               m.text             AS text,
               m.attributedBody   AS ab,
               m.is_from_me       AS is_from_me,
               m.cache_has_attachments AS has_att
        FROM chat c
        JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        JOIN message m            ON m.ROWID = cmj.message_id
        JOIN (
            SELECT cmj2.chat_id AS cid, MAX(m2.date) AS md
            FROM chat_message_join cmj2
            JOIN message m2 ON m2.ROWID = cmj2.message_id
            GROUP BY cmj2.chat_id
        ) last ON last.cid = c.ROWID AND last.md = m.date
        GROUP BY c.ROWID
        ORDER BY m.date DESC
        LIMIT ?
        """,
        (args.limit,),
    ).fetchall()

    # participants per shown chat
    part = {}
    for r in rows:
        ph = con.execute(
            """SELECT h.id FROM chat_handle_join chj
               JOIN handle h ON h.ROWID = chj.handle_id
               WHERE chj.chat_id = ?""",
            (r["chat_id"],),
        ).fetchall()
        part[r["chat_id"]] = [p["id"] for p in ph]

    out = []
    for r in rows:
        participants = part[r["chat_id"]]
        name = r["display_name"] or _thread_label(
            r["chat_identifier"], participants, contacts)
        snippet, inline_att = decode_message(r["text"], r["ab"])
        if not snippet and (r["has_att"] or inline_att):
            snippet = "[첨부]"
        out.append({
            "name": name,
            "chat_identifier": r["chat_identifier"],
            "display_name": r["display_name"] or "",
            "participants": participants,
            "participant_names": [contacts.display(p) for p in participants],
            "service": r["service_name"] or "",
            "is_group": len(participants) > 1,
            "last_date": fmt_dt(cocoa_to_local(r["date"])),
            "from": "나" if r["is_from_me"] else _sender_short(participants, contacts),
            "snippet": snippet,
            "_name": name,
        })

    if args.json:
        for o in out:
            o.pop("_name", None)
        print(json.dumps(out, ensure_ascii=False, indent=2))
        return

    for o in out:
        tag = ""
        if o["service"] and o["service"] != "iMessage":
            tag = f" ({o['service']})"
        grp = " 〈그룹〉" if o["is_group"] else ""
        head = f"[{o['last_date']}] {o['_name']}{grp}{tag}"
        snip = o["snippet"].replace("\n", " ⏎ ")
        if len(snip) > 70:
            snip = snip[:70] + "…"
        who = o["from"]
        print(head)
        print(f"    └ {who}: {snip}" if snip else f"    └ {who}:")


def _thread_label(chat_identifier, participants, contacts):
    disp = [contacts.display(p) for p in participants]
    if len(disp) == 1:
        return disp[0]
    if len(disp) > 1:
        return ", ".join(disp[:3]) + (" 외" if len(disp) > 3 else "")
    return contacts.display(chat_identifier) if chat_identifier else "(알 수 없음)"


def _sender_short(participants, contacts):
    if len(participants) == 1:
        return contacts.display(participants[0])
    return "상대"


# --------------------------------------------------------------------------
# read
# --------------------------------------------------------------------------
def find_chats(con, identifier, contacts):
    """Return list of chat ROWIDs matching identifier (loose).

    Matches by: exact guid/chat_identifier, phone last-8 suffix, substring on
    chat_identifier/display_name/handle, AND contact name (via AddressBook) —
    so `msg read 홍길동` and `msg read 821012345678` both resolve.
    """
    chats = con.execute(
        """SELECT c.ROWID AS chat_id, c.chat_identifier, c.display_name, c.guid
           FROM chat c"""
    ).fetchall()
    # participants per chat
    parts = {}
    for cid, hid in con.execute(
        """SELECT chj.chat_id, h.id FROM chat_handle_join chj
           JOIN handle h ON h.ROWID = chj.handle_id"""
    ):
        parts.setdefault(cid, []).append(hid)

    q = identifier.strip()
    qd = digits(q)
    ql = q.lower()
    # handles belonging to contacts whose NAME matches the query
    name_emails, name_phones8 = contacts.search_handles(q)

    matches = []
    for c in chats:
        cid = c["chat_id"]
        ci = c["chat_identifier"] or ""
        dn = c["display_name"] or ""
        guid = c["guid"] or ""
        plist = parts.get(cid, [])

        # exact guid / chat_identifier
        if q == guid or q == ci:
            matches.append(cid)
            continue
        # phone suffix match (last 8 digits). ONLY against phone-like handles:
        # an email (lsyong7@…) would contribute a stray digit ("7") and, via the
        # reverse endswith, falsely match any number ending in 7. Restrict to
        # non-"@" handles and require >=7 digits so short fragments can't match.
        if qd and len(qd) >= 7:
            suf = qd[-8:]
            phones = ([ci] if ci and "@" not in ci else []) \
                + [p for p in plist if "@" not in p]
            hay = [digits(p) for p in phones]
            if any(h and len(h) >= 7 and (h.endswith(suf) or suf.endswith(h[-8:]))
                   for h in hay):
                matches.append(cid)
                continue
        # contact-name match: any participant handle belongs to that contact
        if name_emails or name_phones8:
            hay_e = [p.lower() for p in plist if "@" in p] + [ci.lower()]
            hay_p = [digits(p)[-8:] for p in plist if digits(p)] + ([digits(ci)[-8:]] if digits(ci) else [])
            if any(e in name_emails for e in hay_e) or any(p in name_phones8 for p in hay_p):
                matches.append(cid)
                continue
        # substring match on names / handles (email, display name)
        if ql and (ql in ci.lower() or ql in dn.lower()
                   or any(ql in p.lower() for p in plist)
                   or any(ql in contacts.display(p).lower() for p in plist)):
            matches.append(cid)
            continue
    return matches, parts


def _human_size(n):
    if not n:
        return ""
    n = float(n)
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return (f"{int(n)} {unit}" if unit == "B" else f"{n:.0f} {unit}")
        n /= 1024.0


def attachments_for(con, rowids):
    """message ROWID -> [ {path, name, mime, uti, bytes, exists} ]."""
    if not rowids:
        return {}
    ph = ",".join("?" * len(rowids))
    res = {}
    for mid, fn, tn, mime, uti, tb in con.execute(
        f"""SELECT maj.message_id, a.filename, a.transfer_name, a.mime_type,
                   a.uti, a.total_bytes
            FROM message_attachment_join maj
            JOIN attachment a ON a.ROWID = maj.attachment_id
            WHERE maj.message_id IN ({ph})""", rowids):
        path = os.path.expanduser(fn) if fn else None
        res.setdefault(mid, []).append({
            "path": path,
            "name": tn or (os.path.basename(path) if path else None),
            "mime": mime, "uti": uti, "bytes": tb,
            "exists": bool(path and os.path.exists(path)),
        })
    return res


def cmd_read(con, args, contacts):
    chat_ids, parts = find_chats(con, args.identifier, contacts)
    if not chat_ids:
        _die(f"'{args.identifier}'에 해당하는 대화를 찾지 못했습니다. "
             f"`msg threads`로 식별자를 확인하세요.")

    placeholders = ",".join("?" * len(chat_ids))
    media_clause = "AND m.cache_has_attachments = 1" if args.media else ""
    rows = con.execute(
        f"""
        SELECT m.ROWID AS rid, m.date AS date, m.is_from_me AS is_from_me,
               m.text AS text, m.attributedBody AS ab,
               m.cache_has_attachments AS has_att,
               m.service AS service, h.id AS handle
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE cmj.chat_id IN ({placeholders}) {media_clause}
        ORDER BY m.date DESC
        LIMIT ?
        """,
        (*chat_ids, args.limit),
    ).fetchall()
    rows = list(reversed(rows))  # chronological

    atts = attachments_for(con, [r["rid"] for r in rows if r["has_att"]])

    out = []
    for r in rows:
        txt, inline_att = decode_message(r["text"], r["ab"])
        handle = r["handle"] or ""
        out.append({
            "date": fmt_dt(cocoa_to_local(r["date"])),
            "from": "나" if r["is_from_me"] else (contacts.display(handle) or "상대"),
            "handle": "" if r["is_from_me"] else handle,
            "contact": "" if r["is_from_me"] else (contacts.name_for(handle) or ""),
            "is_from_me": bool(r["is_from_me"]),
            "service": r["service"] or "",
            "text": txt,
            "has_attachment": bool(r["has_att"]) or inline_att,
            "attachments": atts.get(r["rid"], []),
        })

    if args.open:
        paths = [a["path"] for o in out for a in o["attachments"] if a["exists"]]
        if not paths:
            print("열 수 있는 첨부 파일이 없습니다 (다운로드 안 됐거나 없음).")
        else:
            subprocess.run(["open", *paths])
            print(f"첨부 {len(paths)}개를 열었습니다.")
        return

    if args.json:
        print(json.dumps(out, ensure_ascii=False, indent=2))
        return

    for o in out:
        tag = ""
        if o["service"] and o["service"] != "iMessage":
            tag = f" ({o['service']})"
        body = o["text"]
        if o["has_attachment"] and not o["attachments"]:
            body = ("[첨부] " + body).strip()
        print(f"[{o['date']}] {o['from']}{tag}: {body}")
        for a in o["attachments"]:
            meta = ", ".join(x for x in (a["mime"], _human_size(a["bytes"])) if x)
            tail = "" if a["exists"] else "  (파일 없음/미다운로드)"
            print(f"        ↳ 첨부 {a['name']}" + (f" ({meta})" if meta else "")
                  + (f"\n          {a['path']}{tail}" if a["path"] else ""))


# --------------------------------------------------------------------------
# unread (incoming messages not yet read, grouped by thread)
# --------------------------------------------------------------------------
def cmd_unread(con, args, contacts):
    # Match the Messages.app blue-dot badge: an incoming message that is both
    # flagged unread AND newer than the chat's last-read timestamp. is_read
    # alone is stale on old rows; the timestamp guard fixes that.
    # By default restrict to chat.is_filtered = 0 (the MAIN inbox). Filtered
    # folders — 1 = Unknown Senders, 2 = promotions/transactions — don't show a
    # badge in the main conversation list, so we hide them unless --all.
    filter_clause = "" if args.all else "AND c.is_filtered = 0"
    rows = con.execute(
        f"""
        SELECT m.date AS date, m.text AS text, m.attributedBody AS ab,
               m.cache_has_attachments AS has_att, m.service AS service,
               h.id AS handle, c.ROWID AS chat_id,
               c.chat_identifier AS ci, c.display_name AS dn
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE m.is_from_me = 0 AND m.is_read = 0
          AND m.date > c.last_read_message_timestamp
          {filter_clause}
        ORDER BY m.date DESC
        LIMIT ?
        """,
        (args.limit,),
    ).fetchall()

    # count what's hidden in filtered folders, to show a hint
    hidden = 0
    if not args.all:
        hidden = con.execute(
            """SELECT COUNT(*) FROM message m
               JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
               JOIN chat c ON c.ROWID = cmj.chat_id
               WHERE m.is_from_me = 0 AND m.is_read = 0
                 AND m.date > c.last_read_message_timestamp
                 AND c.is_filtered != 0"""
        ).fetchone()[0]

    # group by thread, newest thread first, chronological within thread
    groups = {}
    order = []
    for r in rows:
        if r["chat_id"] not in groups:
            groups[r["chat_id"]] = []
            order.append(r["chat_id"])
        groups[r["chat_id"]].append(r)

    flat = []
    for cid in order:
        msgs = list(reversed(groups[cid]))  # chronological
        first = msgs[0]
        label = first["dn"] or contacts.display(first["handle"] or first["ci"] or "")
        for r in msgs:
            txt, inline_att = decode_message(r["text"], r["ab"])
            handle = r["handle"] or ""
            flat.append({
                "thread": label,
                "chat_identifier": first["ci"] or "",
                "date": fmt_dt(cocoa_to_local(r["date"])),
                "from": contacts.display(handle) or "상대",
                "handle": handle,
                "contact": contacts.name_for(handle) or "",
                "service": r["service"] or "",
                "text": txt,
                "has_attachment": bool(r["has_att"]) or inline_att,
            })

    if args.json:
        print(json.dumps(flat, ensure_ascii=False, indent=2))
        return

    def filtered_hint():
        if hidden:
            print(f"(필터됨/알 수 없는 발신자에 {hidden}건 더 있음 — `msg unread --all`로 보기)")

    if not flat:
        print("안 읽은 메시지가 없습니다. 👍")
        filtered_hint()
        return

    scope = " (전체: 필터 폴더 포함)" if args.all else ""
    print(f"안 읽은 메시지 {len(flat)}개 · 대화 {len(order)}개{scope}\n")
    for cid in order:
        msgs = list(reversed(groups[cid]))
        first = msgs[0]
        label = first["dn"] or contacts.display(first["handle"] or first["ci"] or "")
        svc = first["service"] or ""
        tag = f" ({svc})" if svc and svc != "iMessage" else ""
        print(f"== {label}{tag} · {len(msgs)}개 ==")
        for r in msgs:
            txt, inline_att = decode_message(r["text"], r["ab"])
            body = txt
            if (r["has_att"] or inline_att):
                body = ("[첨부] " + body).strip()
            elif not body:
                body = "[내용 없음]"
            body = body.replace("\n", " ⏎ ")
            if len(body) > 70:
                body = body[:70] + "…"
            print(f"  [{fmt_dt(cocoa_to_local(r['date']))}] {body}")
        print()
    filtered_hint()


# --------------------------------------------------------------------------
# search (full-text across all message bodies)
# --------------------------------------------------------------------------
def _snippet_around(body, q, width=70):
    """Snippet centered on the match, with «» around it and … at the edges."""
    flat = body.replace("\n", " ⏎ ")
    i = flat.lower().find(q.lower())
    if i < 0:
        return (flat[:width] + ("…" if len(flat) > width else ""))
    lead = 28
    start = max(0, i - lead)
    end = min(len(flat), i + len(q) + (width - lead))
    seg = flat[start:i] + "«" + flat[i:i + len(q)] + "»" + flat[i + len(q):end]
    return ("…" if start > 0 else "") + seg + ("…" if end < len(flat) else "")


def cmd_search(con, args, contacts):
    q = args.query.strip()
    if not q:
        _die("검색어가 비어 있습니다.")

    where = ["(m.text LIKE ? OR instr(m.attributedBody, ?) > 0)"]
    params = [f"%{q}%", q.encode("utf-8")]

    if args.from_:
        chat_ids, _ = find_chats(con, args.from_, contacts)
        if not chat_ids:
            _die(f"'{args.from_}' 대화를 찾지 못했습니다.")
        where.append(f"cmj.chat_id IN ({','.join('?' * len(chat_ids))})")
        params += chat_ids
    if args.since:
        ns = parse_user_date(args.since)
        if ns is None:
            _die(f"--since 날짜 형식 오류: {args.since} (예: 2026-06-01)")
        where.append("m.date >= ?")
        params.append(ns)
    if args.until:
        ns = parse_user_date(args.until, end=True)
        if ns is None:
            _die(f"--until 날짜 형식 오류: {args.until} (예: 2026-06-30)")
        where.append("m.date <= ?")
        params.append(ns)

    sql = (
        "SELECT m.date AS date, m.is_from_me AS me, m.text AS text, "
        "m.attributedBody AS ab, m.service AS service, h.id AS handle, "
        "c.display_name AS dn, c.chat_identifier AS ci "
        "FROM message m "
        "JOIN chat_message_join cmj ON cmj.message_id = m.ROWID "
        "JOIN chat c ON c.ROWID = cmj.chat_id "
        "LEFT JOIN handle h ON h.ROWID = m.handle_id "
        f"WHERE {' AND '.join(where)} "
        "ORDER BY m.date DESC LIMIT ?"
    )
    params.append(args.scan)  # cap rows scanned/decoded

    ql = q.lower()
    out = []
    for r in con.execute(sql, params):
        body = message_text(r["text"], r["ab"])
        if ql not in body.lower():
            continue  # instr() blob hit was a false positive (attribute name etc.)
        handle = r["handle"] or ""
        thread = r["dn"] or contacts.display(handle or r["ci"] or "")
        out.append({
            "date": fmt_dt(cocoa_to_local(r["date"])),
            "thread": thread,
            "from": "나" if r["me"] else (contacts.display(handle) or "상대"),
            "handle": "" if r["me"] else handle,
            "is_from_me": bool(r["me"]),
            "service": r["service"] or "",
            "text": body,
            "snippet": _snippet_around(body, q),
        })
        if len(out) >= args.limit:
            break

    if args.json:
        for o in out:
            o.pop("snippet", None)
        print(json.dumps(out, ensure_ascii=False, indent=2))
        return

    if not out:
        print(f"'{q}' 검색 결과 없음.")
        return
    print(f"'{q}' — {len(out)}건"
          + (f" (최대 {args.limit})" if len(out) >= args.limit else "") + "\n")
    for o in out:
        svc = o["service"]
        tag = f" ({svc})" if svc and svc != "iMessage" else ""
        who = f"나→{o['thread']}" if o["is_from_me"] else o["from"]
        print(f"[{o['date']}] {who}{tag}: {o['snippet']}")


# --------------------------------------------------------------------------
# send / reply (OUTWARD — drives Messages.app via osascript)
#
# This is the only place the tool reaches outside read-only territory. It never
# writes chat.db; it asks Messages.app to send, then re-reads chat.db to confirm.
# --------------------------------------------------------------------------
_SEND_APPLESCRIPT = r'''on run argv
  set theHandle to item 1 of argv
  set theText to item 2 of argv
  set theType to item 3 of argv
  tell application "Messages"
    set theService to missing value
    repeat with s in services
      try
        if (service type of s as text) is theType then set theService to s
      end try
    end repeat
    if theService is missing value then error "NO_SERVICE"
    send theText to buddy theHandle of theService
  end tell
end run
'''


_SEND_CHAT_APPLESCRIPT = r'''on run argv
  set theGuid to item 1 of argv
  set theText to item 2 of argv
  tell application "Messages"
    send theText to chat id theGuid
  end tell
end run
'''


def _run_osascript(script, argv, service_label):
    try:
        p = subprocess.run(
            ["osascript", "-", *argv],
            input=script, text=True,
            capture_output=True, timeout=30,
        )
    except FileNotFoundError:
        return False, "osascript를 찾을 수 없습니다 (macOS 전용 기능입니다)."
    except subprocess.TimeoutExpired:
        return False, "전송 시간 초과 — Automation 권한 팝업이 떠 있는지 확인하세요."
    if p.returncode == 0:
        return True, "Messages에 전송 요청을 보냈습니다"
    err = (p.stderr or "").strip()
    low = err.lower()
    if "-1743" in err or "not allow" in low or "not authoriz" in low:
        return False, (
            "Automation 권한이 필요합니다: System Settings > Privacy & Security >\n"
            "Automation 에서 이 터미널 앱의 'Messages' 제어를 허용한 뒤 다시 시도하세요.")
    if "NO_SERVICE" in err:
        return False, (f"'{service_label}' 서비스를 찾을 수 없습니다. "
                       "Messages에 해당 계정(iMessage/문자전달)이 설정돼 있는지 확인하세요.")
    return False, f"전송 실패: {err}"


def send_via_chat(chat_guid, text):
    """Send into an existing 1:1 conversation (chat guid like 'any;-;+8210…')
    WITHOUT naming a service: Messages.app picks iMessage/RCS/SMS from the
    peer's current capability. Returns (ok, message)."""
    return _run_osascript(_SEND_CHAT_APPLESCRIPT, [chat_guid, text], "자동")


def send_via_messages(handle, text, service_type):
    """Ask Messages.app to send. Returns (ok: bool, message: str).

    handle/text/service_type are passed as argv (no escaping pitfalls).
    """
    return _run_osascript(_SEND_APPLESCRIPT, [handle, text, service_type],
                          service_type)


def _is_domestic_phone(q):
    """A Korean number typed without a country code (010…, 02-…)."""
    q = (q or "").strip()
    d = digits(q)
    return ("@" not in q and not q.startswith("+") and d.startswith("0")
            and not d.startswith("00") and len(d) >= 9)


def _new_target(handle, contacts, force_service, ignored_twins=None):
    tgt = {"handle": handle, "name": contacts.display(handle),
           "service": force_service or "iMessage", "new": True}
    if ignored_twins:
        tgt["ignored_twins"] = ignored_twins
    return tgt


def _self_target(me, contacts, force_service):
    # self-send only delivers over iMessage (SMS to your own number fails
    # with error 4). The "self" flag tells _send_and_verify to retry over
    # iMessage — never fall back to SMS — when a send fails.
    return {"handle": me, "name": contacts.display(me) or "나(본인)",
            "service": force_service or "iMessage", "new": True, "self": True}


def resolve_send_target(con, identifier, contacts, force_service):
    """Figure out (handle, name, service) to send to. Returns a dict:
      {handle, name, service, new}                  — ready to send
      {ambiguous: [handles]}                          — too many people matched
      {group: True}                                   — matched a group (unsupported)
      None                                            — nothing matched
    """
    if is_self_identifier(identifier):
        me = self_handle()
        if not me:
            return {"self_unset": True}
        return _self_target(me, contacts, force_service)

    chat_ids, parts = find_chats(con, identifier, contacts)
    if not chat_ids:
        # brand-new target typed directly as a phone/email?
        q = identifier.strip()
        if "@" in q or len(digits(q)) >= 7:
            stype = force_service or "iMessage"
            return {"handle": q, "name": contacts.display(q),
                    "service": stype, "new": True}
        return None

    ph = ",".join("?" * len(chat_ids))
    det = {r["rid"]: r for r in con.execute(
        f"SELECT ROWID AS rid, chat_identifier AS ci, service_name AS svc, guid "
        f"FROM chat WHERE ROWID IN ({ph})", chat_ids)}
    last = {}
    for cid, md in con.execute(
        f"SELECT cmj.chat_id, MAX(m.date) FROM chat_message_join cmj "
        f"JOIN message m ON m.ROWID = cmj.message_id "
        f"WHERE cmj.chat_id IN ({ph}) GROUP BY cmj.chat_id", chat_ids):
        last[cid] = md or 0

    # candidates: 1:1 chats only. identity collapses a person's many handles.
    cands = []   # (handle, service, last_date, identity, chat_guid)
    groups = []
    for cid in chat_ids:
        plist = parts.get(cid, [])
        d = det.get(cid)
        if len(plist) > 1:
            groups.append(cid)
            continue
        h = plist[0] if plist else (d["ci"] if d else None)
        if not h:
            continue
        identity = contacts.name_for(h) or h
        cands.append((h, (d["svc"] if d else None), last.get(cid, 0), identity,
                      (d["guid"] if d else None)))

    if not cands:
        return {"group": True} if groups else None

    # E.164 input (+country code): the phone-suffix match in find_chats also
    # catches other country codes with the same local digits (e.g. a stray
    # +86 thread next to the real +82 one). If any 1:1 candidate's handle is
    # exactly the typed number, the user has already disambiguated — keep only
    # those. Loose suffix ambiguity is left for inputs without a country code.
    #
    # And when nothing matches exactly, NEVER fall back to a same-suffix
    # handle under another country code (issue: iPhone "reply as text" stored
    # 010… numbers as +86…). Start a new conversation with the typed number
    # instead; the twins are reported so the preview can say they were ignored.
    q = identifier.strip()
    if q.startswith("+") and "@" not in q and len(digits(q)) >= 7:
        exact = [c for c in cands
                 if "@" not in c[0] and _canon_phone(c[0]) == _canon_phone(q)]
        if exact:
            cands = exact
        else:
            twins = [c[0] for c in cands if "@" not in c[0]]
            if twins:
                return _new_target(q, contacts, force_service, twins)
    # Domestic input (010…) whose only matches are foreign twins (+86…): it
    # means the Korean number, so normalize to +82 and start a new conversation
    # rather than resolving to the foreign thread.
    elif _is_domestic_phone(q) and all(
            "@" not in c[0] and intl_country(c[0]) for c in cands):
        return _new_target("+" + _canon_phone(q), contacts, force_service,
                           [c[0] for c in cands])

    identities = []
    for _h, _s, _d, idy, _g in cands:
        if idy not in identities:
            identities.append(idy)
    if len(identities) > 1:
        # genuinely different people — surface one handle per identity, picking
        # each person's most-active handle (iMessage, then most recent) so a
        # one-off stray thread (e.g. a mis-canonicalized +86) never represents them.
        reps = []
        for idy in identities:
            best_h = max((c for c in cands if c[3] == idy),
                         key=lambda c: (1 if c[1] == "iMessage" else 0, c[2]))
            reps.append(best_h[0])
        return {"ambiguous": reps}

    # one person: prefer an iMessage thread, then the most recent.
    best = max(cands, key=lambda c: (1 if c[1] == "iMessage" else 0, c[2]))
    handle, svc, guid = best[0], best[1], best[4]
    # No forced service + an existing 1:1 conversation → send INTO that chat and
    # let Messages.app choose iMessage/RCS/SMS. Naming a service ourselves broke
    # peers who moved iMessage → RCS (error 22, then SMS err 3/4).
    if not force_service and guid:
        # reached the owner by name/email (not typed as 'me' or the number):
        # the self chat would go out as SMS and never deliver — use self path.
        me = self_handle()
        if (me and "@" not in handle and "@" not in me
                and _canon_phone(handle) == _canon_phone(me)):
            return _self_target(me, contacts, force_service)
        return {"handle": handle, "name": contacts.display(handle),
                "service": "auto", "chat_guid": guid, "new": False}
    if force_service:
        stype = force_service
    elif svc == "iMessage":
        stype = "iMessage"
    elif svc == "SMS":
        stype = "SMS"
    else:
        stype = "iMessage"
    return {"handle": handle, "name": contacts.display(handle),
            "service": stype, "new": False}


def _max_message_rowid():
    """Current max message ROWID — an attempt boundary so _verify_sent only
    considers the row created by THIS send, not an earlier failed attempt to the
    same handle with the same text (e.g. the iMessage row that triggered an SMS
    fallback). Must be reliable: a missing boundary would let an older message
    with the same handle+text be mistaken for this attempt (false confirm, or an
    old failure firing the SMS fallback). So if chat.db can't be read we let
    open_db abort BEFORE anything is sent rather than return a sentinel. (An
    empty message table → 0 is a correct boundary: no prior rows to confuse.)"""
    con, tmp = open_db()
    try:
        row = con.execute("SELECT MAX(ROWID) AS mx FROM message").fetchone()
        return (row["mx"] or 0) if row else 0
    finally:
        con.close()
        shutil.rmtree(tmp, ignore_errors=True)


def _verify_sent(handle, text, since_rowid=0):
    """Re-read chat.db (fresh) to judge the just-sent message. Returns a tuple:
      ("ok", None)        — is_sent=1, no error (delivered)
      ("error", err_code) — chat.db error != 0 (e.g. 22 = iMessage 미전송)
      ("pending", note)   — still is_sent=0 / not yet reflected
    plus a third element, meta = {"service", "delivered"} of the matched row
    (empty when no row matched).
    Only rows with ROWID > since_rowid are considered, so a prior failed attempt
    (same handle+text) can never be mistaken for this one."""
    suf = digits(handle)[-8:] if digits(handle) else ""
    hl = handle.lower()
    last_pending = None
    for _ in range(5):
        time.sleep(1.5)
        con, tmp = open_db()
        try:
            rows = con.execute(
                "SELECT m.ROWID AS rid, m.is_sent AS sent, m.error AS err, m.text AS t, "
                "m.service AS svc, m.is_delivered AS dlv, "
                "m.attributedBody AS ab, h.id AS hid FROM message m "
                "LEFT JOIN handle h ON h.ROWID = m.handle_id "
                "WHERE m.is_from_me = 1 AND m.ROWID > ? ORDER BY m.date DESC LIMIT 8",
                (since_rowid,),
            ).fetchall()
        finally:
            con.close()
            shutil.rmtree(tmp, ignore_errors=True)
        for r in rows:
            hid = (r["hid"] or "")
            same_handle = (suf and digits(hid).endswith(suf)) or (hl and hl == hid.lower())
            if not same_handle:
                continue
            if message_text(r["t"], r["ab"]).strip() == text.strip():
                meta = {"service": r["svc"] or "", "delivered": bool(r["dlv"]),
                        "rowid": r["rid"]}
                if r["err"]:
                    return ("error", r["err"], meta)
                if r["sent"]:
                    return ("ok", None, meta)
                # Row exists but Messages hasn't set is_sent/error yet — it may
                # still flip to error 22. Keep polling instead of returning now.
                last_pending = ("pending", "아직 is_sent=0 — 잠시 후 반영", meta)
                break
    return last_pending or ("pending", "확인 보류 — chat.db 반영 지연", {})


def _resolve_or_die(con, contacts, identifier, force_service, interactive=True,
                    allow_intl=None):
    """Resolve a send/draft target, handling group/ambiguous. Returns the
    resolved target dict, or exits (cleanly on user cancel).

    allow_intl: None = no international guard (drafts); False = stop on a
    non-+82 phone handle; True = allow it (the preview still warns)."""
    tgt = _resolve_target(con, contacts, identifier, force_service, interactive)
    if allow_intl is not None and not tgt.get("self"):
        cc = intl_country(tgt["handle"])
        if cc:
            tgt["intl"] = cc
            if not allow_intl:
                _die(f"국외 번호입니다: {tgt['handle']} (+{cc[0]} {cc[1]}). "
                     f"기본적으로 국외 번호로는 보내지 않습니다.\n"
                     f"  정말 이 번호로 보내야 하면 CLI는 --allow-intl, "
                     f"MCP messages_send는 allow_international=true 를 붙이세요.\n"
                     + (f"  (입력 '{identifier}' 가 기존 대화 {tgt['handle']} 로 해석됐습니다.)"
                        if _canon_phone(identifier) != _canon_phone(tgt["handle"])
                        else "  국내 번호라면 010… 또는 +8210… 형식으로 다시 지정하세요."))
    return tgt


def _resolve_target(con, contacts, identifier, force_service, interactive):
    tgt = resolve_send_target(con, identifier, contacts, force_service)
    if tgt is None:
        _die(f"'{identifier}' 대상을 찾지 못했습니다. "
             f"`msg threads`로 확인하거나 번호/이메일을 직접 쓰세요.")
    if tgt.get("self_unset"):
        _die("'내 번호'가 설정돼 있지 않습니다. 본인 번호를 등록하세요:\n"
             "  echo 'self=+8210XXXXXXXX' >> ~/.config/msg/config\n"
             "  (또는 환경변수 MSG_SELF=+8210XXXXXXXX)")
    if tgt.get("group"):
        _die("그룹 대화는 아직 미지원입니다. (ROADMAP의 다음 단계)")
    if tgt.get("ambiguous"):
        reps = tgt["ambiguous"]
        lines = "\n".join(f"  {i}. {contacts.display(h)}  ({h})"
                          for i, h in enumerate(reps, 1))
        if not interactive or not sys.stdin.isatty():
            _die("대상이 여러 명입니다. 번호/이메일로 정확히 지정하세요:\n" + lines)
        print("대상이 여러 명입니다. 누구일까요?\n" + lines)
        try:
            pick = input("번호 선택 (취소: Enter) : ").strip()
        except EOFError:
            pick = ""
        if not pick.isdigit() or not (1 <= int(pick) <= len(reps)):
            print("취소했습니다.")
            sys.exit(0)
        tgt = resolve_send_target(con, reps[int(pick) - 1], contacts, force_service)
        if not tgt or tgt.get("ambiguous") or tgt.get("group"):
            _die("선택한 대상을 확정하지 못했습니다.")
    return tgt


def _preview_target(tgt, text, kind="전송"):
    handle, name, stype = tgt["handle"], tgt["name"], tgt["service"]
    label = name if (name and name != handle) else handle
    print(f"─ {kind} 미리보기 ─")
    print(f"  받는 사람 : {label}" + (f"   ({handle})" if label != handle else ""))
    print(f"  서비스    : {'자동(메시지 앱 선택)' if stype == 'auto' else stype}"
          + ("    ⚠️ 새 대화(기존 스레드 없음)" if tgt.get("new") else ""))
    if tgt.get("ignored_twins"):
        print(f"  ⚠️ 끝자리가 같은 {', '.join(tgt['ignored_twins'])} 대화는 무시함")
    if tgt.get("intl"):
        cc, cname = tgt["intl"]
        print(f"  ⚠️ 국외 번호(+{cc} {cname}) — --allow-intl 로 허용됨")
    print(f"  내용      : {text}")


def _confirm(prompt):
    try:
        return input(prompt).strip().lower() in ("y", "yes")
    except EOFError:
        return False


def _do_send(con, contacts, identifier, text, force_service,
             force, dry_run, no_verify, allow_intl=False):
    text = (text or "").strip()
    if not text:
        _die("보낼 내용이 비어 있습니다.")
    tgt = _resolve_or_die(con, contacts, identifier, force_service,
                          allow_intl=bool(allow_intl))
    _preview_target(tgt, text, "전송")
    if dry_run:
        print("  (--dry-run: 실제로 보내지 않았습니다)")
        return
    if not force and not _confirm("보낼까요? [y/N] "):
        print("취소했습니다.")
        return
    if tgt.get("chat_guid"):
        _send_via_chat_and_verify(tgt["handle"], tgt["chat_guid"], text, no_verify)
        return
    _send_and_verify(tgt["handle"], text, tgt["service"], force_service, no_verify,
                     is_self=tgt.get("self", False))


# How many extra iMessage attempts a self-send makes after the first one fails.
_SELF_RETRY_LIMIT = 2


def _send_and_verify(handle, text, service, force_service, no_verify,
                     _can_fallback=True, is_self=False, _self_tries=0):
    """Send, then make delivery the source of truth: a chat.db error (e.g. 22 =
    iMessage 미전송) is a FAILURE — never printed as success, exits non-zero.

    On failure the retry depends on the target:
      * self-send → retry over iMessage (up to _SELF_RETRY_LIMIT times). The first
        iMessage to a not-yet-existing self-thread often fails with code 22 and a
        manual re-send succeeds; SMS fallback is wrong here because texting your
        own number fails with error 4 (issue: self-send stuck as 발송 실패).
      * everyone else → retry once over SMS when iMessage was auto-selected for a
        phone handle (issue #2)."""
    boundary = _max_message_rowid()   # only rows created by THIS send count
    ok, msg = send_via_messages(handle, text, service)
    if not ok:
        _die(msg)   # osascript-level failure (Automation/NO_SERVICE/timeout)
    if no_verify:
        print(f"✓ {service} 전송 요청됨 (검증 생략 — 실제 전달은 미확인)")
        return
    status, info = _verify_sent(handle, text, since_rowid=boundary)[:2]
    if status == "ok":
        print(f"✓ 전송 확인됨 ({service}, is_sent=1)")
        return
    if status == "pending":
        print(f"✓ 전송 요청됨 ({service}) — {info}")
        return
    # status == "error": the message is sitting un-delivered in Messages.app.
    # Self-send: retry iMessage (the thread now exists, so the re-send usually
    # goes through), never SMS.
    if is_self and service == "iMessage" and _self_tries < _SELF_RETRY_LIMIT:
        print(f"⚠️ 나에게 보낸 iMessage 미전송 (코드 {info}) — iMessage로 자동 재시도합니다…")
        time.sleep(2.0)   # let Messages register the just-created self-thread
        return _send_and_verify(handle, text, "iMessage", force_service, no_verify,
                                _can_fallback=False, is_self=True,
                                _self_tries=_self_tries + 1)
    # Everyone else: SMS fallback only makes sense for a phone handle — an email
    # destination (also iMessage-capable) can't be routed over SMS, so retrying
    # would just guarantee a second failure.
    phone_like = "@" not in handle and len(digits(handle)) >= 7
    if (_can_fallback and not is_self and service == "iMessage" and phone_like
            and (force_service or "").lower() != "imessage"):
        print(f"⚠️ iMessage 전송 실패 (코드 {info}, 미전송) — SMS로 자동 재시도합니다…")
        return _send_and_verify(handle, text, "SMS", force_service,
                                no_verify, _can_fallback=False)
    extra = ("  (나에게 보내기는 iMessage만 쓰며, 여러 번 재시도했지만 실패했습니다)"
             if is_self else
             f" 상대가 {service}에 등록돼 있는지 확인하거나 다른 서비스(예: --sms)로 보내세요.")
    _die(f"⚠️ 전송 실패 (코드 {info}) — Messages.app에 미전송 상태로 남았습니다.{extra}")


# How long a chat-routed iMessage (is_sent=1) may stay undelivered before we
# call it a failure. A stale iMessage registration (peer switched phones) is
# accepted by the server and then never delivered.
_IMESSAGE_DELIVERY_WAIT = 30


def _wait_delivered(rowid, timeout=None):
    """Poll chat.db until message `rowid` has is_delivered=1. Returns True if
    delivered within `timeout` seconds, else False."""
    timeout = _IMESSAGE_DELIVERY_WAIT if timeout is None else timeout
    deadline = time.time() + timeout
    while True:
        con, tmp = open_db()
        try:
            row = con.execute("SELECT is_delivered AS dlv FROM message WHERE ROWID = ?",
                              (rowid,)).fetchone()
        finally:
            con.close()
            shutil.rmtree(tmp, ignore_errors=True)
        if row and row["dlv"]:
            return True
        if time.time() >= deadline:
            return False
        time.sleep(2.0)


def _send_via_chat_and_verify(handle, chat_guid, text, no_verify):
    """Send into an existing chat (Messages.app picks the service), then report
    what chat.db actually recorded: service, error, delivery. No automatic
    resend or SMS fallback here — Messages.app already chose, and a second
    attempt risks a duplicate."""
    boundary = _max_message_rowid()
    ok, msg = send_via_chat(chat_guid, text)
    if not ok:
        _die(msg)
    if no_verify:
        print("✓ 전송 요청됨 (자동 선택, 검증 생략 — 실제 전달은 미확인)")
        return
    res = _verify_sent(handle, text, since_rowid=boundary)
    status, info = res[0], res[1]
    meta = res[2] if len(res) > 2 else {}
    svc = meta.get("service") or "서비스 미확인"
    if status == "error":
        _die(f"⚠️ 전송 실패 ({svc}, 코드 {info}) — Messages.app에 미전송 상태로 남았습니다.\n"
             f"  실패한 말풍선은 메시지 앱에서 지우고 아이폰에서 보내세요. (자동 재전송 안 함)")
    if status == "ok":
        delivered = meta.get("delivered")
        if svc == "iMessage" and not delivered and meta.get("rowid"):
            # iMessage reports delivery; RCS/SMS often don't, so only iMessage waits.
            delivered = _wait_delivered(meta["rowid"])
            if not delivered:
                _die("⚠️ iMessage 보냄, 전달 안 됨 — 상대가 폰을 바꿨을 수 있습니다"
                     "(등록이 남은 iMessage). 아이폰에서 확인하세요.")
        dl = "전달됨" if delivered else "전달 미확인"
        print(f"✓ 전송 확인됨 ({svc}, is_sent=1, {dl})")
        return
    print(f"✓ 전송 요청됨 ({svc}) — {info}")


def cmd_send(con, args, contacts):
    force_service = "SMS" if args.sms else ("iMessage" if args.imessage else None)
    _do_send(con, contacts, args.identifier, " ".join(args.text), force_service,
             args.force, args.dry_run, args.no_verify,
             getattr(args, "allow_intl", False))


def cmd_write(con, args, contacts):
    """Compose the body in $EDITOR, then send (preview + confirm)."""
    force_service = "SMS" if args.sms else ("iMessage" if args.imessage else None)
    text = _compose_in_editor(args.template)
    if not text.strip():
        _die("내용이 비어 있어 취소했습니다.")
    _do_send(con, contacts, args.identifier, text, force_service,
             args.force, args.dry_run, args.no_verify,
             getattr(args, "allow_intl", False))


def _compose_in_editor(initial=""):
    editor = os.environ.get("EDITOR") or os.environ.get("VISUAL") or "nano"
    fd, path = tempfile.mkstemp(prefix="msg-compose-", suffix=".txt")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(initial or "")
            f.write("\n\n# 이 줄(#로 시작) 위에 보낼 내용을 적으세요. 저장 후 종료.\n")
        subprocess.run([*editor.split(), path])
        with open(path, encoding="utf-8") as f:
            body = f.read()
    finally:
        os.unlink(path)
    lines = [ln for ln in body.splitlines() if not ln.lstrip().startswith("#")]
    return "\n".join(lines).strip()


# --------------------------------------------------------------------------
# draft — write into Messages.app's own Drafts folder (shows up in the app)
# --------------------------------------------------------------------------
def _archived_attributed_string(text):
    """NSKeyedArchiver bplist of an NSMutableAttributedString(text) — the exact
    shape Messages stores in Drafts/<handle>/composition.plist's `text` key."""
    import plistlib
    U = plistlib.UID
    objects = [
        "$null",
        {"NSString": U(2), "$class": U(6), "NSAttributes": U(4)},
        {"$class": U(3), "NS.string": text},
        {"$classname": "NSMutableString",
         "$classes": ["NSMutableString", "NSString", "NSObject"]},
        {"NS.keys": [], "NS.objects": [], "$class": U(5)},
        {"$classname": "NSDictionary", "$classes": ["NSDictionary", "NSObject"]},
        {"$classname": "NSMutableAttributedString",
         "$classes": ["NSMutableAttributedString", "NSAttributedString", "NSObject"]},
    ]
    archive = {"$version": 100000, "$archiver": "NSKeyedArchiver",
               "$top": {"root": U(1)}, "$objects": objects}
    return plistlib.dumps(archive, fmt=plistlib.FMT_BINARY)


def write_draft(handle, text):
    """Create ~/Library/Messages/Drafts/<handle>/composition.plist.
    Backs up any existing draft. Returns the written path."""
    import plistlib
    folder = os.path.expanduser(
        os.path.join("~/Library/Messages/Drafts", handle))
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, "composition.plist")
    if os.path.exists(path):
        shutil.copy2(path, path + ".msgbak")
    comp = {"audioMessage": False, "text": _archived_attributed_string(text)}
    with open(path, "wb") as f:
        plistlib.dump(comp, f, fmt=plistlib.FMT_XML)
    # validate round-trip
    with open(path, "rb") as f:
        back = plistlib.load(f)
    inner = plistlib.loads(back["text"])
    if inner["$objects"][2]["NS.string"] != text:
        raise ValueError("draft round-trip mismatch")
    return path


def cmd_draft(con, args, contacts):
    text = " ".join(args.text).strip()
    if not text:
        _die("드래프트 내용이 비어 있습니다.")
    tgt = _resolve_or_die(con, contacts, args.identifier, None)
    handle = tgt["handle"]
    _preview_target(tgt, text, "드래프트 저장")
    if not args.force and not _confirm("이 드래프트를 Messages에 저장할까요? [y/N] "):
        print("취소했습니다.")
        return
    try:
        path = write_draft(handle, text)
    except PermissionError:
        _die("Drafts 폴더에 쓸 권한이 없습니다 (Full Disk Access 확인).")
    except Exception as e:
        _die(f"드래프트 저장 실패: {e}")
    print(f"✓ 드래프트 저장됨: {path}")
    print("  Messages 앱에서 해당 대화에 입력 중인 텍스트로 보입니다 "
          "(안 보이면 앱 재시작).")


# --------------------------------------------------------------------------
# watch (wait for an incoming message, then exit — read-only)
# --------------------------------------------------------------------------
WATCH_ARRIVED, WATCH_UNRESOLVED, WATCH_TIMEOUT = 0, 1, 2


def parse_duration(s):
    """'90', '90s', '15m', '4h', '1d' -> seconds (float). Raises ValueError."""
    m = re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*([smhd]?)\s*", str(s).lower())
    if not m:
        raise ValueError(f"기간 형식을 알 수 없습니다: {s!r} (예: 90, 30s, 15m, 4h)")
    return float(m.group(1)) * {"": 1, "s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2)]


def _db_signature():
    """(mtime_ns, size) of chat.db and its -wal — changes whenever Messages
    writes, so the poll loop only re-copies the DB when something happened."""
    sig = []
    for suffix in ("", "-wal"):
        try:
            st = os.stat(DB_PATH + suffix)
            sig.append((st.st_mtime_ns, st.st_size))
        except OSError:
            sig.append(None)
    return tuple(sig)


def _watch_matcher(handle, contacts):
    """Predicate on a sender handle id: the resolved handle, plus any other
    handle the address book files under the same person (phone + email; an
    alternate '+' number must share the resolved number's country/prefix).
    A '+'-prefixed number must match its digits EXACTLY (so a +86 twin with the
    same local digits never fires a +82 watch, cf. #5); a number typed without
    a country code falls back to the last-8-digit suffix.

    A domestic Korean handle (010…) means +82, so it is normalized first and
    matched exactly too — otherwise a stored `010…` handle would let a `+86…`
    twin's reply complete the watch."""
    if _is_domestic_phone(handle):
        handle = "+" + _canon_phone(handle)
    hl = handle.strip().lower()
    hd = digits(handle)
    name = contacts.name_for(handle)

    def match(hid):
        hid = hid or ""
        if "@" in hl:
            if hid.lower() == hl:
                return True
        elif hd and "@" not in hid:
            d = digits(hid)
            if hl.startswith("+"):
                if _canon_phone(hid) == hd:
                    return True
            elif len(hd) >= 7 and d.endswith(hd[-8:]):
                return True
        if not name or contacts.name_for(hid) != name:
            return False
        # Contacts.name_for keys phones by their last 8 digits, so a +86 handle
        # sharing a contact number's local digits also "is" that person. When
        # both sides carry a country code, require the same part before the
        # last 8 digits (country code + carrier prefix) — a twin never fires.
        if hl.startswith("+") and "@" not in hl and (hid.startswith("+") and "@" not in hid):
            return digits(hid)[:-8] == hd[:-8]
        return True
    return match


def _new_incoming(con, since_rowid, include_filtered=True):
    filt = "" if include_filtered else "AND (c.is_filtered IS NULL OR c.is_filtered = 0)"
    return con.execute(
        f"""SELECT m.ROWID AS rid, m.date AS date, m.text AS text,
                   m.attributedBody AS ab, m.cache_has_attachments AS has_att,
                   m.service AS service, h.id AS handle,
                   MIN(c.chat_identifier) AS chat
            FROM message m
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN chat c ON c.ROWID = cmj.chat_id
            WHERE m.ROWID > ? AND m.is_from_me = 0 {filt}
            GROUP BY m.ROWID ORDER BY m.ROWID""", (since_rowid,)).fetchall()


def watch_messages(match, since_rowid, timeout, interval, contacts,
                   include_filtered=True):
    """Poll fresh chat.db snapshots until an incoming message (ROWID >
    since_rowid, is_from_me=0) whose sender satisfies `match` shows up.
    Returns the list of matching message dicts, or None on timeout."""
    deadline = time.monotonic() + timeout
    last_sig = None
    while True:
        sig = _db_signature()
        if sig != last_sig:
            last_sig = sig
            con, tmp = open_db()
            try:
                rows = _new_incoming(con, since_rowid, include_filtered)
            finally:
                con.close()
                shutil.rmtree(tmp, ignore_errors=True)
            hits = [r for r in rows if match(r["handle"])]
            if hits:
                out = []
                for r in hits:
                    txt, inline_att = decode_message(r["text"], r["ab"])
                    h = r["handle"] or ""
                    out.append({
                        "rowid": r["rid"],
                        "date": fmt_dt(cocoa_to_local(r["date"])),
                        "from": contacts.display(h) or "상대",
                        "handle": h,
                        "contact": contacts.name_for(h) or "",
                        "chat": r["chat"] or "",
                        "service": r["service"] or "",
                        "text": txt,
                        "has_attachment": bool(r["has_att"]) or inline_att,
                    })
                return out
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        time.sleep(min(interval, remaining))


def cmd_watch(args, contacts):
    """Exit codes (mail-skill `watch` convention): 0 = a message arrived,
    1 = target could not be resolved (or bad option), 2 = timed out."""
    try:
        timeout = parse_duration(args.timeout)
        interval = max(parse_duration(args.interval), 0.01)
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return WATCH_UNRESOLVED
    if args.any == bool(args.identifier):
        print("대상(identifier)과 --any 중 하나만 지정하세요.", file=sys.stderr)
        return WATCH_UNRESOLVED

    con, tmp = open_db()
    try:
        base = con.execute("SELECT MAX(ROWID) AS mx FROM message").fetchone()["mx"] or 0
        if args.any:
            match, label = (lambda _h: True), "모든 대화방"
        else:
            tgt = resolve_send_target(con, args.identifier, contacts, None)
            err = None
            if tgt is None:
                err = (f"'{args.identifier}' 대상을 찾지 못했습니다. "
                       f"`msg threads`로 확인하거나 번호/이메일을 직접 쓰세요.")
            elif tgt.get("self_unset"):
                err = ("'내 번호'가 설정돼 있지 않습니다 "
                       "(~/.config/msg/config 의 self= 또는 MSG_SELF).")
            elif tgt.get("group"):
                err = "그룹 대화 감시는 아직 미지원입니다. `msg watch --any`를 쓰세요."
            elif tgt.get("ambiguous"):
                err = ("대상이 여러 명입니다. 번호/이메일로 정확히 지정하세요:\n"
                       + "\n".join(f"  {i}. {contacts.display(h)}  ({h})"
                                   for i, h in enumerate(tgt["ambiguous"], 1)))
            if err:
                print(err, file=sys.stderr)
                return WATCH_UNRESOLVED
            match = _watch_matcher(tgt["handle"], contacts)
            name = tgt.get("name")
            label = (f"{name} ({tgt['handle']})" if name and name != tgt["handle"]
                     else tgt["handle"])
    finally:
        con.close()
        shutil.rmtree(tmp, ignore_errors=True)

    if not args.json:
        print(f"감시 시작: {label} — 기준 ROWID {base}, "
              f"시간 제한 {args.timeout}, 간격 {args.interval}", file=sys.stderr)
    try:
        hits = watch_messages(match, base, timeout, interval, contacts,
                              include_filtered=not args.any or args.all)
    except KeyboardInterrupt:
        print("중단했습니다.", file=sys.stderr)
        return 130
    if hits is None:
        print(f"시간 초과: {args.timeout} 동안 새 메시지가 없습니다.", file=sys.stderr)
        return WATCH_TIMEOUT
    if args.json:
        print(json.dumps(hits, ensure_ascii=False, indent=2))
    else:
        print(f"새 메시지 {len(hits)}건")
        for o in hits:
            tag = f" ({o['service']})" if o["service"] and o["service"] != "iMessage" else ""
            body = o["text"]
            if o["has_attachment"]:
                body = ("[첨부] " + body).strip()
            print(f"[{o['date']}] {o['from']}{tag}: {body}")
    return WATCH_ARRIVED


# --------------------------------------------------------------------------
# complete (shell autocompletion candidates)
# --------------------------------------------------------------------------
def cmd_complete(args, contacts):
    """Print newline-separated identifier candidates matching a prefix.

    Fast path: contact names + chat display names. Opens chat.db read-only
    in place (no 459MB copy) so tab-completion stays snappy.
    """
    pref = args.prefix.strip().lower()
    cands = {nm for nm, _em, _ph in contacts.name_handles}
    try:
        con = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
        for (dn,) in con.execute(
            "SELECT DISTINCT display_name FROM chat "
            "WHERE display_name IS NOT NULL AND display_name != ''"
        ):
            cands.add(dn)
        con.close()
    except sqlite3.Error:
        pass
    out = sorted(c for c in cands if c and (not pref or pref in c.lower()))
    print("\n".join(out))


# --------------------------------------------------------------------------
def main():
    p = argparse.ArgumentParser(
        prog="msg", description="macOS 메시지 대화 읽기 (읽기 전용)")
    sub = p.add_subparsers(dest="cmd", required=True)

    pt = sub.add_parser("threads", help="최근 대화 스레드 목록")
    pt.add_argument("--limit", "-n", type=int, default=20)
    pt.add_argument("--json", action="store_true")

    pr = sub.add_parser("read", help="특정 스레드의 메시지")
    pr.add_argument("identifier", help="전화번호/이메일/이름/chat_identifier")
    pr.add_argument("--limit", "-n", type=int, default=40)
    pr.add_argument("--media", action="store_true", help="첨부 있는 메시지만")
    pr.add_argument("--open", action="store_true", help="첨부 파일을 macOS open으로 열기")
    pr.add_argument("--json", action="store_true")

    psr = sub.add_parser("search", help="전체 메시지 본문 검색")
    psr.add_argument("query", help="검색어")
    psr.add_argument("--from", dest="from_", metavar="ID",
                     help="특정 상대/스레드로 제한 (이름/번호/이메일)")
    psr.add_argument("--since", help="이 날짜 이후 (YYYY-MM-DD)")
    psr.add_argument("--until", help="이 날짜 이전 (YYYY-MM-DD)")
    psr.add_argument("--limit", "-n", type=int, default=30, help="결과 개수 (기본 30)")
    psr.add_argument("--scan", type=int, default=4000,
                     help="디코드 후보 상한 (기본 4000)")
    psr.add_argument("--json", action="store_true")

    pu = sub.add_parser("unread", help="안 읽은 메시지만 (Messages 파란 점)")
    pu.add_argument("--limit", "-n", type=int, default=100)
    pu.add_argument("--all", "-a", action="store_true",
                    help="필터됨/알 수 없는 발신자 폴더까지 포함")
    pu.add_argument("--json", action="store_true")

    for cmd_name, h in (("send", "메시지 보내기 (미리보기+확인)"),
                        ("reply", "메시지 보내기 (send의 별칭)")):
        ps = sub.add_parser(cmd_name, help=h)
        ps.add_argument("identifier", help="전화번호/이메일/이름/chat_identifier")
        ps.add_argument("text", nargs="+", help="보낼 내용")
        ps.add_argument("--force", "-f", action="store_true", help="확인 없이 바로 발송")
        ps.add_argument("--dry-run", action="store_true", help="미리보기만, 안 보냄")
        ps.add_argument("--sms", action="store_true", help="SMS로 강제")
        ps.add_argument("--imessage", action="store_true", help="iMessage로 강제")
        ps.add_argument("--no-verify", action="store_true", help="전송 후 확인 생략")
        ps.add_argument("--allow-intl", action="store_true",
                        help="+82가 아닌 국외 번호로 보내기 허용 (기본은 차단)")

    pw = sub.add_parser("write", help="$EDITOR로 작성해서 보내기")
    pw.add_argument("identifier", help="전화번호/이메일/이름/chat_identifier")
    pw.add_argument("--template", default="", help="에디터 초기 내용")
    pw.add_argument("--force", "-f", action="store_true", help="확인 없이 바로 발송")
    pw.add_argument("--dry-run", action="store_true")
    pw.add_argument("--sms", action="store_true")
    pw.add_argument("--imessage", action="store_true")
    pw.add_argument("--no-verify", action="store_true")
    pw.add_argument("--allow-intl", action="store_true",
                    help="+82가 아닌 국외 번호로 보내기 허용 (기본은 차단)")

    pd = sub.add_parser("draft", help="Messages 앱 드래프트로 저장 (안 보냄)")
    pd.add_argument("identifier", help="전화번호/이메일/이름/chat_identifier")
    pd.add_argument("text", nargs="+", help="드래프트 내용")
    pd.add_argument("--force", "-f", action="store_true", help="확인 없이 저장")

    pwa = sub.add_parser(
        "watch", help="새 수신 메시지가 올 때까지 기다렸다 출력 (도착 0, 해석 실패 1, 시간초과 2)")
    pwa.add_argument("identifier", nargs="?", help="전화번호/이메일/이름 (--any면 생략)")
    pwa.add_argument("--any", action="store_true", help="아무 대화방이나 (기본: 필터됨 폴더 제외)")
    pwa.add_argument("--all", "-a", action="store_true",
                     help="--any에서 필터됨/알 수 없는 발신자 폴더까지 포함")
    pwa.add_argument("--timeout", default="4h", help="최대 대기 (기본 4h, 예: 30m, 90s)")
    pwa.add_argument("--interval", default="15s", help="폴링 간격 (기본 15s)")
    pwa.add_argument("--from-them-only", action="store_true",
                     help="상대가 보낸 메시지만 (기본 동작과 같음, 명시용)")
    pwa.add_argument("--json", action="store_true", help="도착 메시지를 JSON으로만 출력")

    pc = sub.add_parser("complete", help="자동완성 후보 출력 (셸 completion용)")
    pc.add_argument("prefix", nargs="?", default="")

    args = p.parse_args()
    contacts = Contacts()
    if args.cmd == "complete":
        cmd_complete(args, contacts)
        return
    if args.cmd == "watch":
        sys.exit(cmd_watch(args, contacts))
    con, tmp = open_db()
    try:
        if args.cmd == "threads":
            cmd_threads(con, args, contacts)
        elif args.cmd == "read":
            cmd_read(con, args, contacts)
        elif args.cmd == "unread":
            cmd_unread(con, args, contacts)
        elif args.cmd == "search":
            cmd_search(con, args, contacts)
        elif args.cmd in ("send", "reply"):
            cmd_send(con, args, contacts)
        elif args.cmd == "write":
            cmd_write(con, args, contacts)
        elif args.cmd == "draft":
            cmd_draft(con, args, contacts)
    finally:
        con.close()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
