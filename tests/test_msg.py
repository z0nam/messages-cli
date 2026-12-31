#!/usr/bin/env python3
"""Tests for the `msg` CLI. Stdlib-only (unittest), no external deps.

Run:  python3 tests/test_msg.py            (from the repo root)
      python3 -m unittest discover tests

Uses a synthetic in-temp chat.db so nothing touches the real Messages data.
"""
import argparse
import importlib.util
import io
import json
import os
import shutil
import sqlite3
import tempfile
import types
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock
from importlib.machinery import SourceFileLoader

HERE = os.path.dirname(os.path.abspath(__file__))
_loader = SourceFileLoader("msgmod", os.path.join(HERE, "..", "msg"))
_spec = importlib.util.spec_from_loader("msgmod", _loader)
MSG = importlib.util.module_from_spec(_spec)
_loader.exec_module(MSG)  # load_module() was removed in Python 3.15
COCOA = MSG.COCOA_EPOCH


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------
def ab(text):
    """Build a minimal attributedBody blob the decoder understands:
    a streamtyped header, the `NSString` class name, the data marker
    b'\\x84\\x01+', a length prefix, then the UTF-8 bytes."""
    b = text.encode("utf-8")
    n = len(b)
    if n < 0x80:
        lp = bytes([n])
    elif n < 0x8000:
        lp = b"\x81" + n.to_bytes(2, "little")
    else:
        lp = b"\x82" + n.to_bytes(4, "little")
    return (b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x08"
            b"NSString\x01\x95\x84\x01+" + lp + b + b"\x86")


def cns(unix):
    """unix seconds -> Cocoa nanoseconds."""
    return int((unix - COCOA) * 1_000_000_000)


class FakeContacts:
    """Stand-in for the AddressBook-backed Contacts (no disk access)."""

    def __init__(self, by_handle=None, name_index=None):
        self.by = by_handle or {}            # handle -> display name
        self.name_index = name_index or {}   # name -> (emails set, phone8 set)

    def display(self, handle):
        return self.by.get(handle) or handle

    def name_for(self, handle):
        return self.by.get(handle)

    def search_handles(self, query):
        ql = query.strip().lower()
        emails, phones8 = set(), set()
        for name, (em, ph) in self.name_index.items():
            if ql and ql in name.lower():
                emails |= em
                phones8 |= ph
        return emails, phones8


def A(**kw):
    defaults = dict(limit=40, json=True, all=False, media=False, open=False,
                    force=False, dry_run=False, sms=False, imessage=False,
                    no_verify=True, from_=None, since=None, until=None,
                    scan=4000, identifier=None, text=None, query=None, prefix="")
    defaults.update(kw)
    return argparse.Namespace(**defaults)


def capture_json(fn, *a, **k):
    buf = io.StringIO()
    with redirect_stdout(buf):
        fn(*a, **k)
    return json.loads(buf.getvalue())


def capture_text(fn, *a, **k):
    buf = io.StringIO()
    with redirect_stdout(buf):
        fn(*a, **k)
    return buf.getvalue()


SCHEMA = """
CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT,
  display_name TEXT, service_name TEXT, guid TEXT,
  last_read_message_timestamp INTEGER DEFAULT 0, is_filtered INTEGER DEFAULT 0);
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
CREATE TABLE message (ROWID INTEGER PRIMARY KEY, date INTEGER, is_from_me INTEGER,
  is_read INTEGER DEFAULT 0, text TEXT, attributedBody BLOB,
  cache_has_attachments INTEGER DEFAULT 0, service TEXT, handle_id INTEGER,
  error INTEGER DEFAULT 0, is_sent INTEGER DEFAULT 0, is_delivered INTEGER DEFAULT 0);
CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT,
  transfer_name TEXT, mime_type TEXT, uti TEXT, total_bytes INTEGER);
CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
"""


def build_db():
    """A small but realistic fixture. Returns an open sqlite3 connection."""
    con = sqlite3.connect(":memory:")
    con.row_factory = sqlite3.Row
    con.executescript(SCHEMA)
    base = 1_780_000_000  # arbitrary recent unix time

    # handles
    con.executemany("INSERT INTO handle (ROWID, id) VALUES (?,?)", [
        (1, "+821011112222"),     # 홍길동 (phone)
        (2, "friend@example.com"),  # email contact
        (3, "+821099998888"),     # unknown spammer (filtered)
        (4, "+821055556666"),     # same person as handle 1 via SMS
    ])
    # chats
    con.executemany(
        "INSERT INTO chat (ROWID, chat_identifier, display_name, service_name, "
        "guid, last_read_message_timestamp, is_filtered) VALUES (?,?,?,?,?,?,?)", [
            (10, "+821011112222", None, "iMessage", "g10", cns(base + 50), 0),
            (20, "friend@example.com", "친구", "iMessage", "g20", cns(base + 10), 0),
            (30, "+821099998888", None, "SMS", "g30", 0, 1),  # filtered
            (40, "+821055556666", None, "SMS", "g40", cns(base + 5), 0),
        ])
    con.executemany(
        "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (?,?)",
        [(10, 1), (20, 2), (30, 3), (40, 4)])

    # messages: (rowid, chat, date, from_me, is_read, text, ab, hasatt, svc, handle)
    msgs = [
        # chat 10: m1 read, m2 unread (date>last_read), m3 from me
        (1, 10, base, 0, 1, None, ab("안녕하세요"), 0, "iMessage", 1),
        (2, 10, base + 100, 0, 0, None, ab("회의록 보냈어요"), 0, "iMessage", 1),
        (3, 10, base + 200, 1, 1, None, ab("네 확인했습니다 👍"), 0, "iMessage", None),
        # chat 20: an attachment message
        (4, 20, base + 60, 0, 0, None, ab("￼"), 1, "iMessage", 2),
        # chat 30 (filtered): unread spam
        (5, 30, base + 300, 0, 0, None, ab("(광고) 대출 가능합니다"), 0, "SMS", 3),
        # chat 40: same person via SMS
        (6, 40, base + 20, 0, 1, None, ab("문자도 와요"), 0, "SMS", 4),
    ]
    con.executemany(
        "INSERT INTO message (ROWID, date, is_from_me, is_read, text, "
        "attributedBody, cache_has_attachments, service, handle_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [(m[0], cns(m[2]), m[3], m[4], m[5], m[6], m[7], m[8], m[9]) for m in msgs])
    con.executemany("INSERT INTO chat_message_join (chat_id, message_id) VALUES (?,?)",
                    [(m[1], m[0]) for m in msgs])

    # attachment on message 4
    con.execute("INSERT INTO attachment (ROWID, filename, transfer_name, mime_type, "
                "uti, total_bytes) VALUES (1, ?, 'photo.jpg', 'image/jpeg', "
                "'public.jpeg', 204800)",
                ("~/Library/Messages/Attachments/aa/00/GUID/photo.jpg",))
    con.execute("INSERT INTO message_attachment_join (message_id, attachment_id) "
                "VALUES (4, 1)")
    con.commit()
    return con


# --------------------------------------------------------------------------
# pure-function tests
# --------------------------------------------------------------------------
class TestDecode(unittest.TestCase):
    def test_ascii(self):
        self.assertEqual(MSG.decode_attributed_body(ab("hello")), "hello")

    def test_korean(self):
        self.assertEqual(MSG.decode_attributed_body(ab("안녕하세요 반가워요")),
                         "안녕하세요 반가워요")

    def test_emoji(self):
        self.assertEqual(MSG.decode_attributed_body(ab("좋아요 👍🏼🎉")), "좋아요 👍🏼🎉")

    def test_long_over_127_bytes(self):
        # forces the 0x81 (int16) length prefix; Korean = 3 bytes/char
        s = "가" * 200
        self.assertEqual(MSG.decode_attributed_body(ab(s)), s)

    def test_no_marker_returns_none(self):
        self.assertIsNone(MSG.decode_attributed_body(b"\x04\x0bstreamtyped no string"))

    def test_empty(self):
        self.assertIsNone(MSG.decode_attributed_body(b""))
        self.assertIsNone(MSG.decode_attributed_body(None))


class TestDecodeMessage(unittest.TestCase):
    def test_prefers_plain_text(self):
        self.assertEqual(MSG.decode_message("plain", ab("fromblob")),
                         ("plain", False))

    def test_falls_back_to_blob(self):
        self.assertEqual(MSG.decode_message(None, ab("blobtext")),
                         ("blobtext", False))

    def test_cr_normalized(self):
        txt, _ = MSG.decode_message("a\r\nb\rc", None)
        self.assertEqual(txt, "a\nb\nc")

    def test_attachment_object_char(self):
        txt, att = MSG.decode_message(None, ab("￼"))
        self.assertEqual(txt, "")
        self.assertTrue(att)

    def test_empty(self):
        self.assertEqual(MSG.decode_message(None, None), ("", False))


class TestDates(unittest.TestCase):
    def test_nanoseconds_roundtrip(self):
        ns = MSG.parse_user_date("2026-06-26 14:03")
        self.assertEqual(MSG.fmt_dt(MSG.cocoa_to_local(ns)), "2026-06-26 14:03")

    def test_seconds_legacy_branch(self):
        # a small (seconds-era) value must NOT be divided by 1e9
        secs = 300_000_000  # ~2010 in cocoa seconds
        dt = MSG.cocoa_to_local(secs)
        self.assertEqual(dt.year, 2010)

    def test_zero_is_none(self):
        self.assertIsNone(MSG.cocoa_to_local(0))
        self.assertIsNone(MSG.cocoa_to_local(None))

    def test_parse_end_of_day(self):
        start = MSG.parse_user_date("2026-06-26")
        end = MSG.parse_user_date("2026-06-26", end=True)
        self.assertEqual(end - start, (86400 - 1) * 1_000_000_000)

    def test_parse_invalid(self):
        self.assertIsNone(MSG.parse_user_date("not-a-date"))
        self.assertIsNone(MSG.parse_user_date(""))


class TestNames(unittest.TestCase):
    def test_cjk_last_first(self):
        self.assertEqual(MSG.compose_name("길동", "홍", None, None), "홍길동")

    def test_latin_first_last(self):
        self.assertEqual(MSG.compose_name("John", "Doe", None, None), "John Doe")

    def test_nick_fallback(self):
        self.assertEqual(MSG.compose_name("", "", "버디", None), "버디")

    def test_org_fallback(self):
        self.assertEqual(MSG.compose_name(None, None, None, "삼성카드"), "삼성카드")

    def test_empty_none(self):
        self.assertIsNone(MSG.compose_name("", "", "", ""))

    def test_has_cjk(self):
        self.assertTrue(MSG._has_cjk("abc가"))
        self.assertFalse(MSG._has_cjk("abc 123"))

    def test_digits(self):
        self.assertEqual(MSG.digits("+82 10-1111-2222"), "821011112222")
        self.assertEqual(MSG.digits(None), "")


class TestMisc(unittest.TestCase):
    def test_human_size(self):
        self.assertEqual(MSG._human_size(0), "")
        self.assertEqual(MSG._human_size(512), "512 B")
        self.assertEqual(MSG._human_size(204800), "200 KB")

    def test_snippet_highlight(self):
        s = MSG._snippet_around("내일 회의 합시다", "회의")
        self.assertIn("«회의»", s)

    def test_snippet_edges_ellipsis(self):
        body = "x" * 50 + "타겟" + "y" * 50
        s = MSG._snippet_around(body, "타겟")
        self.assertTrue(s.startswith("…"))
        self.assertTrue(s.endswith("…"))
        self.assertIn("«타겟»", s)


# --------------------------------------------------------------------------
# DB-backed command tests
# --------------------------------------------------------------------------
class DBTest(unittest.TestCase):
    def setUp(self):
        self.con = build_db()
        self.c = FakeContacts(
            by_handle={"+821011112222": "홍길동", "+821055556666": "홍길동"})

    def tearDown(self):
        self.con.close()


class TestFindChats(DBTest):
    def test_email(self):
        ids, _ = MSG.find_chats(self.con, "friend@example.com", self.c)
        self.assertEqual(ids, [20])

    def test_phone_suffix(self):
        # typing only the local part still matches +8210...
        ids, _ = MSG.find_chats(self.con, "11112222", self.c)
        self.assertIn(10, ids)

    def test_chat_identifier_exact(self):
        ids, _ = MSG.find_chats(self.con, "+821011112222", self.c)
        self.assertIn(10, ids)

    def test_no_match(self):
        ids, _ = MSG.find_chats(self.con, "zzz-nobody", self.c)
        self.assertEqual(ids, [])


class TestUnread(DBTest):
    def test_default_excludes_filtered_and_read(self):
        out = capture_json(MSG.cmd_unread, self.con, A(), self.c)
        texts = [o["text"] for o in out]
        # message 2 (회의록) is the only unread in the main inbox
        self.assertIn("회의록 보냈어요", texts)
        # filtered spam (chat 30) hidden by default
        self.assertFalse(any("광고" in t for t in texts))
        # read message 1 not included
        self.assertFalse(any("안녕하세요" == t for t in texts))

    def test_all_includes_filtered(self):
        out = capture_json(MSG.cmd_unread, self.con, A(all=True), self.c)
        self.assertTrue(any("광고" in o["text"] for o in out))

    def test_attachment_unread_marked(self):
        out = capture_json(MSG.cmd_unread, self.con, A(), self.c)
        att = [o for o in out if o["has_attachment"]]
        self.assertTrue(att)  # message 4 (object-replacement char) counts


class TestSearch(DBTest):
    def test_finds_in_blob(self):
        out = capture_json(MSG.cmd_search, self.con, A(query="회의록"), self.c)
        self.assertEqual(len(out), 1)
        self.assertIn("회의록", out[0]["text"])

    def test_from_filter(self):
        out = capture_json(MSG.cmd_search, self.con,
                           A(query="문자", from_="friend@example.com"), self.c)
        self.assertEqual(out, [])  # '문자도 와요' is in chat 40, not friend

    def test_since_filter(self):
        # everything is recent; a future --since yields nothing
        out = capture_json(MSG.cmd_search, self.con,
                           A(query="안녕", since="2099-01-01"), self.c)
        self.assertEqual(out, [])

    def test_no_results(self):
        out = capture_json(MSG.cmd_search, self.con, A(query="없는단어xyz"), self.c)
        self.assertEqual(out, [])


class TestReadAttachments(DBTest):
    def test_attachments_resolved(self):
        out = capture_json(MSG.cmd_read, self.con,
                           A(identifier="friend@example.com", media=True), self.c)
        msg_with_att = [o for o in out if o["attachments"]]
        self.assertTrue(msg_with_att)
        a = msg_with_att[0]["attachments"][0]
        self.assertEqual(a["name"], "photo.jpg")
        self.assertEqual(a["mime"], "image/jpeg")
        self.assertTrue(a["path"].endswith("/photo.jpg"))
        self.assertFalse(a["path"].startswith("~"))  # expanduser applied

    def test_read_resolves_sender_name(self):
        out = capture_json(MSG.cmd_read, self.con,
                           A(identifier="+821011112222"), self.c)
        incoming = [o for o in out if not o["is_from_me"]]
        self.assertTrue(all(o["from"] == "홍길동" for o in incoming))


class TestResolveSendTarget(DBTest):
    def test_same_person_collapses_to_imessage(self):
        # handles 1 (iMessage) and 4 (SMS) both resolve to 홍길동
        tgt = MSG.resolve_send_target(self.con, "홍길동", self.c, None)
        # find_chats needs the name index to match by name:
        # fall back to a direct handle if name search isn't wired
        if tgt is None:
            self.skipTest("name search not exercised without name_index")
        self.assertNotIn("ambiguous", tgt)

    def test_phone_resolves(self):
        tgt = MSG.resolve_send_target(self.con, "+821011112222", self.c, None)
        self.assertEqual(tgt["handle"], "+821011112222")
        # existing 1:1 chat, no forced service → send into the chat, the
        # Messages app picks iMessage/RCS/SMS
        self.assertEqual(tgt["service"], "auto")
        self.assertTrue(tgt.get("chat_guid"))

    def test_auto_preview_does_not_claim_a_service(self):
        tgt = MSG.resolve_send_target(self.con, "+821011112222", self.c, None)
        out = capture_text(MSG._preview_target, tgt, "hi")
        self.assertIn("자동(메시지 앱 선택)", out)
        self.assertNotIn("iMessage", out)

    def test_new_target(self):
        tgt = MSG.resolve_send_target(self.con, "+821033334444", self.c, None)
        self.assertTrue(tgt.get("new"))
        self.assertEqual(tgt["service"], "iMessage")

    def test_force_sms(self):
        tgt = MSG.resolve_send_target(self.con, "+821011112222", self.c, "SMS")
        self.assertEqual(tgt["service"], "SMS")
        self.assertNotIn("chat_guid", tgt)   # forced → old buddy-of-service path
        tgt = MSG.resolve_send_target(self.con, "+821011112222", self.c, "iMessage")
        self.assertNotIn("chat_guid", tgt)

    def _add_plus86_twin(self):
        # a stray +86 SMS thread sharing 홍길동's local digits (issue #5)
        self.con.execute("INSERT INTO handle (ROWID, id) VALUES (5, '+861011112222')")
        self.con.execute(
            "INSERT INTO chat (ROWID, chat_identifier, display_name, service_name, "
            "guid) VALUES (50, '+861011112222', NULL, 'SMS', 'g50')")
        self.con.execute("INSERT INTO chat_handle_join VALUES (50, 5)")
        self.con.execute(
            "INSERT INTO message (ROWID, date, is_from_me, text, service, handle_id) "
            "VALUES (7, ?, 1, 'x', 'SMS', 5)", (cns(1_780_000_900),))
        self.con.execute("INSERT INTO chat_message_join VALUES (50, 7)")
        self.c.by.pop("+821011112222", None)  # unknown number: no contact name

    def test_e164_exact_handle_wins_over_suffix_twin(self):
        self._add_plus86_twin()
        tgt = MSG.resolve_send_target(self.con, "+821011112222", self.c, None)
        self.assertNotIn("ambiguous", tgt)
        self.assertEqual(tgt["handle"], "+821011112222")
        tgt = MSG.resolve_send_target(self.con, "+861011112222", self.c, None)
        self.assertEqual(tgt["handle"], "+861011112222")

    def test_plus_email_not_treated_as_e164(self):
        # an email like +8210...@x must not collapse onto the phone handle
        self.c.by.pop("+821011112222", None)
        self.con.execute("INSERT INTO handle (ROWID, id) VALUES (6, '+821011112222@example.com')")
        self.con.execute(
            "INSERT INTO chat (ROWID, chat_identifier, display_name, service_name, "
            "guid) VALUES (60, '+821011112222@example.com', NULL, 'iMessage', 'g60')")
        self.con.execute("INSERT INTO chat_handle_join VALUES (60, 6)")
        tgt = MSG.resolve_send_target(self.con, "+821011112222@example.com", self.c, None)
        self.assertNotEqual(tgt.get("handle"), "+821011112222")

    def test_local_number_still_ambiguous_with_suffix_twin(self):
        self._add_plus86_twin()
        tgt = MSG.resolve_send_target(self.con, "01011112222", self.c, None)
        self.assertIn("ambiguous", tgt)
        self.assertEqual(set(tgt["ambiguous"]), {"+821011112222", "+861011112222"})

    def test_self_target_flags_imessage(self):
        orig = os.environ.get("MSG_SELF")
        os.environ["MSG_SELF"] = "+821000000000"
        try:
            tgt = MSG.resolve_send_target(self.con, "me", self.c, None)
        finally:
            if orig is None:
                os.environ.pop("MSG_SELF", None)
            else:
                os.environ["MSG_SELF"] = orig
        self.assertTrue(tgt.get("self"))
        self.assertEqual(tgt["service"], "iMessage")
        self.assertEqual(tgt["handle"], "+821000000000")
        self.assertNotIn("chat_guid", tgt)   # self keeps the iMessage path

    def test_own_number_typed_out_is_self(self):
        # the self chat exists in chat.db, but Messages.app would pick SMS for
        # it (never delivers) — own number must take the self/iMessage path
        orig = os.environ.get("MSG_SELF")
        os.environ["MSG_SELF"] = "+821011112222"
        try:
            for q in ("+821011112222", "010-1111-2222", "홍길동"):
                tgt = MSG.resolve_send_target(self.con, q, self.c, None)
                self.assertTrue(tgt.get("self"), q)
                self.assertNotIn("chat_guid", tgt)
        finally:
            if orig is None:
                os.environ.pop("MSG_SELF", None)
            else:
                os.environ["MSG_SELF"] = orig


class TestSendAndVerify(unittest.TestCase):
    """_send_and_verify retry behavior: self → retry iMessage (never SMS),
    everyone else → SMS fallback for a failed auto-iMessage to a phone."""

    def setUp(self):
        self.calls = []            # services actually attempted, in order
        self._orig = {k: getattr(MSG, k) for k in
                      ("_max_message_rowid", "send_via_messages",
                       "_verify_sent", "_die", "time")}

        class _Died(Exception):
            pass
        self.Died = _Died

        MSG._max_message_rowid = lambda: 0
        MSG.time = types.SimpleNamespace(sleep=lambda *_: None)

        def fake_die(m):
            raise _Died(m)
        MSG._die = fake_die

    def tearDown(self):
        for k, v in self._orig.items():
            setattr(MSG, k, v)

    def _wire(self, verify_results):
        it = iter(verify_results)

        def fake_send(handle, text, service):
            self.calls.append(service)
            return True, "ok"

        def fake_verify(handle, text, since_rowid=0):
            return next(it)

        MSG.send_via_messages = fake_send
        MSG._verify_sent = fake_verify

    def _run(self, **kw):
        kw.setdefault("handle", "+821000000000")
        kw.setdefault("text", "hi")
        kw.setdefault("service", "iMessage")
        kw.setdefault("force_service", None)
        kw.setdefault("no_verify", False)
        return MSG._send_and_verify(**kw)

    def test_self_retries_imessage_then_succeeds(self):
        self._wire([("error", "22"), ("ok", None)])
        out = capture_text(lambda: self._run(is_self=True))
        self.assertEqual(self.calls, ["iMessage", "iMessage"])
        self.assertNotIn("SMS", self.calls)
        self.assertIn("확인됨", out)

    def test_self_never_falls_back_to_sms(self):
        self._wire([("error", "22")] * (MSG._SELF_RETRY_LIMIT + 1))
        with self.assertRaises(self.Died):
            capture_text(lambda: self._run(is_self=True))
        self.assertNotIn("SMS", self.calls)
        # 1 initial attempt + _SELF_RETRY_LIMIT retries, all iMessage
        self.assertEqual(self.calls,
                         ["iMessage"] * (MSG._SELF_RETRY_LIMIT + 1))

    def test_nonself_imessage_falls_back_to_sms(self):
        self._wire([("error", "22"), ("ok", None)])
        out = capture_text(lambda: self._run(is_self=False))
        self.assertEqual(self.calls, ["iMessage", "SMS"])
        self.assertIn("확인됨", out)


class TestSendViaChat(unittest.TestCase):
    """Existing chat path: report recorded service/delivery, fail on error,
    never resend or fall back."""

    def setUp(self):
        self.calls = []
        self._orig = {k: getattr(MSG, k) for k in
                      ("_max_message_rowid", "send_via_chat", "send_via_messages",
                       "_verify_sent", "_die")}

        class _Died(Exception):
            pass
        self.Died = _Died
        MSG._max_message_rowid = lambda: 0

        def fake_die(m):
            raise _Died(m)
        MSG._die = fake_die

        def fake_chat(guid, text):
            self.calls.append(("chat", guid))
            return True, "ok"

        def fake_buddy(handle, text, service):
            self.calls.append(("buddy", service))
            return True, "ok"
        MSG.send_via_chat = fake_chat
        MSG.send_via_messages = fake_buddy

    def tearDown(self):
        for k, v in self._orig.items():
            setattr(MSG, k, v)

    def _run(self, verify):
        MSG._verify_sent = lambda *a, **k: verify
        return MSG._send_via_chat_and_verify("+821011112222", "any;-;+821011112222",
                                             "hi", False)

    def test_reports_recorded_service_and_delivery(self):
        out = capture_text(lambda: self._run(
            ("ok", None, {"service": "RCS", "delivered": True})))
        self.assertIn("RCS", out)
        self.assertIn("전달됨", out)
        self.assertEqual(self.calls, [("chat", "any;-;+821011112222")])

    def test_error_fails_without_resend_or_fallback(self):
        with self.assertRaises(self.Died) as cm:
            capture_text(lambda: self._run(
                ("error", 22, {"service": "iMessage", "delivered": False})))
        self.assertIn("아이폰에서 보내세요", str(cm.exception))
        self.assertIn("iMessage", str(cm.exception))
        self.assertEqual(self.calls, [("chat", "any;-;+821011112222")])

    def test_imessage_undelivered_after_wait_fails(self):
        waited = []
        orig = MSG._wait_delivered
        MSG._wait_delivered = lambda rowid, timeout=None: waited.append(rowid) or False
        try:
            with self.assertRaises(self.Died) as cm:
                capture_text(lambda: self._run(
                    ("ok", None, {"service": "iMessage", "delivered": False, "rowid": 9})))
        finally:
            MSG._wait_delivered = orig
        self.assertEqual(waited, [9])
        self.assertIn("iMessage 보냄, 전달 안 됨", str(cm.exception))
        self.assertEqual(self.calls, [("chat", "any;-;+821011112222")])  # no resend

    def test_imessage_delivered_within_wait_succeeds(self):
        orig = MSG._wait_delivered
        MSG._wait_delivered = lambda rowid, timeout=None: True
        try:
            out = capture_text(lambda: self._run(
                ("ok", None, {"service": "iMessage", "delivered": False, "rowid": 9})))
        finally:
            MSG._wait_delivered = orig
        self.assertIn("iMessage", out)
        self.assertIn("전달됨", out)

    def test_no_verify_does_not_wait(self):
        orig = MSG._wait_delivered
        MSG._wait_delivered = lambda *a, **k: self.fail("waited with --no-verify")
        MSG._verify_sent = lambda *a, **k: self.fail("verified with --no-verify")
        try:
            out = capture_text(lambda: MSG._send_via_chat_and_verify(
                "+821011112222", "any;-;+821011112222", "hi", True))
        finally:
            MSG._wait_delivered = orig
        self.assertIn("검증 생략", out)

    def test_wait_delivered_polls_until_timeout(self):
        # file-backed db: undelivered row → False after timeout; then flip → True
        import sqlite3 as _sq
        d = tempfile.mkdtemp()
        path = os.path.join(d, "chat.db")
        con = _sq.connect(path)
        con.execute("CREATE TABLE message (ROWID INTEGER PRIMARY KEY, is_delivered INTEGER)")
        con.execute("INSERT INTO message VALUES (9, 0)")
        con.commit()
        orig_db, orig_time = MSG.DB_PATH, MSG.time
        MSG.DB_PATH = path
        clock = [0.0]
        MSG.time = types.SimpleNamespace(time=lambda: clock[0],
                                         sleep=lambda s: clock.__setitem__(0, clock[0] + s))
        try:
            self.assertFalse(MSG._wait_delivered(9, timeout=5))
            con.execute("UPDATE message SET is_delivered = 1 WHERE ROWID = 9")
            con.commit()
            self.assertTrue(MSG._wait_delivered(9, timeout=5))
        finally:
            MSG.DB_PATH, MSG.time = orig_db, orig_time
            con.close()
            shutil.rmtree(d, ignore_errors=True)

    def test_sent_but_not_delivered_is_flagged(self):
        out = capture_text(lambda: self._run(
            ("ok", None, {"service": "SMS", "delivered": False})))
        self.assertIn("전달 미확인", out)


class TestDraftCompose(unittest.TestCase):
    def test_archived_attributed_string_roundtrip(self):
        import plistlib
        blob = MSG._archived_attributed_string("안녕 👋\n둘째 줄")
        inner = plistlib.loads(blob)
        self.assertEqual(inner["$archiver"], "NSKeyedArchiver")
        self.assertEqual(inner["$objects"][2]["NS.string"], "안녕 👋\n둘째 줄")
        self.assertEqual(inner["$objects"][6]["$classname"],
                         "NSMutableAttributedString")

    def test_compose_strips_comment_lines(self):
        def fake_run(cmd, *a, **k):
            with open(cmd[-1], "w", encoding="utf-8") as f:
                f.write("실제 본문\n# 주석은 무시\n둘째 본문\n")
        orig = MSG.subprocess.run
        MSG.subprocess.run = fake_run
        try:
            body = MSG._compose_in_editor("")
        finally:
            MSG.subprocess.run = orig
        self.assertEqual(body, "실제 본문\n둘째 본문")


class TestWatch(unittest.TestCase):
    """`msg watch` against a file-backed synthetic chat.db (DB_PATH patched).
    Messages are injected from inside the patched sleep, i.e. mid-watch."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="msgtest-")
        self.db = os.path.join(self.tmp, "chat.db")
        mem = build_db()
        disk = sqlite3.connect(self.db)
        mem.backup(disk)
        disk.close()
        mem.close()
        self._orig_path = MSG.DB_PATH
        MSG.DB_PATH = self.db
        self.c = FakeContacts(
            by_handle={"+821011112222": "홍길동", "+821055556666": "홍길동"})
        self.next_rowid = 100

    def tearDown(self):
        MSG.DB_PATH = self._orig_path
        import shutil
        shutil.rmtree(self.tmp, ignore_errors=True)

    def add(self, chat_id, handle_id, text, from_me=0):
        con = sqlite3.connect(self.db)
        rid = self.next_rowid
        self.next_rowid += 1
        con.execute(
            "INSERT INTO message (ROWID, date, is_from_me, text, attributedBody, "
            "service, handle_id) VALUES (?, ?, ?, NULL, ?, 'iMessage', ?)",
            (rid, cns(1_790_000_000 + rid), from_me, ab(text), handle_id))
        con.execute("INSERT INTO chat_message_join VALUES (?, ?)", (chat_id, rid))
        con.commit()
        con.close()

    def run_watch(self, injections=(), **kw):
        """Run cmd_watch; each sleep call pops one injection (a callable).
        Returns (exit_code, stdout)."""
        queue = list(injections)

        def fake_sleep(_s):
            if queue:
                queue.pop(0)()

        args = argparse.Namespace(**{**dict(
            identifier=None, any=False, all=False, timeout="5s",
            interval="1s", from_them_only=False, json=True), **kw})
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(MSG.time, "sleep", side_effect=fake_sleep), \
                redirect_stdout(out), redirect_stderr(err):
            code = MSG.cmd_watch(args, self.c)
        return code, out.getvalue()

    def test_arrival_prints_and_exits_0(self):
        code, out = self.run_watch(
            [lambda: self.add(10, 1, "답장 드립니다")], identifier="+821011112222")
        self.assertEqual(code, 0)
        hits = json.loads(out)
        self.assertEqual([h["text"] for h in hits], ["답장 드립니다"])
        self.assertEqual(hits[0]["from"], "홍길동")
        self.assertEqual(hits[0]["handle"], "+821011112222")

    def test_plus82_with_only_foreign_twin_watches_new_handle(self):
        # resolves to the typed +82 handle; a reply on the +86 twin is ignored
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO handle (ROWID, id) VALUES (7, '+861077778888')")
        con.execute("INSERT INTO chat (ROWID, chat_identifier, service_name, guid) "
                    "VALUES (70, '+861077778888', 'SMS', 'g70')")
        con.execute("INSERT INTO chat_handle_join VALUES (70, 7)")
        con.commit()
        con.close()
        code, _ = self.run_watch([lambda: self.add(70, 7, "쌍둥이 답장")],
                                 identifier="+821077778888", timeout="0.05s")
        self.assertEqual(code, MSG.WATCH_TIMEOUT)
    def test_existing_messages_are_not_new(self):
        # rows already in the DB (incl. unread ones) predate the baseline
        code, _ = self.run_watch(identifier="+821011112222", timeout="0.05s",
                                 interval="0.01s")
        self.assertEqual(code, 2)

    def test_ignores_own_and_other_senders_until_target_replies(self):
        code, out = self.run_watch([
            lambda: self.add(10, None, "제가 보낸 것", from_me=1),
            lambda: self.add(20, 2, "다른 사람"),
            lambda: self.add(10, 1, "진짜 답장"),
        ], identifier="홍길동")
        self.assertEqual(code, 0)
        self.assertEqual([h["text"] for h in json.loads(out)], ["진짜 답장"])

    def test_same_person_other_handle_counts(self):
        code, out = self.run_watch(
            [lambda: self.add(40, 4, "문자로 답장")], identifier="+821011112222")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)[0]["handle"], "+821055556666")

    def test_timeout_exits_2(self):
        code, out = self.run_watch(
            [lambda: self.add(20, 2, "다른 사람")], identifier="+821011112222",
            timeout="0.05s", interval="0.01s")
        self.assertEqual(code, 2)
        self.assertEqual(out, "")

    def test_unresolved_exits_1(self):
        code, _ = self.run_watch(identifier="없는사람")
        self.assertEqual(code, 1)

    def test_ambiguous_exits_1_without_prompt(self):
        # "821" substring-matches two different people's phone chats
        code, _ = self.run_watch(identifier="821")
        self.assertEqual(code, 1)

    def test_identifier_xor_any(self):
        self.assertEqual(self.run_watch()[0], 1)
        self.assertEqual(self.run_watch(identifier="홍길동", any=True)[0], 1)

    def test_bad_duration_exits_1(self):
        self.assertEqual(self.run_watch(identifier="홍길동", timeout="soon")[0], 1)

    def test_any_skips_filtered_unless_all(self):
        spam = lambda: self.add(30, 3, "(광고) 대출")
        code, _ = self.run_watch([spam], any=True, timeout="0.05s", interval="0.01s")
        self.assertEqual(code, 2)
        code, out = self.run_watch([spam], any=True, all=True)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)[0]["chat"], "+821099998888")

    def test_any_fires_on_any_incoming(self):
        code, out = self.run_watch([lambda: self.add(20, 2, "안녕")], any=True)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)[0]["from"], "friend@example.com")

    def test_text_output(self):
        code, out = self.run_watch(
            [lambda: self.add(10, 1, "확인했어요")], identifier="홍길동", json=False)
        self.assertEqual(code, 0)
        self.assertIn("새 메시지 1건", out)
        self.assertIn("홍길동: 확인했어요", out)


class TestWatchHelpers(unittest.TestCase):
    def test_parse_duration(self):
        P = MSG.parse_duration
        self.assertEqual(P("90"), 90)
        self.assertEqual(P("30s"), 30)
        self.assertEqual(P("15m"), 900)
        self.assertEqual(P("4h"), 14400)
        self.assertEqual(P("0.5s"), 0.5)
        with self.assertRaises(ValueError):
            P("4 hours")

    def test_matcher_e164_exact_not_suffix_twin(self):
        # #5: a +86 handle sharing the local digits must not fire a +82 watch
        m = MSG._watch_matcher("+821011112222", FakeContacts())
        self.assertTrue(m("+821011112222"))
        self.assertFalse(m("+861011112222"))
        self.assertFalse(m("+821011112222@example.com"))

    def test_matcher_contact_fallback_keeps_country_code(self):
        # real Contacts.name_for resolves phones by last 8 digits — the +86 twin
        # of either of the person's numbers must not pass via the name fallback
        class Suffix8(FakeContacts):
            def name_for(self, handle):
                d = MSG.digits(handle or "")
                return {"11112222": "홍길동", "55556666": "홍길동"}.get(d[-8:])
        m = MSG._watch_matcher("+821011112222", Suffix8())
        self.assertTrue(m("+821011112222"))
        self.assertTrue(m("+821055556666"))   # same person, other number
        self.assertFalse(m("+861011112222"))
        self.assertFalse(m("+861055556666"))

    def test_matcher_local_number_uses_suffix(self):
        m = MSG._watch_matcher("010-1111-2222", FakeContacts())
        self.assertTrue(m("+821011112222"))
        self.assertFalse(m("+821099998888"))

    def test_matcher_domestic_handle_rejects_foreign_twin(self):
        # a stored 010… handle (= +82) must not accept the +86 twin's reply
        m = MSG._watch_matcher("01077778888", FakeContacts())
        self.assertTrue(m("01077778888"))
        self.assertTrue(m("+821077778888"))
        self.assertFalse(m("+861077778888"))

    def test_matcher_email_case_insensitive(self):
        m = MSG._watch_matcher("Friend@Example.com", FakeContacts())
        self.assertTrue(m("friend@example.com"))
        self.assertFalse(m("other@example.com"))
        self.assertFalse(m(None))


# --------------------------------------------------------------------------
# international-number guard (block non-+82 phone handles unless allowed)
# --------------------------------------------------------------------------
class TestIntlCountry(unittest.TestCase):
    def test_china(self):
        self.assertEqual(MSG.intl_country("+8613800000000"), ("86", "중국"))

    def test_longest_prefix(self):
        self.assertEqual(MSG.intl_country("+85291234567"), ("852", "홍콩"))
        self.assertEqual(MSG.intl_country("+14155550100"), ("1", "미국/캐나다"))

    def test_domestic_and_email_are_not_intl(self):
        for h in ("+821011112222", "01011112222", "010-1111-2222",
                  "+861011112222@example.com", "friend@example.com", ""):
            self.assertIsNone(MSG.intl_country(h), h)

    def test_00_prefix(self):
        self.assertEqual(MSG.intl_country("008613800000000"), ("86", "중국"))


class TestIntlGuard(DBTest):
    def _resolve(self, ident, allow):
        err = io.StringIO()
        from contextlib import redirect_stderr
        with redirect_stderr(err):
            try:
                tgt = MSG._resolve_or_die(self.con, self.c, ident, None,
                                          interactive=False, allow_intl=allow)
                return tgt, err.getvalue()
            except SystemExit as e:
                return e, err.getvalue()

    def _add_plus86_only(self):
        # a +86 thread whose +82 counterpart does not exist in chat.db
        self.con.execute("INSERT INTO handle (ROWID, id) VALUES (7, '+861077778888')")
        self.con.execute(
            "INSERT INTO chat (ROWID, chat_identifier, display_name, service_name, "
            "guid) VALUES (70, '+861077778888', NULL, 'SMS', 'g70')")
        self.con.execute("INSERT INTO chat_handle_join VALUES (70, 7)")

    def test_blocks_foreign_number_by_default(self):
        res, err = self._resolve("+8613912345678", False)
        self.assertIsInstance(res, SystemExit)
        self.assertNotEqual(res.code, 0)
        self.assertIn("+86 중국", err)
        self.assertIn("--allow-intl", err)
        self.assertIn("allow_international", err)

    def test_allow_flag_passes_with_preview_warning(self):
        tgt, _ = self._resolve("+8613912345678", True)
        self.assertEqual(tgt["handle"], "+8613912345678")
        self.assertEqual(tgt["intl"], ("86", "중국"))
        out = capture_text(MSG._preview_target, tgt, "hi")
        self.assertIn("국외 번호(+86 중국)", out)

    def test_domestic_number_not_blocked(self):
        tgt, _ = self._resolve("+821011112222", False)
        self.assertEqual(tgt["handle"], "+821011112222")
        self.assertNotIn("intl", tgt)
        tgt, _ = self._resolve("01033334444", False)   # new domestic target
        self.assertNotIn("intl", tgt)

    def test_local_input_with_only_foreign_twin_becomes_new_plus82(self):
        self._add_plus86_only()
        tgt, _ = self._resolve("01077778888", False)
        self.assertEqual(tgt["handle"], "+821077778888")
        self.assertTrue(tgt["new"])
        self.assertNotIn("intl", tgt)
        self.assertEqual(tgt["ignored_twins"], ["+861077778888"])
        out = capture_text(MSG._preview_target, tgt, "hi")
        self.assertIn("새 대화", out)
        self.assertIn("+861077778888 대화는 무시함", out)
    def test_plus82_with_only_foreign_twin_becomes_new_conversation(self):
        self._add_plus86_only()
        for allow in (False, True):
            tgt, _ = self._resolve("+821077778888", allow)
            self.assertEqual(tgt["handle"], "+821077778888", allow)
            self.assertTrue(tgt["new"])
            self.assertEqual(tgt["ignored_twins"], ["+861077778888"])
    def test_explicit_foreign_input_still_hits_its_own_thread(self):
        # typing the +86 number itself resolves to that thread → guard applies
        self._add_plus86_only()
        res, err = self._resolve("+861077778888", False)
        self.assertIsInstance(res, SystemExit)
        self.assertIn("+86 중국", err)
        tgt, _ = self._resolve("+861077778888", True)
        self.assertEqual(tgt["handle"], "+861077778888")
        self.assertFalse(tgt["new"])
    def test_exact_domestic_handle_still_counts_as_exact(self):
        # a handle stored in domestic form (010…) equals +8210… input
        self.con.execute("INSERT INTO handle (ROWID, id) VALUES (8, '01022223333')")
        self.con.execute(
            "INSERT INTO chat (ROWID, chat_identifier, display_name, service_name, "
            "guid) VALUES (80, '01022223333', NULL, 'SMS', 'g80')")
        self.con.execute("INSERT INTO chat_handle_join VALUES (80, 8)")
        tgt = MSG.resolve_send_target(self.con, "+821022223333", self.c, None)
        self.assertEqual(tgt["handle"], "01022223333")

    def test_email_not_blocked(self):
        tgt, _ = self._resolve("friend@example.com", False)
        self.assertEqual(tgt["handle"], "friend@example.com")
        self.assertNotIn("intl", tgt)

    def test_self_not_blocked(self):
        orig = os.environ.get("MSG_SELF")
        os.environ["MSG_SELF"] = "+8613912345678"   # even a foreign self number
        try:
            tgt, _ = self._resolve("me", False)
        finally:
            if orig is None:
                os.environ.pop("MSG_SELF", None)
            else:
                os.environ["MSG_SELF"] = orig
        self.assertTrue(tgt.get("self"))
        self.assertNotIn("intl", tgt)

    def test_draft_path_has_no_guard(self):
        tgt, _ = self._resolve("+8613912345678", None)
        self.assertNotIn("intl", tgt)


class TestSendFlags(unittest.TestCase):
    def setUp(self):
        import sys
        sys.path.insert(0, os.path.join(HERE, ".."))
        import mcp_server
        self.mcp = mcp_server

    def test_allow_international_maps_to_flag(self):
        self.assertEqual(self.mcp._send_flags({"allow_international": True}),
                         ["--allow-intl"])
        self.assertEqual(self.mcp._send_flags({"service": "sms"}), ["--sms"])
        self.assertEqual(self.mcp._send_flags({"allow_international": "yes"}), [])

    def test_schema_exposes_allow_international(self):
        tool = [t for t in self.mcp.TOOLS if t["name"] == "messages_send"][0]
        self.assertIn("allow_international", tool["inputSchema"]["properties"])


class TestDbPaths(unittest.TestCase):
    def test_db_paths_resolve_expected_locations(self):
        home = os.path.expanduser("~")
        self.assertEqual(
            MSG.DB_PATH,
            os.path.join(home, "Library", "Messages", "chat.db"),
        )
        self.assertEqual(
            MSG.ADDRESSBOOK_GLOB,
            os.path.join(
                home, "Library", "Application Support", "AddressBook",
                "**", "AddressBook-v22.abcddb",
            ),
        )

    def test_source_avoids_literal_db_tilde_paths(self):
        src_path = os.path.join(HERE, "..", "msg")
        with open(src_path, encoding="utf-8") as f:
            src = f.read()
        self.assertNotIn("~/Library/Messages/chat.db", src)
        self.assertNotIn("~/Library/Application Support/AddressBook/", src)


if __name__ == "__main__":
    unittest.main(verbosity=2)
