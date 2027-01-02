"""Synthetic isolated unit, adversarial, identity, time, and stress tests for sender_evidence."""

from __future__ import annotations

import ast
import io
import pathlib
import random
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import FrozenInstanceError

import sender_evidence as se
from sender_evidence import Resolution, Signal, resolve

VALID_ROUTES = frozenset({"archive", "avatar", "catchup", "notification", "screen", "sidebar"})
BASE_MS = 1_750_000_000_000
MINUTE = 60_000
HOUR = 3_600_000


def sig(
    key: str,
    *,
    room: str = "test-mac|group_alpha",
    channel: str = "screen",
    at: int = BASE_MS,
    text: str = "周三下午三点在三楼评审支付接口方案",
    actor: str = "",
    avatar: str = "",
    end: int = 0,
    truncated: bool = False,
    blocked: bool = False,
) -> Signal:
    return Signal(
        key=key,
        room=room,
        channel=channel,
        at=at,
        text=text,
        actor=actor,
        avatar=avatar,
        end=end,
        truncated=truncated,
        blocked=blocked,
    )


class ContractAndPrivacyTests(unittest.TestCase):
    def test_dataclasses_are_frozen_and_hide_fields_in_repr(self) -> None:
        s = sig("raw_secret_key_1", room="dev|secret_room", actor="AliceSecret", avatar="av_hash_99", text="机密测试正文内容")
        r = Resolution(
            state="inferred",
            name="AliceSecret",
            routes=("notification",),
            evidence=("raw_secret_key_1",),
            reason="text_match",
        )
        for token in ("raw_secret_key_1", "secret_room", "AliceSecret", "av_hash_99", "机密测试正文内容"):
            self.assertNotIn(token, repr(s))
            self.assertNotIn(token, str(s))
        for token in ("AliceSecret", "raw_secret_key_1", "notification", "inferred"):
            self.assertNotIn(token, repr(r))
            self.assertNotIn(token, str(r))
        with self.assertRaises(FrozenInstanceError):
            s.actor = "Bob"  # type: ignore[misc]
        with self.assertRaises(FrozenInstanceError):
            r.name = "Bob"  # type: ignore[misc]

    def test_no_stdout_or_stderr_and_order_independent_determinism(self) -> None:
        items = [
            sig("a1", channel="screen", at=BASE_MS + 10_000, text="第一条确认锚点消息用于头像学习", actor="Alice", avatar="av_a"),
            sig("a2", channel="screen", at=BASE_MS + 20_000, text="第二条确认锚点消息用于头像学习", actor="Alice", avatar="av_a"),
            sig("u_old", channel="screen", at=BASE_MS - 3 * HOUR, text="早上同步的接口文档已经放到目录里", actor="", avatar="av_a"),
            sig("u_notif", channel="screen", at=BASE_MS + 35_000, text="测试环境的回滚脚本已经校验完毕", actor=""),
            sig("n1", channel="notification", at=BASE_MS + 30_000, text="测试环境的回滚脚本已经校验完毕", actor="Bob"),
            sig("c1", channel="catchup", at=BASE_MS + 30_500, text="测试环境的回滚脚本已经校验完毕", actor="Bob"),
            sig("u_sb", channel="screen", at=BASE_MS + 65_000, text="版本发布清单已同步至共享表格", actor=""),
            sig("sb1", channel="sidebar", at=BASE_MS + 60_000, end=BASE_MS + 120_000, text="版本发布清单已同步至共享表格", actor="Carol"),
        ]
        out_buf = io.StringIO()
        err_buf = io.StringIO()
        with redirect_stdout(out_buf), redirect_stderr(err_buf):
            baseline = resolve(items)
        self.assertEqual(out_buf.getvalue(), "")
        self.assertEqual(err_buf.getvalue(), "")

        rng = random.Random(20270102)
        for _ in range(5):
            shuffled = list(items)
            rng.shuffle(shuffled)
            self.assertEqual(resolve(shuffled), baseline)
        self.assertEqual(resolve(list(reversed(items))), baseline)

    def test_unknown_results_never_carry_names_routes_or_evidence(self) -> None:
        items = [
            sig("blk_dir", channel="notification", actor="Alice", blocked=True),
            sig("rec_dir", channel="screen", actor="Alice", text="Alice 撤回了一条消息"),
            sig("sec_dir", channel="archive", actor="Alice", text="登录验证码 649201，五分钟内有效"),
            sig("trunc_dir", channel="screen", actor="Alice", text="方案已经确认完成", truncated=True),
            sig("res_dir", channel="screen", actor="群主", text="请大家准时参加下午例会"),
            sig("sb_dir", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE, actor="Alice"),
            sig("unk_notif", channel="notification", actor="", text="测试环境已经重启并恢复访问"),
            sig("unk_none", channel="screen", actor="", text="没有任何外部证据的独立发言内容"),
        ]
        res = resolve(items)
        self.assertEqual(set(res.keys()), {x.key for x in items})
        for key, item in res.items():
            self.assertEqual(item.state, "unknown", key)
            self.assertEqual(item.name, "", key)
            self.assertEqual(item.routes, (), key)
            self.assertEqual(item.evidence, (), key)
            self.assertTrue(bool(item.reason), key)

    def test_python39_syntax_and_zero_io_imports(self) -> None:
        mod_path = pathlib.Path(se.__file__)
        source_text = mod_path.read_text(encoding="utf-8")
        tree = ast.parse(source_text, filename=str(mod_path), feature_version=(3, 9))
        imported: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    imported.add(alias.name.split(".")[0])
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported.add(node.module.split(".")[0])
        forbidden = {
            "os", "sys", "io", "pathlib", "sqlite3", "logging", "time", "datetime",
            "socket", "subprocess", "urllib", "http", "shutil", "tempfile", "context_hub",
        }
        self.assertTrue(imported.isdisjoint(forbidden), f"Unexpected imports: {imported & forbidden}")
        test_path = pathlib.Path(__file__)
        ast.parse(test_path.read_text(encoding="utf-8"), filename=str(test_path), feature_version=(3, 9))


class DirectConfirmationAndExclusionTests(unittest.TestCase):
    def test_confirmed_only_for_direct_actors_on_non_sidebar_channels(self) -> None:
        items = [
            sig("s1", channel="screen", actor="Alice", text="好的"),
            sig("n1", channel="notification", actor="Bob", text="收到"),
            sig("c1", channel="catchup", actor="Carol", text="明天三点开会讨论架构"),
            sig("ar1", channel="archive", actor="Dave", text="已上传压测报告到共享盘"),
            sig("sb1", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE, actor="Eve", text="方案文档已经提交评审"),
        ]
        res = resolve(items)
        for key, expected_name, expected_ch in (
            ("s1", "Alice", "screen"),
            ("n1", "Bob", "notification"),
            ("c1", "Carol", "catchup"),
            ("ar1", "Dave", "archive"),
        ):
            r = res[key]
            self.assertEqual(r.state, "confirmed")
            self.assertEqual(r.name, expected_name)
            self.assertEqual(r.routes, (expected_ch,))
            self.assertEqual(r.evidence, (key,))
        self.assertEqual(res["sb1"].state, "unknown")
        self.assertEqual(res["sb1"].name, "")

    def test_unknown_non_screen_channels_are_never_inferred(self) -> None:
        items = [
            sig("n_unk", channel="notification", at=BASE_MS, actor="", text="本周发布评审会议改在周四上午十点"),
            sig("c_unk", channel="catchup", at=BASE_MS, actor="", text="本周发布评审会议改在周四上午十点"),
            sig("a_unk", channel="archive", at=BASE_MS, actor="", text="本周发布评审会议改在周四上午十点"),
            sig("s_dir", channel="screen", at=BASE_MS, actor="Alice", text="本周发布评审会议改在周四上午十点"),
        ]
        res = resolve(items)
        self.assertEqual(res["s_dir"].state, "confirmed")
        for key in ("n_unk", "c_unk", "a_unk"):
            self.assertEqual(res[key].state, "unknown", key)
            self.assertEqual(res[key].name, "", key)

    def test_reserved_self_peer_and_role_actors_excluded(self) -> None:
        reserved_names = [
            "self", "SELF", "ＳＥＬＦ", "s\u200belf", "me", "我", "自己", "本人",
            "peer", "Peer", "p\u200beer", "对方", "unknown", "未知",
            "群主", "管理员", "群管理员", "owner", "Group Owner", "admin",
            "Administrator", "moderator", "system", "系统消息", "微信团队",
            "文件传输助手", "[草稿]", "123456", "   ",
        ]
        items = [
            sig(f"r_{idx}", channel="screen", at=BASE_MS + idx * 1000, actor=name, avatar="av_res",
                text=f"第{idx}条测试消息包含足够丰富的中文正文")
            for idx, name in enumerate(reserved_names)
        ]
        items.append(sig("u_peer", channel="screen", at=BASE_MS + 90_000, actor="peer",
                         text="周三下午三点评审支付方案"))
        items.append(sig("n_real", channel="notification", at=BASE_MS + 90_000, actor="Alice",
                         text="周三下午三点评审支付方案"))
        items.append(sig("u_av", channel="screen", at=BASE_MS + 95_000, actor="", avatar="av_res",
                         text="不应该被保留角色学习头像的目标消息"))
        res = resolve(items)
        for idx, name in enumerate(reserved_names):
            self.assertEqual(res[f"r_{idx}"].state, "unknown", name)
            self.assertEqual(res[f"r_{idx}"].name, "", name)
        self.assertEqual(res["u_peer"].state, "unknown")
        self.assertEqual(res["u_av"].state, "unknown")

    def test_recalled_signals_excluded_and_cannot_teach_avatar(self) -> None:
        recalls = [
            "Alice 撤回了一条消息",
            "你撤回了一条消息",
            "Alice recalled a message",
            "消息已撤回",
            "<sysmsg type='revokemsg'><revokemsg><replacemsg>撤回了一条消息</replacemsg></revokemsg></sysmsg>",
        ]
        items = [
            sig(f"rec_{i}", channel="screen", at=BASE_MS + i * 1000, actor="Alice", avatar="av_rec", text=t)
            for i, t in enumerate(recalls)
        ]
        items.append(sig("u_target", channel="screen", at=BASE_MS + 10_000, actor="", avatar="av_rec",
                         text="正常业务消息不应通过撤回记录推断发送人"))
        res = resolve(items)
        for i in range(len(recalls)):
            self.assertEqual(res[f"rec_{i}"].state, "unknown")
            self.assertEqual(res[f"rec_{i}"].reason, "recalled")
        self.assertEqual(res["u_target"].state, "unknown")

    def test_secrets_excluded_while_ordinary_technical_text_allowed(self) -> None:
        secret_texts = [
            "登录验证码 649201，5分钟内有效",
            "Your code is 435712",
            "2FA 221 999",
            "MFA: 311026",
            "123456 is your access code",
            "password: Abc123456789!",
            "API_token=simulated-secret-val",
            "max_token=123456abc",
            "临时口令 834927 请尽快使用",
            "授权码 035921 仅限本人使用",
            "https://user:secretpass@internal.example.test/api",
            "https://example.test/callback?access_token=abcdef123456",
            "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123def456",
            "sk-proj-1234567890abcdef12345678",
            "ghp_1234567890abcdefghijklmnopqr",
            "-----BEGIN RSA PRIVATE KEY-----",
            "验\u200b证码 654321 请勿转发",
            "654321",
        ]
        items = []
        for i, text in enumerate(secret_texts):
            items.append(sig(f"sec_n_{i}", channel="notification", at=BASE_MS + i * 1000, actor="Alice", text=text))
            items.append(sig(f"sec_u_{i}", channel="screen", at=BASE_MS + i * 1000 + 500, actor="", text=text))
        items.append(sig("sec_actor", channel="screen", at=BASE_MS + 90_000, actor="token=secret_12345",
                         text="正常技术讨论不应该通过含密钥昵称确认"))

        benign_texts = [
            "排查 error code 4004 的原因已经定位",
            "邮编 zip code 94107 的寄件地址已更新",
            "请开启 2FA 保护账号以防异常登录",
            "讨论 MFA 和 SSO 方案的接入时间表",
            "模型配置 max_token: 4096 已验证通过",
            "prompt_token=1200 延迟很低符合预期",
            "商品 barcode 8901234 已扫描入库完成",
        ]
        for i, text in enumerate(benign_texts):
            at = BASE_MS + 200_000 + i * 1000
            items.append(sig(f"ok_n_{i}", channel="notification", at=at, actor="Alice", text=text))
            items.append(sig(f"ok_u_{i}", channel="screen", at=at + 500, actor="", text=text))

        res = resolve(items)
        for i, text in enumerate(secret_texts):
            self.assertEqual(res[f"sec_n_{i}"].state, "unknown", text)
            self.assertEqual(res[f"sec_n_{i}"].reason, "secret", text)
            self.assertEqual(res[f"sec_u_{i}"].state, "unknown", text)
            self.assertEqual(res[f"sec_u_{i}"].reason, "secret", text)
        self.assertEqual(res["sec_actor"].state, "unknown")
        self.assertEqual(res["sec_actor"].reason, "secret")

        for i, text in enumerate(benign_texts):
            self.assertEqual(res[f"ok_n_{i}"].state, "confirmed", text)
            self.assertEqual(res[f"ok_u_{i}"].state, "inferred", text)
            self.assertEqual(res[f"ok_u_{i}"].name, "Alice", text)

    def test_truncated_and_ellipsis_signals_excluded(self) -> None:
        tails = ["...", "…", "⋯", "···", "•••", ". . ."]
        items = [
            sig("t_flag_n", channel="notification", at=BASE_MS, actor="Alice",
                text="周三下午三点在三楼会议室评审架构", truncated=True),
            sig("t_flag_u", channel="screen", at=BASE_MS + 1000, actor="",
                text="周三下午三点在三楼会议室评审架构"),
            sig("t_u_flag", channel="screen", at=BASE_MS + 2000, actor="", avatar="av_t",
                text="周四上午十点提交发布检查单", truncated=True),
            sig("t_a1", channel="screen", at=BASE_MS + 3000, actor="Alice", avatar="av_t",
                text="第一条用于头像验证的完整消息"),
            sig("t_a2", channel="screen", at=BASE_MS + 4000, actor="Alice", avatar="av_t",
                text="第二条用于头像验证的完整消息"),
            sig("t_bad_a1", channel="screen", at=BASE_MS + 5000, actor="Bob", avatar="av_trunc",
                text="第一条截断头像消息", truncated=True),
            sig("t_bad_a2", channel="screen", at=BASE_MS + 6000, actor="Bob", avatar="av_trunc",
                text="第二条截断头像消息", truncated=True),
            sig("t_bad_u", channel="screen", at=BASE_MS + 7000, actor="", avatar="av_trunc",
                text="目标消息不应通过截断头像锚点推断"),
        ]
        for idx, tail in enumerate(tails):
            at = BASE_MS + 20_000 + idx * 1000
            items.append(sig(f"el_n_{idx}", channel="notification", at=at, actor="Alice",
                             text=f"会议材料准备齐全{tail}"))
            items.append(sig(f"el_u_{idx}", channel="screen", at=at + 200, actor="",
                             text=f"会议材料准备齐全{tail}"))
        res = resolve(items)
        self.assertEqual(res["t_flag_n"].state, "unknown")
        self.assertEqual(res["t_flag_n"].reason, "truncated")
        self.assertEqual(res["t_flag_u"].state, "unknown")
        self.assertEqual(res["t_u_flag"].state, "unknown")
        self.assertEqual(res["t_u_flag"].reason, "truncated")
        self.assertEqual(res["t_bad_u"].state, "unknown")
        for idx, tail in enumerate(tails):
            self.assertEqual(res[f"el_n_{idx}"].state, "unknown", tail)
            self.assertEqual(res[f"el_u_{idx}"].state, "unknown", tail)

    def test_weak_short_generic_and_placeholder_text_rejected_for_text_matching(self) -> None:
        weak_texts = [
            "好的", "收到", "嗯", "ok", "OK", "got it", "lgtm", "thanks",
            "+1", "谢谢", "没问题", "辛苦了", "哈哈哈哈哈哈", "测试测试测试测试",
            "thank you so much", "sounds good to me", "收到谢谢", "好的没问题",
            "hello hello hello", "123456789012",
        ]
        placeholders = ["", "   ", "[图片]", "[语音]", "[动画表情]", "[草稿] 待发送", "收到一条新消息"]
        items = []
        for i, text in enumerate(weak_texts):
            at = BASE_MS + i * 1000
            items.append(sig(f"w_n_{i}", channel="notification", at=at, actor="Alice", text=text))
            items.append(sig(f"w_u_{i}", channel="screen", at=at + 500, actor="", text=text))
        for i, text in enumerate(placeholders):
            at = BASE_MS + 100_000 + i * 1000
            items.append(sig(f"p_n_{i}", channel="notification", at=at, actor="Alice", text=text))
            items.append(sig(f"p_u_{i}", channel="screen", at=at + 500, actor="", text=text))
        res = resolve(items)
        for i, text in enumerate(weak_texts):
            self.assertEqual(res[f"w_u_{i}"].state, "unknown", text)
        for i, text in enumerate(placeholders):
            self.assertEqual(res[f"p_n_{i}"].state, "unknown", text)
            self.assertEqual(res[f"p_u_{i}"].state, "unknown", text)

    def test_blocked_evidence_never_promotes_and_conflicting_blocked_vetoes(self) -> None:
        items = [
            # Blocked notification must not promote unknown screen
            sig("u1", channel="screen", at=BASE_MS + 500, text="第一项发布前检查清单已经全部完成"),
            sig("n1_blk", channel="notification", at=BASE_MS, actor="Alice",
                text="第一项发布前检查清单已经全部完成", blocked=True),
            # Blocked screen target must remain unknown even with active notification
            sig("u2_blk", channel="screen", at=BASE_MS + 10_500, text="第二项发布前检查清单已经全部完成", blocked=True),
            sig("n2_ok", channel="notification", at=BASE_MS + 10_000, actor="Alice",
                text="第二项发布前检查清单已经全部完成"),
            # Blocked same-actor notification does not veto active archive, and does not enter routes/evidence
            sig("u3", channel="screen", at=BASE_MS + 20_500, text="第三项发布前检查清单已经全部完成"),
            sig("n3_blk", channel="notification", at=BASE_MS + 20_000, actor="Alice",
                text="第三项发布前检查清单已经全部完成", blocked=True),
            sig("ar3_ok", channel="archive", at=BASE_MS + 20_000, actor="Alice",
                text="第三项发布前检查清单已经全部完成"),
            # Blocked DIFFERENT-actor notification vetoes active archive (conflict!)
            sig("u4", channel="screen", at=BASE_MS + 30_500, text="第四项发布前检查清单已经全部完成"),
            sig("n4_blk", channel="notification", at=BASE_MS + 30_000, actor="Bob",
                text="第四项发布前检查清单已经全部完成", blocked=True),
            sig("ar4_ok", channel="archive", at=BASE_MS + 30_000, actor="Alice",
                text="第四项发布前检查清单已经全部完成"),
            # Blocked direct screen anchors never teach avatar
            sig("ba1", channel="screen", at=BASE_MS + 40_000, actor="Alice", avatar="av_blk",
                text="阻断锚点消息一用于测试安全边界", blocked=True),
            sig("ba2", channel="screen", at=BASE_MS + 41_000, actor="Alice", avatar="av_blk",
                text="阻断锚点消息二用于测试安全边界", blocked=True),
            sig("u_blk_av", channel="screen", at=BASE_MS + 42_000, avatar="av_blk",
                text="不应通过阻断头像锚点推断发送人"),
        ]
        res = resolve(items)
        self.assertEqual(res["u1"].state, "unknown")
        self.assertEqual(res["n1_blk"].state, "unknown")
        self.assertEqual(res["u2_blk"].state, "unknown")
        self.assertEqual(res["u2_blk"].reason, "blocked")
        self.assertEqual(res["u3"].state, "inferred")
        self.assertEqual(res["u3"].name, "Alice")
        self.assertEqual(res["u3"].routes, ("archive",))
        self.assertEqual(res["u3"].evidence, ("ar3_ok",))
        self.assertEqual(res["u4"].state, "unknown")
        self.assertEqual(res["u4"].reason, "conflict")
        self.assertEqual(res["u_blk_av"].state, "unknown")

    def test_duplicate_keys_and_invalid_signals(self) -> None:
        dup_same_1 = sig("dup_ok", channel="screen", at=BASE_MS, actor="Alice", avatar="av_dup",
                         text="重复输入同一条确认消息只能算一个锚点")
        dup_same_2 = sig("dup_ok", channel="screen", at=BASE_MS, actor="Alice", avatar="av_dup",
                         text="重复输入同一条确认消息只能算一个锚点")
        u_dup_av = sig("u_dup_av", channel="screen", at=BASE_MS + 5000, avatar="av_dup",
                       text="单条锚点重复两次不应误判为两个锚点")
        dup_bad_1 = sig("dup_bad", channel="notification", at=BASE_MS, actor="Alice",
                        text="冲突主键测试正文内容完全一致")
        dup_bad_2 = sig("dup_bad", channel="notification", at=BASE_MS, actor="Bob",
                        text="冲突主键测试正文内容完全一致")
        u_dup_bad = sig("u_dup_bad", channel="screen", at=BASE_MS + 500,
                        text="冲突主键测试正文内容完全一致")
        invalids = [
            sig("bad_ch", channel="email", actor="Alice"),
            sig("bad_at0", at=0, actor="Alice"),
            sig("bad_at_bool", at=True, actor="Alice"),  # type: ignore[arg-type]
            sig("bad_room", room="   ", actor="Alice"),
            sig("bad_sb_end", channel="sidebar", at=BASE_MS, end=BASE_MS, actor="Alice"),
            sig("bad_sb_rev", channel="sidebar", at=BASE_MS, end=BASE_MS - 10, actor="Alice"),
        ]
        res = resolve([dup_same_1, dup_same_2, u_dup_av, dup_bad_1, dup_bad_2, u_dup_bad, *invalids])
        self.assertEqual(res["dup_ok"].state, "confirmed")
        self.assertEqual(res["u_dup_av"].state, "unknown")
        self.assertEqual(res["u_dup_av"].reason, "isolated_avatar")
        self.assertEqual(res["dup_bad"].state, "unknown")
        self.assertEqual(res["dup_bad"].reason, "duplicate_key_conflict")
        self.assertEqual(res["u_dup_bad"].state, "unknown")
        for item in invalids:
            self.assertEqual(res[item.key].state, "unknown", item.key)
            self.assertEqual(res[item.key].reason, "invalid_signal", item.key)


class ChannelMatchingAndTimeUnitTests(unittest.TestCase):
    def test_notification_catchup_archive_screen_inference_never_confirmed(self) -> None:
        items = [
            # Notification match (with mixed CJK/ASCII spacing normalization)
            sig("n1", channel="notification", at=BASE_MS, actor="Alice", text="发布 0.4.16 版本回归清单已完成"),
            sig("u_n", channel="screen", at=BASE_MS + 5000, text="发布0.4.16版本回归清单已完成"),
            # Catchup match
            sig("c1", channel="catchup", at=BASE_MS + 10_000, actor="Bob", text="离线补采的通知正文用于验证归属"),
            sig("u_c", channel="screen", at=BASE_MS + 12_000, text="离线补采的通知正文用于验证归属"),
            # Notification + catchup same family agreeing
            sig("n2", channel="notification", at=BASE_MS + 20_000, actor="Carol", text="双通道一致的通知正文不会冲突"),
            sig("c2", channel="catchup", at=BASE_MS + 20_200, actor="Carol", text="双通道一致的通知正文不会冲突"),
            sig("u_nc", channel="screen", at=BASE_MS + 25_000, text="双通道一致的通知正文不会冲突"),
            # Notification + catchup disagreeing -> conflict
            sig("n3", channel="notification", at=BASE_MS + 30_000, actor="Carol", text="双通道冲突的通知正文必须否决"),
            sig("c3", channel="catchup", at=BASE_MS + 30_200, actor="Dave", text="双通道冲突的通知正文必须否决"),
            sig("u_nc_bad", channel="screen", at=BASE_MS + 35_000, text="双通道冲突的通知正文必须否决"),
            # Archive export match (later observation within 30 min)
            sig("ar1", channel="archive", at=BASE_MS + 40_000, actor="Eve", text="本地归档导出的明确聊天记录正文"),
            sig("u_ar", channel="screen", at=BASE_MS + 40_000 + 25 * MINUTE, text="本地归档导出的明确聊天记录正文"),
            # Later direct screen re-read backfills earlier unknown screen
            sig("u_scr", channel="screen", at=BASE_MS + 50_000, text="滚动后补读到昵称的同屏气泡正文"),
            sig("s_dir", channel="screen", at=BASE_MS + 50_000 + 2 * MINUTE, actor="Frank",
                text="滚动后补读到昵称的同屏气泡正文"),
        ]
        res = resolve(items)
        self.assertEqual(res["u_n"].state, "inferred")
        self.assertEqual(res["u_n"].name, "Alice")
        self.assertEqual(res["u_n"].routes, ("notification",))
        self.assertEqual(res["u_n"].evidence, ("n1",))

        self.assertEqual(res["u_c"].state, "inferred")
        self.assertEqual(res["u_c"].name, "Bob")
        self.assertEqual(res["u_c"].routes, ("catchup",))
        self.assertEqual(res["u_c"].evidence, ("c1",))

        self.assertEqual(res["u_nc"].state, "inferred")
        self.assertEqual(res["u_nc"].name, "Carol")
        self.assertEqual(res["u_nc"].routes, ("catchup", "notification"))
        self.assertEqual(set(res["u_nc"].evidence), {"n2", "c2"})
        # Live notification and catchup belong to the same evidence family (not two independent families).
        self.assertEqual(res["u_nc"].reason, "text_match")

        self.assertEqual(res["u_nc_bad"].state, "unknown")
        self.assertEqual(res["u_nc_bad"].reason, "conflict")

        self.assertEqual(res["u_ar"].state, "inferred")
        self.assertEqual(res["u_ar"].name, "Eve")
        self.assertEqual(res["u_ar"].routes, ("archive",))
        self.assertEqual(res["u_ar"].evidence, ("ar1",))

        self.assertEqual(res["u_scr"].state, "inferred")
        self.assertEqual(res["u_scr"].name, "Frank")
        self.assertEqual(res["u_scr"].routes, ("screen",))
        self.assertEqual(res["u_scr"].evidence, ("s_dir",))

    def test_time_window_exact_boundaries(self) -> None:
        # Notification/catchup: [-60_000, +600_000] around e.at (i.e. e.at - 60_000 <= u.at <= e.at + 600_000)
        # Archive: [-60_000, +1_800_000] around e.at
        # Screen: symmetric +-600_000 around e.at
        cases = [
            ("notif_lead_ok", "notification", 0, -60_000, "inferred"),
            ("notif_lead_fail", "notification", 0, -60_001, "unknown"),
            ("notif_lag_ok", "notification", 0, 600_000, "inferred"),
            ("notif_lag_fail", "notification", 0, 600_001, "unknown"),
            ("catchup_lag_ok", "catchup", 0, 600_000, "inferred"),
            ("catchup_lag_fail", "catchup", 0, 600_001, "unknown"),
            ("archive_lead_ok", "archive", 0, -60_000, "inferred"),
            ("archive_lead_fail", "archive", 0, -60_001, "unknown"),
            ("archive_lag_ok", "archive", 0, 1_800_000, "inferred"),
            ("archive_lag_fail", "archive", 0, 1_800_001, "unknown"),
            ("screen_before_ok", "screen", 0, -600_000, "inferred"),
            ("screen_before_fail", "screen", 0, -600_001, "unknown"),
            ("screen_after_ok", "screen", 0, 600_000, "inferred"),
            ("screen_after_fail", "screen", 0, 600_001, "unknown"),
        ]
        for label, ch, e_off, u_off, expected in cases:
            text = f"时间边界用例_{label}_具有唯一且充分的正文"
            res = resolve([
                sig(f"e_{label}", room=f"r_{label}", channel=ch, at=BASE_MS + e_off, actor="Alice", text=text),
                sig(f"u_{label}", room=f"r_{label}", channel="screen", at=BASE_MS + u_off, text=text),
            ])
            self.assertEqual(res[f"u_{label}"].state, expected, label)

    def test_sidebar_half_open_interval_and_corroboration_tiers(self) -> None:
        # 1. Exact 1-min fine sidebar [BASE_MS, BASE_MS + 60_000): half-open boundary checks
        for label, u_at, expected in (
            ("left_inclusive", BASE_MS, "inferred"),
            ("right_minus_one", BASE_MS + MINUTE - 1, "inferred"),
            ("right_exclusive", BASE_MS + MINUTE, "unknown"),
            ("before_start", BASE_MS - 1, "unknown"),
        ):
            text = f"侧栏半开区间边界测试_{label}_完整正文"
            res = resolve([
                sig("sb", room=f"r_{label}", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                    actor="Alice", text=text),
                sig("u", room=f"r_{label}", channel="screen", at=u_at, text=text),
            ])
            self.assertEqual(res["u"].state, expected, label)
            if expected == "inferred":
                self.assertEqual(res["u"].routes, ("sidebar",))
                self.assertEqual(res["u"].evidence, ("sb",))

        # 2. Fuzzy fine sidebar (60s < span <= 120s, e.g. 90_001ms "刚刚"): requires corroboration
        fuzzy_text = "刚刚相对时间侧栏摘要需要独立证据佐证"
        res_uncorr = resolve([
            sig("sb_fuzzy", room="r_fz", channel="sidebar", at=BASE_MS, end=BASE_MS + 90_001,
                actor="Alice", text=fuzzy_text),
            sig("u_fz", room="r_fz", channel="screen", at=BASE_MS + 45_000, avatar="av_fz", text=fuzzy_text),
        ])
        self.assertEqual(res_uncorr["u_fz"].state, "unknown")
        self.assertEqual(res_uncorr["u_fz"].reason, "ambiguous_sidebar")

        # Corroborated by an isolated 1-anchor avatar -> both corroborate each other!
        res_corr = resolve([
            sig("sb_fuzzy", room="r_fz", channel="sidebar", at=BASE_MS, end=BASE_MS + 90_001,
                actor="Alice", text=fuzzy_text),
            sig("a_iso", room="r_fz", channel="screen", at=BASE_MS - 10 * MINUTE, actor="Alice",
                avatar="av_fz", text="唯一的一条历史屏幕头像锚点消息"),
            sig("u_fz", room="r_fz", channel="screen", at=BASE_MS + 45_000, avatar="av_fz", text=fuzzy_text),
        ])
        self.assertEqual(res_corr["u_fz"].state, "inferred")
        self.assertEqual(res_corr["u_fz"].name, "Alice")
        self.assertEqual(res_corr["u_fz"].routes, ("avatar", "sidebar"))
        self.assertEqual(set(res_corr["u_fz"].evidence), {"a_iso", "sb_fuzzy"})

        # 3. Coarse sidebar (> 120s, e.g. 24h "昨天"): rejected standalone AND cannot corroborate isolated avatar
        coarse_text = "昨天整天粗粒度侧栏摘要绝不能提升或佐证"
        res_coarse = resolve([
            sig("sb_day", room="r_coarse", channel="sidebar", at=BASE_MS, end=BASE_MS + 24 * HOUR,
                actor="Alice", text=coarse_text),
            sig("a_iso", room="r_coarse", channel="screen", at=BASE_MS - HOUR, actor="Alice",
                avatar="av_c", text="单独一条确认锚点不应被粗粒度侧栏佐证"),
            sig("u_c", room="r_coarse", channel="screen", at=BASE_MS + 5 * MINUTE, avatar="av_c", text=coarse_text),
        ])
        self.assertEqual(res_coarse["u_c"].state, "unknown")

        # 4. Fine 1-min sidebar on a repeated phrase in the room -> ambiguous standalone, passes with corroboration
        rep_text = "每周五下午五点请准时填写项目周报"
        res_rep_solo = resolve([
            sig("old_ar", room="r_rep_sb", channel="archive", at=BASE_MS - 24 * HOUR, actor="Alice", text=rep_text),
            sig("sb_fine", room="r_rep_sb", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                actor="Bob", text=rep_text),
            sig("u_rep", room="r_rep_sb", channel="screen", at=BASE_MS + 10_000, avatar="av_b", text=rep_text),
        ])
        self.assertEqual(res_rep_solo["u_rep"].state, "unknown")
        self.assertEqual(res_rep_solo["u_rep"].reason, "ambiguous_sidebar")

        res_rep_corr = resolve([
            sig("old_ar", room="r_rep_sb", channel="archive", at=BASE_MS - 24 * HOUR, actor="Alice", text=rep_text),
            sig("sb_fine", room="r_rep_sb", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                actor="Bob", text=rep_text),
            sig("b_iso", room="r_rep_sb", channel="screen", at=BASE_MS - 5 * MINUTE, actor="Bob",
                avatar="av_b", text="这是乙方的一条直接屏幕头像锚点"),
            sig("u_rep", room="r_rep_sb", channel="screen", at=BASE_MS + 10_000, avatar="av_b", text=rep_text),
        ])
        self.assertEqual(res_rep_corr["u_rep"].state, "inferred")
        self.assertEqual(res_rep_corr["u_rep"].name, "Bob")
        self.assertEqual(res_rep_corr["u_rep"].routes, ("avatar", "sidebar"))

        # 5. Two time-separated fine sidebar snapshots of the same phrase (same actor) also mark phrase repeated
        sb_rep_text = "每日站会记录模板已更新请查收"
        res_sb_span = resolve([
            sig("sb_early", room="r_sb_span", channel="sidebar", at=BASE_MS - 2 * HOUR,
                end=BASE_MS - 2 * HOUR + MINUTE, actor="Alice", text=sb_rep_text),
            sig("sb_late", room="r_sb_span", channel="sidebar", at=BASE_MS,
                end=BASE_MS + MINUTE, actor="Alice", text=sb_rep_text),
            sig("u_sb_span", room="r_sb_span", channel="screen", at=BASE_MS + 10_000, text=sb_rep_text),
        ])
        self.assertEqual(res_sb_span["u_sb_span"].state, "unknown")
        self.assertEqual(res_sb_span["u_sb_span"].reason, "ambiguous_sidebar")


class AvatarLearningAndIdentityTests(unittest.TestCase):
    def test_multi_anchor_avatar_backfills_older_unresolved_messages(self) -> None:
        items = [
            sig("u_old", channel="screen", at=BASE_MS - 12 * HOUR, avatar="av_a", text="早上发出的未归属群聊消息内容"),
            sig("u_short", channel="screen", at=BASE_MS - 11 * HOUR, avatar="av_a", text="好的"),
            sig("a1", channel="screen", at=BASE_MS + HOUR, actor="Alice", avatar="av_a",
                text="第一条稍后采集到的直接确认消息"),
            sig("a2", channel="screen", at=BASE_MS + 2 * HOUR, actor="Alice", avatar="av_a",
                text="第二条稍后采集到的直接确认消息"),
        ]
        res = resolve(items)
        for key in ("u_old", "u_short"):
            self.assertEqual(res[key].state, "inferred", key)
            self.assertEqual(res[key].name, "Alice", key)
            self.assertEqual(res[key].routes, ("avatar",), key)
            self.assertEqual(set(res[key].evidence), {"a1", "a2"}, key)

    def test_isolated_avatar_requires_corroboration_and_duplicate_same_text_is_one_anchor(self) -> None:
        # Two screen observations with the EXACT same body count as 1 anchor, not 2!
        items = [
            sig("a1", channel="screen", at=BASE_MS, actor="Alice", avatar="av_iso",
                text="同一条消息被连续截屏两次不应算两个锚点"),
            sig("a2", channel="screen", at=BASE_MS + 2000, actor="Alice", avatar="av_iso",
                text="同一条消息被连续截屏两次不应算两个锚点"),
            sig("u_solo", channel="screen", at=BASE_MS + 5 * MINUTE, avatar="av_iso",
                text="单独的孤立头像锚点不得直接提升"),
            sig("u_corr", channel="screen", at=BASE_MS + 6 * MINUTE, avatar="av_iso",
                text="被外部通知佐证的孤立头像锚点可以推断"),
            sig("n_corr", channel="notification", at=BASE_MS + 6 * MINUTE - 1000, actor="Alice",
                text="被外部通知佐证的孤立头像锚点可以推断"),
            # Weak short text notification CANNOT corroborate isolated avatar
            sig("u_weak", channel="screen", at=BASE_MS + 7 * MINUTE, avatar="av_iso", text="好的"),
            sig("n_weak", channel="notification", at=BASE_MS + 7 * MINUTE - 500, actor="Alice", text="好的"),
        ]
        res = resolve(items)
        self.assertEqual(res["u_solo"].state, "unknown")
        self.assertEqual(res["u_solo"].reason, "isolated_avatar")
        self.assertEqual(res["u_weak"].state, "unknown")
        self.assertEqual(res["u_corr"].state, "inferred")
        self.assertEqual(res["u_corr"].name, "Alice")
        self.assertEqual(res["u_corr"].routes, ("avatar", "notification"))
        self.assertIn("n_corr", res["u_corr"].evidence)
        self.assertTrue(bool({"a1", "a2"} & set(res["u_corr"].evidence)))

    def test_no_transitive_self_training_and_non_screen_never_teaches_avatar(self) -> None:
        items = [
            # u1 and u2 are inferred via notification/archive, NOT confirmed direct screen!
            sig("n1", channel="notification", at=BASE_MS, actor="Alice", avatar="av_tr",
                text="非屏幕通道即使携带头像字段也不能学习头像"),
            sig("u1", channel="screen", at=BASE_MS + 1000, avatar="av_tr",
                text="非屏幕通道即使携带头像字段也不能学习头像"),
            sig("ar2", channel="archive", at=BASE_MS + 5000, actor="Alice", avatar="av_tr",
                text="归档通道推断出的屏幕消息不能传递训练头像"),
            sig("u2", channel="screen", at=BASE_MS + 6000, avatar="av_tr",
                text="归档通道推断出的屏幕消息不能传递训练头像"),
            # u3 has NO text match, only av_tr -> MUST remain unknown!
            sig("u3", channel="screen", at=BASE_MS + 20_000, avatar="av_tr",
                text="绝对不能通过已推断消息传递学习得到发送人"),
        ]
        res = resolve(items)
        self.assertEqual(res["u1"].state, "inferred")
        self.assertEqual(res["u2"].state, "inferred")
        self.assertEqual(res["u3"].state, "unknown")

    def test_avatar_collision_vetoes_promotion_and_corroboration(self) -> None:
        items = [
            sig("a1", channel="screen", at=BASE_MS, actor="Alice", avatar="av_col",
                text="甲方的第一条直接屏幕确认消息"),
            sig("a2", channel="screen", at=BASE_MS + 1000, actor="Alice", avatar="av_col",
                text="甲方的第二条直接屏幕确认消息"),
            sig("b1", channel="screen", at=BASE_MS + 2000, actor="Bob", avatar="av_col",
                text="乙方使用相同默认头像的确认消息"),
            sig("u_only_av", channel="screen", at=BASE_MS + 3000, avatar="av_col",
                text="冲突头像绝不能单独用于推断发送人"),
            # Collided avatar cannot corroborate fuzzy sidebar either
            sig("u_sb", channel="screen", at=BASE_MS + 40_000, avatar="av_col",
                text="冲突头像也不能用于佐证模糊侧栏时间"),
            sig("sb_fz", channel="sidebar", at=BASE_MS + 10_000, end=BASE_MS + 100_001,
                actor="Alice", text="冲突头像也不能用于佐证模糊侧栏时间"),
            # Collided {Alice, Bob} still vetoes unrelated Carol from notification!
            sig("u_carol", channel="screen", at=BASE_MS + 50_000, avatar="av_col",
                text="冲突头像集合之外的第三方通知应当冲突否决"),
            sig("n_carol", channel="notification", at=BASE_MS + 49_500, actor="Carol",
                text="冲突头像集合之外的第三方通知应当冲突否决"),
            # Blocked conflicting screen actor also triggers collision!
            sig("c1", channel="screen", at=BASE_MS + 60_000, actor="Alice", avatar="av_blk_col",
                text="活跃锚点一用于测试阻断冲突"),
            sig("c2", channel="screen", at=BASE_MS + 61_000, actor="Alice", avatar="av_blk_col",
                text="活跃锚点二用于测试阻断冲突"),
            sig("c_blk", channel="screen", at=BASE_MS + 62_000, actor="Bob", avatar="av_blk_col",
                text="阻断的另一发言人同样触发头像碰撞否决", blocked=True),
            sig("u_blk_col", channel="screen", at=BASE_MS + 63_000, avatar="av_blk_col",
                text="存在阻断头像碰撞时不得推断发送人"),
        ]
        res = resolve(items)
        self.assertEqual(res["u_only_av"].state, "unknown")
        self.assertEqual(res["u_only_av"].reason, "avatar_collision")
        self.assertEqual(res["u_sb"].state, "unknown")
        self.assertEqual(res["u_carol"].state, "unknown")
        self.assertEqual(res["u_carol"].reason, "conflict")
        self.assertEqual(res["u_blk_col"].state, "unknown")
        self.assertEqual(res["u_blk_col"].reason, "avatar_collision")

    def test_room_and_alias_isolation_and_confusable_identities(self) -> None:
        items = [
            # Room A learns av_shared -> Alice, Room B / different device / confusable room must NOT inherit!
            sig("a1", room="mac1|room_alpha", channel="screen", at=BASE_MS, actor="Alice", avatar="av_shared",
                text="群一的第一条头像锚点正文内容"),
            sig("a2", room="mac1|room_alpha", channel="screen", at=BASE_MS + 1000, actor="Alice", avatar="av_shared",
                text="群一的第二条头像锚点正文内容"),
            sig("n_a", room="mac1|room_alpha", channel="notification", at=BASE_MS + 2000, actor="Alice",
                text="跨群同文案不应泄露归属到另一个群"),
            sig("u_diff_room", room="mac1|room_beta", channel="screen", at=BASE_MS + 2500, avatar="av_shared",
                text="跨群同文案不应泄露归属到另一个群"),
            sig("u_diff_dev", room="mac2|room_alpha", channel="screen", at=BASE_MS + 2500, avatar="av_shared",
                text="跨群同文案不应泄露归属到另一个群"),
            sig("u_case_room", room="mac1|Room_Alpha", channel="screen", at=BASE_MS + 2500, avatar="av_shared",
                text="跨群同文案不应泄露归属到另一个群"),
            sig("a_dot1", room="mac1|张·伟", channel="screen", at=BASE_MS, actor="Alice", avatar="av_dot",
                text="带中点房间名锚点一完整正文"),
            sig("a_dot2", room="mac1|张·伟", channel="screen", at=BASE_MS + 1000, actor="Alice", avatar="av_dot",
                text="带中点房间名锚点二完整正文"),
            sig("u_nodot", room="mac1|张伟", channel="screen", at=BASE_MS + 2000, avatar="av_dot",
                text="无中点房间名绝不能继承带中点房间的头像"),
            # Confusable actor spellings ("张·伟" vs "张伟") must NOT merge as grant -> conflict veto!
            sig("act_dot", room="mac1|conf_act", channel="notification", at=BASE_MS, actor="张·伟",
                text="近似中点昵称冲突测试正文内容"),
            sig("act_plain", room="mac1|conf_act", channel="archive", at=BASE_MS + 500, actor="张伟",
                text="近似中点昵称冲突测试正文内容"),
            sig("u_conf_act", room="mac1|conf_act", channel="screen", at=BASE_MS + 1000,
                text="近似中点昵称冲突测试正文内容"),
        ]
        res = resolve(items)
        for key in ("u_diff_room", "u_diff_dev", "u_case_room", "u_nodot"):
            self.assertEqual(res[key].state, "unknown", key)
        self.assertEqual(res["u_conf_act"].state, "unknown")
        self.assertEqual(res["u_conf_act"].reason, "conflict")


class RepeatedPhraseAndConflictTests(unittest.TestCase):
    def test_duplicate_same_body_targets_veto_text_match_but_verified_avatars_disambiguate(self) -> None:
        shared = "请各位负责人今天下班前更新发布进度"
        items = [
            # Without avatars: two unknown bubbles with same body in window -> BOTH vetoed
            sig("u1_noav", room="r_dup1", channel="screen", at=BASE_MS + 1000, text=shared),
            sig("u2_noav", room="r_dup1", channel="screen", at=BASE_MS + 2000, text=shared),
            sig("n_noav", room="r_dup1", channel="notification", at=BASE_MS + 500, actor="Alice", text=shared),

            # Active + blocked unknown bubble with same body -> active bubble vetoed
            sig("u1_mix", room="r_dup2", channel="screen", at=BASE_MS + 1000, text=shared),
            sig("u2_mix_blk", room="r_dup2", channel="screen", at=BASE_MS + 2000, text=shared, blocked=True),
            sig("n_mix", room="r_dup2", channel="notification", at=BASE_MS + 500, actor="Alice", text=shared),

            # With verified multi-anchor avatars and matching co-senders: text match vetoed, avatars distinguish Alice & Bob!
            sig("aa1", room="r_dup3", channel="screen", at=BASE_MS - 10_000, actor="Alice", avatar="av_a",
                text="甲方历史确认锚点消息一"),
            sig("aa2", room="r_dup3", channel="screen", at=BASE_MS - 9_000, actor="Alice", avatar="av_a",
                text="甲方历史确认锚点消息二"),
            sig("bb1", room="r_dup3", channel="screen", at=BASE_MS - 8_000, actor="Bob", avatar="av_b",
                text="乙方历史确认锚点消息一"),
            sig("bb2", room="r_dup3", channel="screen", at=BASE_MS - 7_000, actor="Bob", avatar="av_b",
                text="乙方历史确认锚点消息二"),
            sig("u_a", room="r_dup3", channel="screen", at=BASE_MS + 1000, avatar="av_a", text=shared),
            sig("u_b", room="r_dup3", channel="screen", at=BASE_MS + 2000, avatar="av_b", text=shared),
            sig("n_a", room="r_dup3", channel="notification", at=BASE_MS + 500, actor="Alice", text=shared),
            sig("n_b", room="r_dup3", channel="notification", at=BASE_MS + 1500, actor="Bob", text=shared),

            # With only Alice in text evidence: u_a matches via avatar, u_b (Bob) is vetoed by text-vs-avatar conflict!
            sig("aa3", room="r_dup4", channel="screen", at=BASE_MS - 10_000, actor="Alice", avatar="av_a",
                text="甲方历史确认锚点消息三"),
            sig("aa4", room="r_dup4", channel="screen", at=BASE_MS - 9_000, actor="Alice", avatar="av_a",
                text="甲方历史确认锚点消息四"),
            sig("bb3", room="r_dup4", channel="screen", at=BASE_MS - 8_000, actor="Bob", avatar="av_b",
                text="乙方历史确认锚点消息三"),
            sig("bb4", room="r_dup4", channel="screen", at=BASE_MS - 7_000, actor="Bob", avatar="av_b",
                text="乙方历史确认锚点消息四"),
            sig("u_a4", room="r_dup4", channel="screen", at=BASE_MS + 1000, avatar="av_a", text=shared),
            sig("u_b4", room="r_dup4", channel="screen", at=BASE_MS + 2000, avatar="av_b", text=shared),
            sig("n_a4", room="r_dup4", channel="notification", at=BASE_MS + 500, actor="Alice", text=shared),
        ]
        res = resolve(items)
        self.assertEqual(res["u1_noav"].state, "unknown")
        self.assertEqual(res["u1_noav"].reason, "duplicate_target")
        self.assertEqual(res["u2_noav"].state, "unknown")
        self.assertEqual(res["u2_noav"].reason, "duplicate_target")
        self.assertEqual(res["u1_mix"].state, "unknown")
        self.assertEqual(res["u1_mix"].reason, "duplicate_target")
        self.assertEqual(res["u_a"].state, "inferred")
        self.assertEqual(res["u_a"].name, "Alice")
        self.assertEqual(res["u_a"].routes, ("avatar",))
        self.assertEqual(res["u_b"].state, "inferred")
        self.assertEqual(res["u_b"].name, "Bob")
        self.assertEqual(res["u_b"].routes, ("avatar",))
        self.assertEqual(res["u_a4"].state, "inferred")
        self.assertEqual(res["u_a4"].name, "Alice")
        self.assertEqual(res["u_a4"].routes, ("avatar",))
        self.assertEqual(res["u_b4"].state, "unknown")
        self.assertEqual(res["u_b4"].reason, "conflict")

    def test_repeated_phrase_distinct_actors_separated_in_time_vs_conflicting(self) -> None:
        phrase = "本周三上午十点准时进行核心模块评审"
        items = [
            # Separated by 3 hours -> each window unambiguous!
            sig("n_day1", room="r_sep", channel="notification", at=BASE_MS, actor="Alice", text=phrase),
            sig("u_day1", room="r_sep", channel="screen", at=BASE_MS + 5000, text=phrase),
            sig("n_day2", room="r_sep", channel="notification", at=BASE_MS + 3 * HOUR, actor="Bob", text=phrase),
            sig("u_day2", room="r_sep", channel="screen", at=BASE_MS + 3 * HOUR + 5000, text=phrase),

            # Single screen bubble whose avatar contradicts notification -> conflict veto!
            sig("ca1", room="r_cfl", channel="screen", at=BASE_MS - 10_000, actor="Alice", avatar="av_a",
                text="用于建立甲方头像映射的第一条消息"),
            sig("ca2", room="r_cfl", channel="screen", at=BASE_MS - 9_000, actor="Alice", avatar="av_a",
                text="用于建立甲方头像映射的第二条消息"),
            sig("u_cfl", room="r_cfl", channel="screen", at=BASE_MS + 1000, avatar="av_a", text=phrase),
            sig("n_cfl", room="r_cfl", channel="notification", at=BASE_MS + 500, actor="Bob", text=phrase),

            # Confirmed screen (av_a, Alice) + notification (Alice) must NOT be stolen by unknown screen (av_b)
            sig("s_a", room="r_steal", channel="screen", at=BASE_MS, actor="Alice", avatar="av_a", text=phrase),
            sig("n_sa", room="r_steal", channel="notification", at=BASE_MS, actor="Alice", text=phrase),
            sig("u_b_unlearned", room="r_steal", channel="screen", at=BASE_MS + 2000, avatar="av_b", text=phrase),
        ]
        res = resolve(items)
        self.assertEqual(res["u_day1"].state, "inferred")
        self.assertEqual(res["u_day1"].name, "Alice")
        self.assertEqual(res["u_day2"].state, "inferred")
        self.assertEqual(res["u_day2"].name, "Bob")
        self.assertEqual(res["u_cfl"].state, "unknown")
        self.assertEqual(res["u_cfl"].reason, "conflict")
        self.assertEqual(res["u_b_unlearned"].state, "unknown")

    def test_adversarial_edge_cases_and_no_double_counting(self) -> None:
        # 1. Single screen signal must not double-count as both screen text match and isolated avatar
        same_text = "单条屏幕确认消息不能被重复计为双通道佐证"
        res_single = resolve([
            sig("s_one", room="r_dbl", channel="screen", at=BASE_MS, actor="Alice", avatar="av_1", text=same_text),
            sig("u_one", room="r_dbl", channel="screen", at=BASE_MS + 5000, avatar="av_1", text=same_text),
        ])
        self.assertEqual(res_single["u_one"].state, "inferred")
        self.assertEqual(res_single["u_one"].routes, ("screen",))
        self.assertEqual(res_single["u_one"].reason, "text_match")
        self.assertEqual(res_single["u_one"].evidence, ("s_one",))

        # 2. Stale notification (30 min old, outside 10 min match window, inside 1h conflict window)
        #    must NOT promote bare unknown or isolated avatar, and MUST veto contradicting strong avatar.
        stale_text = "超过十分钟但仍在冲突窗口内的历史通知正文"
        res_stale = resolve([
            sig("n_stale", room="r_st", channel="notification", at=BASE_MS - 30 * MINUTE, actor="Alice", text=stale_text),
            sig("u_st_bare", room="r_st", channel="screen", at=BASE_MS, text=stale_text),
            sig("a_iso_s", room="r_st2", channel="screen", at=BASE_MS - HOUR, actor="Alice", avatar="av_s",
                text="单独一条确认锚点用于测试陈旧通知"),
            sig("n_stale2", room="r_st2", channel="notification", at=BASE_MS - 30 * MINUTE, actor="Alice", text=stale_text),
            sig("u_st_iso", room="r_st2", channel="screen", at=BASE_MS, avatar="av_s", text=stale_text),
            sig("b_anc1", room="r_st3", channel="screen", at=BASE_MS - 2 * HOUR, actor="Bob", avatar="av_b",
                text="乙方强头像第一条确认锚点消息"),
            sig("b_anc2", room="r_st3", channel="screen", at=BASE_MS - HOUR, actor="Bob", avatar="av_b",
                text="乙方强头像第二条确认锚点消息"),
            sig("n_stale3", room="r_st3", channel="notification", at=BASE_MS - 30 * MINUTE, actor="Alice", text=stale_text),
            sig("u_st_cfl", room="r_st3", channel="screen", at=BASE_MS, avatar="av_b", text=stale_text),
        ])
        self.assertEqual(res_stale["u_st_bare"].state, "unknown")
        self.assertEqual(res_stale["u_st_iso"].state, "unknown")
        self.assertEqual(res_stale["u_st_cfl"].state, "unknown")
        self.assertEqual(res_stale["u_st_cfl"].reason, "conflict")

        # 3. Blocked Alice alongside active Bob in conflict window must NOT let Alice's strong avatar override Bob
        blk_cfl_text = "阻断同发言人绝不能在冲突窗口内协助强头像放行"
        res_blk_cfl = resolve([
            sig("a1", room="r_bc", channel="screen", at=BASE_MS - 2 * HOUR, actor="Alice", avatar="av_a",
                text="甲方强头像第一条确认消息"),
            sig("a2", room="r_bc", channel="screen", at=BASE_MS - HOUR, actor="Alice", avatar="av_a",
                text="甲方强头像第二条确认消息"),
            sig("n_a_blk", room="r_bc", channel="notification", at=BASE_MS - 1000, actor="Alice",
                text=blk_cfl_text, blocked=True),
            sig("n_b_ok", room="r_bc", channel="notification", at=BASE_MS - 500, actor="Bob", text=blk_cfl_text),
            sig("u_bc", room="r_bc", channel="screen", at=BASE_MS, avatar="av_a", text=blk_cfl_text),
        ])
        self.assertEqual(res_blk_cfl["u_bc"].state, "unknown")
        self.assertEqual(res_blk_cfl["u_bc"].reason, "conflict")

        # 4. Multi-sender active conflict window: strong avatar of active co-sender resolves; outsider/isolated vetoed
        multi_text = "两位活跃成员在同一窗口内发送了相同文案"
        res_multi = resolve([
            sig("ma1", room="r_ms1", channel="screen", at=BASE_MS - 2 * HOUR, actor="Alice", avatar="av_a",
                text="甲方强头像确认消息一"),
            sig("ma2", room="r_ms1", channel="screen", at=BASE_MS - HOUR, actor="Alice", avatar="av_a",
                text="甲方强头像确认消息二"),
            sig("n_ma", room="r_ms1", channel="notification", at=BASE_MS - 2000, actor="Alice", text=multi_text),
            sig("n_mb", room="r_ms1", channel="notification", at=BASE_MS - 1000, actor="Bob", text=multi_text),
            sig("u_ma", room="r_ms1", channel="screen", at=BASE_MS, avatar="av_a", text=multi_text),

            sig("mc1", room="r_ms2", channel="screen", at=BASE_MS - 2 * HOUR, actor="Carol", avatar="av_c",
                text="丙方强头像确认消息一"),
            sig("mc2", room="r_ms2", channel="screen", at=BASE_MS - HOUR, actor="Carol", avatar="av_c",
                text="丙方强头像确认消息二"),
            sig("n_ma2", room="r_ms2", channel="notification", at=BASE_MS - 2000, actor="Alice", text=multi_text),
            sig("n_mb2", room="r_ms2", channel="notification", at=BASE_MS - 1000, actor="Bob", text=multi_text),
            sig("u_mc", room="r_ms2", channel="screen", at=BASE_MS, avatar="av_c", text=multi_text),
        ])
        self.assertEqual(res_multi["u_ma"].state, "inferred")
        self.assertEqual(res_multi["u_ma"].name, "Alice")
        self.assertEqual(res_multi["u_ma"].routes, ("avatar",))
        self.assertEqual(res_multi["u_mc"].state, "unknown")
        self.assertEqual(res_multi["u_mc"].reason, "conflict")

        # 5. Bool vs int duplicate-key conflict (True == 1 in Python) is order-independent
        s_int = sig("k_bool_int", at=1, actor="Alice")
        s_bool = sig("k_bool_int", at=True, actor="Alice")  # type: ignore[arg-type]
        self.assertEqual(resolve([s_int, s_bool])["k_bool_int"].reason, "duplicate_key_conflict")
        self.assertEqual(resolve([s_bool, s_int])["k_bool_int"].reason, "duplicate_key_conflict")

        # 6. Blocked screen bubble with different avatar prevents unknown screen from stealing notification
        steal_text = "已阻断屏幕气泡的头像差异也必须防止错配通知"
        res_blk_av = resolve([
            sig("s_blk_a", room="r_bav", channel="screen", at=BASE_MS, actor="Alice", avatar="av_a",
                text=steal_text, blocked=True),
            sig("n_ok_a", room="r_bav", channel="notification", at=BASE_MS, actor="Alice", text=steal_text),
            sig("u_b_av", room="r_bav", channel="screen", at=BASE_MS + 1000, avatar="av_b", text=steal_text),
        ])
        self.assertEqual(res_blk_av["u_b_av"].state, "unknown")

        # 7. Order-independent canonical display casing across channels (archive priority > notification)
        case_text = "跨通道大小写一致但拼写大小写略有不同的发送人"
        s_ar = sig("ar_case", room="r_case", channel="archive", at=BASE_MS, actor="Alice", text=case_text)
        s_nf = sig("nf_case", room="r_case", channel="notification", at=BASE_MS, actor="alice", text=case_text)
        u_cs = sig("u_case", room="r_case", channel="screen", at=BASE_MS + 1000, text=case_text)
        self.assertEqual(resolve([s_ar, s_nf, u_cs])["u_case"].name, "Alice")
        self.assertEqual(resolve([s_nf, s_ar, u_cs])["u_case"].name, "Alice")
        self.assertEqual(resolve([s_nf, s_ar, u_cs])["u_case"].reason, "corroborated")

    def test_f7_competing_fine_sidebar_vetoes_across_conflict_window(self) -> None:
        phrase = "本周三上午十点准时进行核心模块评审"
        # 1. Exact F7 repro: competing fine sidebar 2 min earlier vetoes Alice notification
        res_f7 = resolve([
            sig("sb_bob", room="r_f7", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE, actor="Bob", text=phrase),
            sig("n_alice", room="r_f7", channel="notification", at=BASE_MS + 2 * MINUTE, actor="Alice", text=phrase),
            sig("u_scr", room="r_f7", channel="screen", at=BASE_MS + 2 * MINUTE + 5000, text=phrase),
        ])
        self.assertEqual(res_f7["u_scr"].state, "unknown")
        self.assertEqual(res_f7["u_scr"].reason, "conflict")
        self.assertEqual(res_f7["u_scr"].name, "")
        self.assertEqual(res_f7["u_scr"].routes, ())
        self.assertEqual(res_f7["u_scr"].evidence, ())

        # 2. Blocked competing fine sidebar in 1h conflict window also vetoes
        res_blk = resolve([
            sig("sb_bob_blk", room="r_f7_blk", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                actor="Bob", text=phrase, blocked=True),
            sig("n_alice", room="r_f7_blk", channel="notification", at=BASE_MS + 2 * MINUTE, actor="Alice", text=phrase),
            sig("u_scr", room="r_f7_blk", channel="screen", at=BASE_MS + 2 * MINUTE + 5000, text=phrase),
        ])
        self.assertEqual(res_blk["u_scr"].state, "unknown")
        self.assertEqual(res_blk["u_scr"].reason, "conflict")

        # 3. Same-actor nonconflict control: Alice fine sidebar 2 min earlier does NOT veto Alice notification
        #    and does NOT grant extra sidebar route/evidence outside [at, end).
        res_same = resolve([
            sig("sb_alice", room="r_f7_same", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                actor="Alice", text=phrase),
            sig("n_alice", room="r_f7_same", channel="notification", at=BASE_MS + 2 * MINUTE, actor="Alice", text=phrase),
            sig("u_scr", room="r_f7_same", channel="screen", at=BASE_MS + 2 * MINUTE + 5000, text=phrase),
        ])
        self.assertEqual(res_same["u_scr"].state, "inferred")
        self.assertEqual(res_same["u_scr"].name, "Alice")
        self.assertEqual(res_same["u_scr"].routes, ("notification",))
        self.assertEqual(res_same["u_scr"].evidence, ("n_alice",))
        self.assertEqual(res_same["u_scr"].reason, "text_match")

        # 4. Positive sidebar exact half-open boundary preserved: no extra grant outside [at, end),
        #    neither standalone nor corroborating an isolated avatar.
        res_no_grant = resolve([
            sig("sb_alice", room="r_f7_ng", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                actor="Alice", text=phrase),
            sig("a_iso", room="r_f7_ng", channel="screen", at=BASE_MS - 10 * MINUTE, actor="Alice",
                avatar="av_ng", text="孤立头像锚点不能被区外侧栏佐证"),
            sig("u_edge", room="r_f7_ng", channel="screen", at=BASE_MS + MINUTE, avatar="av_ng", text=phrase),
        ])
        self.assertEqual(res_no_grant["u_edge"].state, "unknown")
        self.assertEqual(res_no_grant["u_edge"].reason, "isolated_avatar")

        # 5. Exact 1h conflict-window half-open boundaries for fine sidebar [BASE_MS, BASE_MS + 60_000)
        boundary_cases = [
            ("after_inside", BASE_MS + MINUTE - 1 + HOUR, "unknown", "conflict"),
            ("after_outside", BASE_MS + MINUTE + HOUR, "inferred", "text_match"),
            ("before_inside", BASE_MS - HOUR, "unknown", "conflict"),
            ("before_outside", BASE_MS - HOUR - 1, "inferred", "text_match"),
        ]
        for label, u_at, exp_state, exp_reason in boundary_cases:
            text = f"侧栏一小时冲突窗口边界_{label}_完整正文"
            res_b = resolve([
                sig("sb_bob", room=f"r_b_{label}", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE,
                    actor="Bob", text=text),
                sig("n_alice", room=f"r_b_{label}", channel="notification", at=u_at, actor="Alice", text=text),
                sig("u_scr", room=f"r_b_{label}", channel="screen", at=u_at, text=text),
            ])
            self.assertEqual(res_b["u_scr"].state, exp_state, label)
            self.assertEqual(res_b["u_scr"].reason, exp_reason, label)

        # 6. Coarse sidebar (> 120s, e.g. 24h day label) stays excluded from fine-sidebar veto
        res_coarse = resolve([
            sig("sb_day", room="r_f7_coarse", channel="sidebar", at=BASE_MS - 12 * HOUR, end=BASE_MS + 12 * HOUR,
                actor="Bob", text=phrase),
            sig("n_alice", room="r_f7_coarse", channel="notification", at=BASE_MS, actor="Alice", text=phrase),
            sig("u_scr", room="r_f7_coarse", channel="screen", at=BASE_MS + 1000, text=phrase),
        ])
        self.assertEqual(res_coarse["u_scr"].state, "inferred")
        self.assertEqual(res_coarse["u_scr"].name, "Alice")

    def test_duplicate_target_and_diff_avatar_never_bypass_text_contradiction(self) -> None:
        text_a = "We should postpone the release cut until Friday afternoon"
        text_b = "Blue banner layout samples for the next design review"
        text_c = "Please archive the synthetic verification notes before noon"
        anchors_alice = [
            sig("a1", room="r_p1", channel="screen", at=BASE_MS - 10_000, actor="Alice", avatar="avA", text=text_b),
            sig("a2", room="r_p1", channel="screen", at=BASE_MS - 5_000, actor="Alice", avatar="avA", text=text_c),
        ]

        # Probe 1a: diff_screen_avatar MUST NOT bypass Bob-vs-Alice contradiction (monotonic with avatar="")
        u1 = sig("u1", room="r_p1", channel="screen", at=BASE_MS + 1_000, avatar="avA", text=text_a)
        ctrl_1a = resolve(anchors_alice + [u1, sig("b1", room="r_p1", channel="screen", at=BASE_MS, actor="Bob", text=text_a)])
        adv_1a = resolve(anchors_alice + [u1, sig("b1", room="r_p1", channel="screen", at=BASE_MS, actor="Bob", avatar="avB", text=text_a)])
        blk_1a = resolve(anchors_alice + [u1, sig("b1", room="r_p1", channel="screen", at=BASE_MS, actor="Bob", avatar="avB", text=text_a, blocked=True)])
        for label, res_map in (("ctrl_1a", ctrl_1a), ("adv_1a", adv_1a), ("blk_1a", blk_1a)):
            self.assertEqual(res_map["u1"].state, "unknown", label)
            self.assertEqual(res_map["u1"].reason, "conflict", label)
            self.assertEqual(res_map["u1"].name, "", label)

        # Probe 1b: dup_unknown MUST NOT bypass {Bob, Carol}-vs-Alice contradiction (monotonic with single u1)
        notifs = [
            sig("n1", room="r_p1", channel="notification", at=BASE_MS, actor="Bob", text=text_a),
            sig("n2", room="r_p1", channel="notification", at=BASE_MS + 500, actor="Carol", text=text_a),
        ]
        u2 = sig("u2", room="r_p1", channel="screen", at=BASE_MS + 2_000, text=text_a)
        ctrl_1b = resolve(anchors_alice + notifs + [u1])
        adv_1b = resolve(anchors_alice + notifs + [u1, u2])
        self.assertEqual((ctrl_1b["u1"].state, ctrl_1b["u1"].reason), ("unknown", "conflict"))
        self.assertEqual((adv_1b["u1"].state, adv_1b["u1"].reason), ("unknown", "conflict"))
        self.assertEqual(adv_1b["u2"].state, "unknown")

        # Combined F7 + dup_unknown: competing fine sidebar 2 min earlier vetoes Alice's strong avatar
        adv_f7_dup = resolve(anchors_alice + [
            sig("sb_bob", room="r_p1", channel="sidebar", at=BASE_MS - 2 * MINUTE, end=BASE_MS - MINUTE, actor="Bob", text=text_a),
            u1,
            u2,
        ])
        self.assertEqual((adv_f7_dup["u1"].state, adv_f7_dup["u1"].reason), ("unknown", "conflict"))

        # Blocked Alice co-sender alongside active Bob under dup_unknown MUST NOT allow Alice's avatar
        anchors_bob = [
            sig("b_a1", room="r_p1", channel="screen", at=BASE_MS - 12_000, actor="Bob", avatar="avB", text="Bob first anchor text body"),
            sig("b_a2", room="r_p1", channel="screen", at=BASE_MS - 11_000, actor="Bob", avatar="avB", text="Bob second anchor text body"),
        ]
        u2_bob = sig("u2_b", room="r_p1", channel="screen", at=BASE_MS + 2_000, avatar="avB", text=text_a)
        res_blk_dup = resolve(anchors_alice + anchors_bob + [
            sig("n_a_blk", room="r_p1", channel="notification", at=BASE_MS, actor="Alice", text=text_a, blocked=True),
            sig("n_b_ok", room="r_p1", channel="notification", at=BASE_MS + 300, actor="Bob", text=text_a),
            u1,
            u2_bob,
        ])
        self.assertEqual((res_blk_dup["u1"].state, res_blk_dup["u1"].reason), ("unknown", "conflict"))
        self.assertEqual((res_blk_dup["u2_b"].state, res_blk_dup["u2_b"].name, res_blk_dup["u2_b"].routes),
                         ("inferred", "Bob", ("avatar",)))

        # Legitimate avatar-only controls without conflicting text MUST remain inferred
        res_av_only_single = resolve(anchors_alice + [u1])
        self.assertEqual((res_av_only_single["u1"].state, res_av_only_single["u1"].name, res_av_only_single["u1"].routes),
                         ("inferred", "Alice", ("avatar",)))

        res_av_only_dup = resolve(anchors_alice + anchors_bob + [u1, u2_bob])
        self.assertEqual((res_av_only_dup["u1"].state, res_av_only_dup["u1"].name, res_av_only_dup["u1"].routes),
                         ("inferred", "Alice", ("avatar",)))
        self.assertEqual((res_av_only_dup["u2_b"].state, res_av_only_dup["u2_b"].name, res_av_only_dup["u2_b"].routes),
                         ("inferred", "Bob", ("avatar",)))

        # Legitimate duplicate targets where sole notification agrees with u1's avatar: u1 inferred, u2 vetoed
        res_agree_dup = resolve(anchors_alice + [
            sig("n_a", room="r_p1", channel="notification", at=BASE_MS, actor="Alice", text=text_a),
            u1,
            u2,
        ])
        self.assertEqual((res_agree_dup["u1"].state, res_agree_dup["u1"].name, res_agree_dup["u1"].routes),
                         ("inferred", "Alice", ("avatar",)))
        self.assertEqual((res_agree_dup["u2"].state, res_agree_dup["u2"].reason), ("unknown", "duplicate_target"))

    def test_multi_route_evidence_is_bounded_and_traceable(self) -> None:
        text = "所有独立证据通道同时命中同一发言人"
        items = [
            sig("u_all", channel="screen", at=BASE_MS + 10_000, avatar="av_m", text=text),
            sig("s_same", channel="screen", at=BASE_MS + 12_000, actor="Alice", avatar="av_m", text=text),
            sig("ar_1", channel="archive", at=BASE_MS + 5_000, actor="Alice", text=text),
            sig("n_1", channel="notification", at=BASE_MS + 6_000, actor="Alice", text=text),
            sig("c_1", channel="catchup", at=BASE_MS + 6_200, actor="Alice", text=text),
            sig("sb_1", channel="sidebar", at=BASE_MS, end=BASE_MS + MINUTE, actor="Alice", text=text),
        ]
        for i in range(25):
            items.append(sig(f"av_anc_{i}", channel="screen", at=BASE_MS - (i + 1) * MINUTE,
                             actor="Alice", avatar="av_m", text=f"历史确认头像锚点消息编号_{i}_完整正文"))
        res = resolve(items)
        r = res["u_all"]
        self.assertEqual(r.state, "inferred")
        self.assertEqual(r.name, "Alice")
        self.assertEqual(set(r.routes), VALID_ROUTES)
        self.assertLessEqual(len(r.evidence), 8)
        self.assertEqual(len(r.evidence), len(set(r.evidence)))
        self.assertNotIn("u_all", r.evidence)
        known_keys = {x.key for x in items}
        for ev_key in r.evidence:
            self.assertIn(ev_key, known_keys)


class ScaleAndHotDuplicateStressTests(unittest.TestCase):
    def test_4096_distinct_candidates_indexed_resolution(self) -> None:
        count = 4096
        items: list[Signal] = []
        for i in range(count):
            t = BASE_MS + i * 2000
            body = f"自动化规模测试第{i:05d}号独立业务消息正文"
            items.append(sig(f"n_{i}", channel="notification", at=t, actor=f"User_{i % 32}", text=body))
            items.append(sig(f"u_{i}", channel="screen", at=t + 500, text=body))
        t0 = time.monotonic()
        res = resolve(items)
        elapsed = time.monotonic() - t0
        self.assertEqual(len(res), count * 2)
        for i in range(count):
            r = res[f"u_{i}"]
            self.assertEqual(r.state, "inferred")
            self.assertEqual(r.name, f"User_{i % 32}")
            self.assertEqual(r.routes, ("notification",))
            self.assertEqual(r.evidence, (f"n_{i}",))
        self.assertLess(elapsed, 5.0, f"4096 distinct candidates took {elapsed:.2f}s")

    def test_hot_duplicate_text_and_avatar_and_sidebar_stress_non_quadratic(self) -> None:
        count = 4096
        hot_text = "高频重复热点文案用于验证索引算法无二次方退化"
        items: list[Signal] = []
        # 1. 4096 unknown + 4096 notifications all with identical (room, hot_text) in same window
        for i in range(count):
            items.append(sig(f"ht_u_{i}", room="r_hot_text", channel="screen", at=BASE_MS + i, text=hot_text))
            items.append(sig(f"ht_n_{i}", room="r_hot_text", channel="notification", at=BASE_MS + i,
                             actor="Alice", text=hot_text))
        # 2. 4096 confirmed anchors + 4096 unknowns all on identical (room, avatar)
        for i in range(count):
            items.append(sig(f"ha_a_{i}", room="r_hot_av", channel="screen", at=BASE_MS + i * 1000,
                             actor="Bob", avatar="av_hot", text=f"热点头像确认锚点消息编号_{i:05d}"))
            items.append(sig(f"ha_u_{i}", room="r_hot_av", channel="screen", at=BASE_MS + i * 1000 + 500,
                             avatar="av_hot", text=f"热点头像待推断消息编号_{i:05d}"))
        # 3. 4096 overlapping fine sidebar intervals on identical (room, text)
        sb_text = "高频重叠侧栏区间用于验证扫描线索引性能"
        for i in range(count):
            items.append(sig(f"hs_sb_{i}", room="r_hot_sb", channel="sidebar",
                             at=BASE_MS + (i % 100), end=BASE_MS + (i % 100) + MINUTE,
                             actor="Carol", text=sb_text))
        items.append(sig("hs_u", room="r_hot_sb", channel="screen", at=BASE_MS + 500, text=sb_text))

        # 4. 4096 competing fine sidebars 2 min earlier veto Alice notification without quadratic blowup
        sb_cfl_text = "高频冲突侧栏区间用于验证冲突窗口无二次方退化"
        for i in range(count):
            items.append(sig(f"hc_sb_{i}", room="r_hot_sb_cfl", channel="sidebar",
                             at=BASE_MS + (i % 100), end=BASE_MS + (i % 100) + MINUTE,
                             actor="Dave", text=sb_cfl_text))
        items.append(sig("hc_n", room="r_hot_sb_cfl", channel="notification",
                         at=BASE_MS + 2 * MINUTE, actor="Alice", text=sb_cfl_text))
        items.append(sig("hc_u", room="r_hot_sb_cfl", channel="screen",
                         at=BASE_MS + 2 * MINUTE + 5000, text=sb_cfl_text))

        t0 = time.monotonic()
        res = resolve(items)
        elapsed = time.monotonic() - t0

        self.assertEqual(res["ht_u_0"].state, "unknown")
        self.assertEqual(res["ht_u_0"].reason, "duplicate_target")
        self.assertEqual(res[f"ht_u_{count - 1}"].state, "unknown")

        for idx in (0, count // 2, count - 1):
            r = res[f"ha_u_{idx}"]
            self.assertEqual(r.state, "inferred")
            self.assertEqual(r.name, "Bob")
            self.assertEqual(r.routes, ("avatar",))
            self.assertLessEqual(len(r.evidence), 8)
            self.assertGreaterEqual(len(r.evidence), 2)

        self.assertEqual(res["hs_u"].state, "inferred")
        self.assertEqual(res["hs_u"].name, "Carol")
        self.assertEqual(res["hs_u"].routes, ("sidebar",))
        self.assertEqual(len(res["hs_u"].evidence), 1)
        self.assertEqual(res["hc_u"].state, "unknown")
        self.assertEqual(res["hc_u"].reason, "conflict")
        self.assertLess(elapsed, 8.0, f"Hot duplicate stress took {elapsed:.2f}s")


if __name__ == "__main__":
    unittest.main()
