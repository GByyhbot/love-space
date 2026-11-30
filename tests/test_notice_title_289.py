"""2.8.9 通知标题收口：条件内容不许从标题层泄露。

背景：合并令修的是**点击路径**（只跳转不展开），但 `notice_title.py` 的
kind='note' / 'answer' 分支把正文/回答摘录直接拼进标题——标题同时供 App 通知中心、
Web 通知中心、系统推送与企业微信，等于从标题绕过锁定态（yang 真机截图实证）。

口径：
- note → 「对方留了一条留言」，有无正文同文案；
- answer → 「对方回答了情侣问答」；
- 其余 kind 的 2.8.1 明文标题一字不动（本用例对它们做快照）。
"""

from __future__ import annotations

from app.notice_title import build_title

SECRET = '希望老公天天开心，你永远独一无二'
ANSWER_SECRET = '因为她笑起来像三月的风'


def test_note_title_has_no_excerpt():
    title = build_title('note', {'content': SECRET})
    assert title == '对方留了一条留言'
    # 正文任意片段都不许出现在标题里
    for frag in ['希望', '老公', '天天开心', '独一无二', SECRET]:
        assert frag not in title


def test_note_title_without_content_is_same_text():
    assert build_title('note', {}) == '对方留了一条留言'
    assert build_title('note', {'content': '   '}) == '对方留了一条留言'


def test_answer_title_has_no_answer_excerpt():
    title = build_title('answer', {}, answer_text=ANSWER_SECRET)
    assert title == '对方回答了情侣问答'
    for frag in ['三月', '风', ANSWER_SECRET]:
        assert frag not in title


def test_other_kinds_keep_plain_titles():
    """其余 kind 维持 2.8.1 明文设计（快照）——本批不许顺手改。"""
    assert build_title('album', {'title': '夏日'}) == '对方新建了相册「夏日」'
    assert build_title('anniversary', {'title': '在一起'}) == '对方添加了纪念日「在一起」'
    assert build_title('check', {'title': '早睡'}) == '对方完成了打卡「早睡」'
    # wish 原文是「：」不是「」，照实快照（本次未动）
    assert build_title('wish', {'title': '看海'}) == '对方添加了一个共同愿望：看海'
