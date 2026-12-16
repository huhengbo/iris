"""p115client 错误翻译：只收拢已知业务/网络异常，程序错误照常冒泡。"""

from __future__ import annotations

import logging
from collections.abc import Callable

import pytest
from p115client.exception import P115OperationalError, P115OSError

from iris_source_115.errors import Cloud115Unavailable, SecurityVerificationRequired
from iris_source_115.p115 import P115Gateway, _translate_errors


def test_known_115_business_error_becomes_unavailable(caplog: pytest.LogCaptureFixture) -> None:
    with (
        caplog.at_level(logging.WARNING, logger="iris_source_115.p115"),
        pytest.raises(Cloud115Unavailable, match="暂时连不上 115，请稍后重试"),
        _translate_errors(),
    ):
        raise P115OperationalError(5, {"state": False, "errno": 990003, "error": "操作失败。"})
    assert "errno=990003" in caplog.text


@pytest.mark.parametrize(
    ("payload", "expected_text"),
    [
        (
            {"state": False, "errno": 230012, "errNo": 230012, "error": "请先验证安全密钥"},
            "115 要求验证安全密钥，请在 115 App 或网页端完成验证后重试",
        ),
        (
            {"state": False, "errno": 320001, "error": "很抱歉,安全密钥不正确"},
            "115 要求验证安全密钥，请在 115 App 或网页端完成验证后重试",
        ),
        (
            {"state": False, "errno": 230099, "error": "当前操作需要安全验证"},
            "115 要求完成安全验证，请在 115 App 或网页端验证后重试",
        ),
    ],
)
def test_security_verification_error_gives_clear_message(
    payload: dict[str, object], expected_text: str, caplog: pytest.LogCaptureFixture
) -> None:
    with (
        caplog.at_level(logging.WARNING, logger="iris_source_115.p115"),
        pytest.raises(SecurityVerificationRequired, match=expected_text),
        _translate_errors(),
    ):
        raise P115OSError(5, payload)
    assert f"errno={payload['errno']}" in caplog.text


def test_unexpected_programming_error_bubbles() -> None:
    with pytest.raises(RuntimeError, match="bug"), _translate_errors():
        raise RuntimeError("bug")


def test_gateway_uses_the_configured_proxy_session(
    real_gateway: Callable[..., P115Gateway],
) -> None:
    from urllib3_future import PoolManager, ProxyManager
    from urllib3_future.contrib.socks import SOCKSProxyManager

    direct = real_gateway()
    assert type(direct._session) is PoolManager

    http = real_gateway("http://127.0.0.1:7890")
    assert isinstance(http._session, ProxyManager)
    assert http._http()["session"] is http._session

    socks = real_gateway("socks5://127.0.0.1:1080")
    assert isinstance(socks._session, SOCKSProxyManager)

    socks.configure(None)
    assert type(socks._session) is PoolManager
