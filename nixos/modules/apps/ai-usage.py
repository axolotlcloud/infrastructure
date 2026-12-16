#!/usr/bin/env python3
"""Print current usage and quota limits for AI providers on the devbox."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import os
import sqlite3
import sys
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlparse
import urllib.request

DEFAULT_TIMEOUT = 5.0
PROVIDER_ORDER = ("claude", "gemini", "copilot", "opencode")


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Refuse redirects so Bearer tokens are never sent to another host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise HTTPError(req.full_url, code, f"unexpected redirect ({code})", headers, fp)


_HTTP_OPENER = urllib.request.build_opener(_NoRedirectHandler)


class ProviderHTTPStatusError(Exception):
    def __init__(self, status: int, detail: str = "") -> None:
        super().__init__(f"HTTP {status}" + (f": {detail}" if detail else ""))
        self.status = status


def _now_utc() -> datetime:
    return datetime.now(timezone.utc)


def _parse_iso(value: str | None) -> datetime | None:
    if not value or not isinstance(value, str):
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def _iso_utc(value: str | None) -> str | None:
    dt = _parse_iso(value)
    if dt is None:
        return None
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def _host_allowed(hostname: str, allowed_hosts: tuple[str, ...]) -> bool:
    host = hostname.lower()
    for pattern in allowed_hosts:
        if pattern.startswith("*."):
            suffix = pattern[1:]
            if host.endswith(suffix) and len(host) > len(suffix):
                return True
        elif host == pattern:
            return True
    return False


def _http_json(
    url: str,
    *,
    headers: dict[str, str],
    allowed_hosts: tuple[str, ...],
    timeout: float,
    method: str = "GET",
    body: dict[str, Any] | None = None,
) -> Any:
    parsed = urlparse(url)
    if parsed.scheme != "https" or not parsed.hostname:
        raise ValueError("refusing non-HTTPS request")
    if not _host_allowed(parsed.hostname, allowed_hosts):
        raise ValueError(f"refusing request to disallowed host {parsed.hostname}")

    data = None
    req_headers = dict(headers)
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        req_headers.setdefault("Content-Type", "application/json")

    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with _HTTP_OPENER.open(req, timeout=timeout) as resp:
            raw = resp.read()
    except HTTPError as exc:
        raise ProviderHTTPStatusError(exc.code) from None
    except URLError as exc:
        reason = getattr(exc, "reason", None)
        if isinstance(reason, TimeoutError) or "timed out" in str(reason).lower():
            raise RuntimeError("request timed out") from None
        raise RuntimeError("network error") from None
    except TimeoutError:
        raise RuntimeError("request timed out") from None

    try:
        return json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise RuntimeError("invalid JSON response") from None


def _round_pct(value: float) -> float:
    clamped = max(0.0, min(100.0, float(value)))
    return round(clamped, 1)


def _fmt_pct(value: float) -> str:
    rounded = round(float(value), 1)
    if rounded.is_integer():
        return f"{int(rounded)}%"
    return f"{rounded:.1f}%"


def _fmt_num(value: int | float) -> str:
    fval = float(value)
    if fval.is_integer():
        return f"{int(fval):,}"
    return f"{fval:,.2f}"


def _fmt_money(amount: float, currency: str) -> str:
    if currency.upper() == "USD":
        return f"${amount:,.2f}"
    return f"{amount:,.2f} {currency.upper()}"


def _make_window(
    name: str,
    *,
    used: int | float | None = None,
    limit: int | float | None = None,
    remaining: int | float | None = None,
    overage: int | float | None = None,
    unit: str = "percent",
    currency: str | None = None,
    used_percent: float | None = None,
    remaining_percent: float | None = None,
    unlimited: bool = False,
    rate_limited: bool = False,
    resets_at: str | None = None,
) -> dict[str, Any]:
    return {
        "name": name,
        "used": used,
        "limit": limit,
        "remaining": remaining,
        "overage": overage,
        "unit": unit,
        "currency": currency,
        "used_percent": used_percent,
        "remaining_percent": remaining_percent,
        "unlimited": unlimited,
        "rate_limited": rate_limited,
        "resets_at": _iso_utc(resets_at),
    }


def _provider_error(
    provider_id: str,
    name: str,
    message: str,
    *,
    plan: str | None = None,
    status: str = "error",
    local_usage: dict[str, Any] | None = None,
) -> dict[str, Any]:
    return {
        "id": provider_id,
        "name": name,
        "plan": plan,
        "status": status,
        "error": message,
        "windows": [],
        "local_usage": local_usage,
    }


def _not_signed_in(cli: str) -> str:
    return f"not signed in or token expired, run {cli} to sign in"


def _format_claude_plan(sub_type: str | None) -> str | None:
    if not sub_type:
        return None
    mapping = {
        "pro": "Pro",
        "max": "Max",
        "team": "Team",
        "enterprise": "Enterprise",
        "free": "Free",
    }
    return mapping.get(sub_type.lower(), sub_type.replace("_", " ").title())


def fetch_claude(timeout: float) -> dict[str, Any]:
    config_dir = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    cred_path = os.path.join(config_dir, ".credentials.json")
    try:
        with open(cred_path, "r", encoding="utf-8") as fh:
            creds = json.load(fh)
    except (OSError, json.JSONDecodeError):
        return _provider_error("claude", "Claude", _not_signed_in("claude"))

    oauth = creds.get("claudeAiOauth") if isinstance(creds, dict) else None
    if not isinstance(oauth, dict):
        return _provider_error("claude", "Claude", _not_signed_in("claude"))

    plan = _format_claude_plan(oauth.get("subscriptionType"))
    token = oauth.get("accessToken")
    expires_at = oauth.get("expiresAt")
    now_ms = int(_now_utc().timestamp() * 1000)
    if not token or not isinstance(token, str):
        return _provider_error("claude", "Claude", _not_signed_in("claude"), plan=plan)
    if isinstance(expires_at, (int, float)) and expires_at <= now_ms:
        return _provider_error("claude", "Claude", _not_signed_in("claude"), plan=plan)

    try:
        data = _http_json(
            "https://api.anthropic.com/api/oauth/usage",
            headers={
                "Authorization": f"Bearer {token}",
                "anthropic-beta": "oauth-2025-04-20",
                "Accept": "application/json",
                "User-Agent": "claude-code/2.1.332",
            },
            allowed_hosts=("api.anthropic.com",),
            timeout=timeout,
        )
    except ProviderHTTPStatusError as exc:
        if exc.status in (401, 403):
            return _provider_error("claude", "Claude", _not_signed_in("claude"), plan=plan)
        return _provider_error("claude", "Claude", f"API error (HTTP {exc.status})", plan=plan)
    except Exception as exc:
        return _provider_error("claude", "Claude", str(exc), plan=plan)

    if not isinstance(data, dict):
        return _provider_error("claude", "Claude", "unexpected response format", plan=plan)

    window_defs = (
        ("five_hour", "5h"),
        ("seven_day", "weekly"),
        ("seven_day_sonnet", "weekly (Sonnet)"),
        ("seven_day_opus", "weekly (Opus)"),
        ("seven_day_oauth_apps", "weekly (OAuth)"),
        ("seven_day_cowork", "weekly (Cowork)"),
    )

    windows: list[dict[str, Any]] = []
    for key, label in window_defs:
        entry = data.get(key)
        if not isinstance(entry, dict):
            continue
        util = entry.get("utilization_precise")
        if not isinstance(util, (int, float)):
            util = entry.get("utilization")
        if not isinstance(util, (int, float)):
            continue
        used_pct = _round_pct(util)
        rem_pct = _round_pct(100.0 - used_pct)
        windows.append(
            _make_window(
                label,
                unit="percent",
                used_percent=used_pct,
                remaining_percent=rem_pct,
                rate_limited=used_pct >= 100.0,
                resets_at=entry.get("resets_at"),
            )
        )

    extra = data.get("extra_usage")
    if isinstance(extra, dict) and extra.get("is_enabled") is True:
        currency = str(extra.get("currency") or "USD")
        used_cents = extra.get("used_credits")
        limit_cents = extra.get("monthly_limit")
        util = extra.get("utilization")
        used_amt = round(float(used_cents) / 100.0, 2) if isinstance(used_cents, (int, float)) else None
        limit_amt = (
            round(float(limit_cents) / 100.0, 2) if isinstance(limit_cents, (int, float)) else None
        )
        rem_amt = (
            round(max(0.0, limit_amt - used_amt), 2)
            if used_amt is not None and limit_amt is not None
            else None
        )
        used_pct = _round_pct(util) if isinstance(util, (int, float)) else None
        rem_pct = _round_pct(100.0 - used_pct) if used_pct is not None else None
        windows.append(
            _make_window(
                "extra (monthly)",
                used=used_amt,
                limit=limit_amt,
                remaining=rem_amt,
                unit="currency",
                currency=currency,
                used_percent=used_pct,
                remaining_percent=rem_pct,
                unlimited=limit_amt is None,
            )
        )

    if not windows:
        return _provider_error("claude", "Claude", "no quota windows returned", plan=plan)

    return {
        "id": "claude",
        "name": "Claude",
        "plan": plan,
        "status": "ok",
        "error": None,
        "windows": windows,
        "local_usage": None,
    }


def _short_gemini_group(display_name: str | None) -> str:
    if not display_name:
        return ""
    lower = display_name.lower()
    if "claude" in lower and "gpt" in lower:
        return "Claude/GPT"
    if lower == "gemini models":
        return "Gemini"
    if display_name.endswith(" models"):
        return display_name[: -len(" models")]
    return display_name


def _summarize_model_buckets(
    buckets: list[dict[str, Any]], prefix: str, label: str
) -> dict[str, Any] | None:
    matching = [
        b
        for b in buckets
        if isinstance(b, dict)
        and isinstance(b.get("modelId"), str)
        and b["modelId"].lower().startswith(prefix)
        and isinstance(b.get("remainingFraction"), (int, float))
    ]
    if not matching:
        return None

    min_rem = min(float(b["remainingFraction"]) for b in matching)
    # Pick the earliest reset time among buckets at the lowest remaining fraction.
    reset_candidates = [
        _parse_iso(b.get("resetTime"))
        for b in matching
        if float(b["remainingFraction"]) <= min_rem + 1e-6
    ]
    valid_resets = [dt for dt in reset_candidates if dt is not None]
    earliest_reset = min(valid_resets).strftime("%Y-%m-%dT%H:%M:%SZ") if valid_resets else None

    rem_pct = _round_pct(min_rem * 100.0)
    used_pct = _round_pct((1.0 - min_rem) * 100.0)
    return _make_window(
        label,
        unit="percent",
        used_percent=used_pct,
        remaining_percent=rem_pct,
        rate_limited=min_rem <= 0.0,
        resets_at=earliest_reset,
    )


def fetch_gemini(timeout: float) -> dict[str, Any]:
    token_path = os.path.expanduser("~/.gemini/antigravity-cli/antigravity-oauth-token")
    try:
        with open(token_path, "r", encoding="utf-8") as fh:
            raw = json.load(fh)
    except (OSError, json.JSONDecodeError):
        return _provider_error("gemini", "Gemini", _not_signed_in("agy"))

    tok_obj = raw.get("token") if isinstance(raw, dict) else None
    if not isinstance(tok_obj, dict):
        return _provider_error("gemini", "Gemini", _not_signed_in("agy"))

    token = tok_obj.get("access_token")
    expiry = _parse_iso(tok_obj.get("expiry"))
    if not token or not isinstance(token, str):
        return _provider_error("gemini", "Gemini", _not_signed_in("agy"))
    if expiry is not None and expiry <= _now_utc():
        return _provider_error("gemini", "Gemini", _not_signed_in("agy"))

    base = "https://daily-cloudcode-pa.googleapis.com"
    allowed = ("daily-cloudcode-pa.googleapis.com",)
    # The backend gates the "Gemini Models" summary group (5h + weekly) on the
    # 3-segment CLI User-Agent format (antigravity/cli/<version>); legacy
    # "antigravity/<version>" User-Agents only receive "Claude and GPT models".
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
        "User-Agent": "antigravity/cli/1.5.21 (os_type=linux; arch=amd64)",
    }

    try:
        lca = _http_json(
            f"{base}/v1internal:loadCodeAssist",
            headers=headers,
            allowed_hosts=allowed,
            timeout=timeout,
            method="POST",
            body={"metadata": {"ideType": "ANTIGRAVITY"}},
        )
    except ProviderHTTPStatusError as exc:
        if exc.status in (401, 403):
            return _provider_error("gemini", "Gemini", _not_signed_in("agy"))
        return _provider_error("gemini", "Gemini", f"API error (HTTP {exc.status})")
    except Exception as exc:
        return _provider_error("gemini", "Gemini", str(exc))

    if not isinstance(lca, dict):
        return _provider_error("gemini", "Gemini", "unexpected response format")

    paid_tier = lca.get("paidTier") if isinstance(lca.get("paidTier"), dict) else {}
    current_tier = lca.get("currentTier") if isinstance(lca.get("currentTier"), dict) else {}
    plan = paid_tier.get("name") or current_tier.get("name")
    project = lca.get("cloudaicompanionProject")
    if not project or not isinstance(project, str):
        return _provider_error("gemini", "Gemini", "no Antigravity project returned", plan=plan)

    summary_resp: dict[str, Any] | None = None
    quota_resp: dict[str, Any] | None = None
    errors: list[str] = []

    def _call(path: str) -> Any:
        return _http_json(
            f"{base}{path}",
            headers=headers,
            allowed_hosts=allowed,
            timeout=timeout,
            method="POST",
            body={"project": project},
        )

    with ThreadPoolExecutor(max_workers=2) as pool:
        f_summary = pool.submit(_call, "/v1internal:retrieveUserQuotaSummary")
        f_quota = pool.submit(_call, "/v1internal:retrieveUserQuota")
        for label, fut in (("summary", f_summary), ("quota", f_quota)):
            try:
                res = fut.result()
                if isinstance(res, dict):
                    if label == "summary":
                        summary_resp = res
                    else:
                        quota_resp = res
            except ProviderHTTPStatusError as exc:
                if exc.status in (401, 403):
                    return _provider_error("gemini", "Gemini", _not_signed_in("agy"), plan=plan)
                errors.append(f"HTTP {exc.status}")
            except Exception as exc:
                errors.append(str(exc))

    windows: list[dict[str, Any]] = []
    has_gemini_group = False

    if summary_resp and isinstance(summary_resp.get("groups"), list):
        order_key = {"5h": 0, "weekly": 1, "monthly": 2}
        for group in summary_resp["groups"]:
            if not isinstance(group, dict):
                continue
            group_name = _short_gemini_group(group.get("displayName"))
            if "gemini" in group_name.lower():
                has_gemini_group = True
            buckets = group.get("buckets")
            if not isinstance(buckets, list):
                continue
            sorted_buckets = sorted(
                (b for b in buckets if isinstance(b, dict)),
                key=lambda b: (order_key.get(str(b.get("window", "")).lower(), 9), str(b.get("window", ""))),
            )
            for bucket in sorted_buckets:
                rem = bucket.get("remainingFraction")
                if not isinstance(rem, (int, float)):
                    continue
                win_raw = str(bucket.get("window") or bucket.get("displayName") or "quota")
                win_label = f"{win_raw} ({group_name})" if group_name else win_raw
                rem_pct = _round_pct(float(rem) * 100.0)
                used_pct = _round_pct((1.0 - float(rem)) * 100.0)
                windows.append(
                    _make_window(
                        win_label,
                        unit="percent",
                        used_percent=used_pct,
                        remaining_percent=rem_pct,
                        rate_limited=float(rem) <= 0.0,
                        resets_at=bucket.get("resetTime"),
                    )
                )

    raw_buckets = quota_resp.get("buckets") if isinstance(quota_resp, dict) else None
    if isinstance(raw_buckets, list):
        if not has_gemini_group:
            gem_win = _summarize_model_buckets(raw_buckets, "gemini-", "5h (Gemini)")
            if gem_win is not None:
                windows.append(gem_win)
        if not windows:
            claude_win = _summarize_model_buckets(raw_buckets, "claude-", "Claude")
            if claude_win is not None:
                windows.append(claude_win)

    if not windows:
        err = errors[0] if errors else "no quota windows returned"
        return _provider_error("gemini", "Gemini", f"API error ({err})", plan=plan)

    return {
        "id": "gemini",
        "name": "Gemini",
        "plan": plan,
        "status": "ok",
        "error": None,
        "windows": windows,
        "local_usage": None,
    }


def _format_copilot_plan(plan: str | None) -> str | None:
    if not plan:
        return None
    mapping = {
        "individual": "Pro",
        "individual_free": "Free",
        "free": "Free",
        "pro": "Pro",
        "pro_plus": "Pro+",
        "business": "Business",
        "enterprise": "Enterprise",
    }
    return mapping.get(plan.lower(), plan.replace("_", " ").title())


# AI credits each seat adds to the organization's shared monthly pool under
# usage-based billing. The per-user API doesn't report them.
# https://docs.github.com/en/copilot/concepts/billing/usage-based-billing-for-organizations-and-enterprises
COPILOT_INCLUDED_CREDITS = {"business": 1900}


def _copilot_snapshot_window(
    label: str,
    snap: dict[str, Any],
    resets_at: str | None,
    *,
    token_based_billing: bool = False,
    plan_key: str | None = None,
) -> dict[str, Any] | None:
    unlimited = bool(snap.get("unlimited"))
    credits_used = snap.get("credits_used")
    if unlimited:
        if isinstance(credits_used, (int, float)):
            used_credits = int(credits_used) if float(credits_used).is_integer() else round(float(credits_used), 2)
            included = COPILOT_INCLUDED_CREDITS.get((plan_key or "").lower())
            if included:
                used_pct = _round_pct((used_credits / included) * 100.0)
                return _make_window(
                    "monthly (AI credits)",
                    used=used_credits,
                    limit=included,
                    remaining=max(0, included - used_credits),
                    overage=max(0, used_credits - included) or None,
                    unit="credits",
                    used_percent=used_pct,
                    remaining_percent=_round_pct(max(0.0, 100.0 - used_pct)),
                    resets_at=resets_at,
                )
            return _make_window(
                "monthly (AI credits)",
                used=used_credits,
                unit="credits",
                unlimited=True,
                resets_at=resets_at,
            )
        if token_based_billing:
            return _make_window(
                "monthly (AI credits)",
                unit="credits",
                unlimited=True,
                resets_at=resets_at,
            )
        return _make_window(
            label,
            unit="requests",
            unlimited=True,
            resets_at=resets_at,
        )

    entitlement = snap.get("entitlement")
    remaining = snap.get("remaining")
    overage = snap.get("overage_count")
    pct_rem_raw = snap.get("percent_remaining")

    used = None
    if isinstance(entitlement, (int, float)) and isinstance(remaining, (int, float)):
        used = max(0, entitlement - remaining)

    if isinstance(pct_rem_raw, (int, float)):
        rem_pct = _round_pct(pct_rem_raw)
        used_pct = _round_pct(100.0 - pct_rem_raw)
    elif isinstance(entitlement, (int, float)) and entitlement > 0 and used is not None:
        used_pct = _round_pct((used / entitlement) * 100.0)
        rem_pct = _round_pct(100.0 - used_pct)
    else:
        used_pct = None
        rem_pct = None

    overage_val = overage if isinstance(overage, (int, float)) and overage > 0 else None
    rate_limited = (
        isinstance(remaining, (int, float))
        and remaining <= 0
        and not bool(snap.get("overage_permitted"))
    )

    return _make_window(
        label,
        used=used,
        limit=entitlement if isinstance(entitlement, (int, float)) else None,
        remaining=remaining if isinstance(remaining, (int, float)) else None,
        overage=overage_val,
        unit="requests",
        used_percent=used_pct,
        remaining_percent=rem_pct,
        unlimited=False,
        rate_limited=rate_limited,
        resets_at=resets_at,
    )


def fetch_copilot(timeout: float) -> dict[str, Any]:
    token = os.environ.get("COPILOT_GITHUB_TOKEN", "").strip()
    if not token:
        config_home = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
        token_path = os.path.join(config_home, "copilot", "token")
        try:
            with open(token_path, "r", encoding="utf-8") as fh:
                token = fh.read().strip()
        except OSError:
            token = ""

    if not token:
        return _provider_error("copilot", "Copilot", _not_signed_in("copilot-login"))

    try:
        data = _http_json(
            "https://api.github.com/copilot_internal/user",
            headers={
                "Authorization": f"Bearer {token}",
                "Accept": "application/json",
                "X-GitHub-Api-Version": "2025-05-01",
                "User-Agent": "GitHubCopilotChat/0.26.7",
            },
            allowed_hosts=("api.github.com",),
            timeout=timeout,
        )
    except ProviderHTTPStatusError as exc:
        if exc.status in (401, 403):
            return _provider_error("copilot", "Copilot", _not_signed_in("copilot-login"))
        return _provider_error("copilot", "Copilot", f"API error (HTTP {exc.status})")
    except Exception as exc:
        return _provider_error("copilot", "Copilot", str(exc))

    if not isinstance(data, dict):
        return _provider_error("copilot", "Copilot", "unexpected response format")

    plan = _format_copilot_plan(data.get("copilot_plan"))
    resets_at = data.get("quota_reset_date_utc") or data.get("quota_reset_date")
    tbb = bool(data.get("token_based_billing"))

    windows: list[dict[str, Any]] = []
    snapshots = data.get("quota_snapshots")
    if isinstance(snapshots, dict):
        premium = snapshots.get("premium_interactions")
        if isinstance(premium, dict):
            win = _copilot_snapshot_window(
                "monthly (premium)",
                premium,
                resets_at,
                token_based_billing=tbb or bool(premium.get("token_based_billing")),
                plan_key=data.get("copilot_plan") if isinstance(data.get("copilot_plan"), str) else None,
            )
            if win is not None:
                windows.append(win)
        for key, label in (("chat", "monthly (chat)"), ("completions", "monthly (completions)")):
            snap = snapshots.get(key)
            if isinstance(snap, dict) and not snap.get("unlimited"):
                win = _copilot_snapshot_window(label, snap, resets_at)
                if win is not None:
                    windows.append(win)
    elif isinstance(data.get("limited_user_quotas"), dict):
        monthly = data.get("monthly_quotas") if isinstance(data.get("monthly_quotas"), dict) else {}
        reset_date = data.get("limited_user_reset_date") or resets_at
        for key, rem in data["limited_user_quotas"].items():
            lim = monthly.get(key)
            if isinstance(rem, (int, float)) and isinstance(lim, (int, float)) and lim > 0:
                used = max(0, lim - rem)
                used_pct = _round_pct((used / lim) * 100.0)
                windows.append(
                    _make_window(
                        f"monthly ({key})",
                        used=used,
                        limit=lim,
                        remaining=rem,
                        unit="requests",
                        used_percent=used_pct,
                        remaining_percent=_round_pct(100.0 - used_pct),
                        rate_limited=rem <= 0,
                        resets_at=reset_date,
                    )
                )

    if not windows:
        return _provider_error("copilot", "Copilot", "no quota snapshots returned", plan=plan)

    return {
        "id": "copilot",
        "name": "Copilot",
        "plan": plan,
        "status": "ok",
        "error": None,
        "windows": windows,
        "local_usage": None,
    }


def _read_opencode_local_usage(db_path: str) -> dict[str, Any] | None:
    try:
        con = sqlite3.connect(f"file:{quote(db_path)}?mode=ro", uri=True, timeout=2.0)
        try:
            row = con.execute(
                """
                SELECT
                    COUNT(*),
                    COALESCE(SUM(
                        tokens_input + tokens_output + tokens_reasoning
                        + tokens_cache_read + tokens_cache_write
                    ), 0),
                    COALESCE(SUM(cost), 0.0)
                FROM session_v2
                """
            ).fetchone()
        finally:
            con.close()
    except sqlite3.Error:
        return None
    if not row:
        return None
    return {
        "sessions": int(row[0]),
        "tokens": int(row[1]),
        "cost_usd": round(float(row[2]), 4),
    }


def fetch_opencode(timeout: float) -> dict[str, Any]:
    data_home = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    db_path = os.path.join(data_home, "opencode", "opencode.db")
    if not os.path.isfile(db_path):
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))

    try:
        con = sqlite3.connect(f"file:{quote(db_path)}?mode=ro", uri=True, timeout=2.0)
        try:
            row = con.execute(
                "SELECT value FROM credential WHERE integration_id = 'opencode' AND active = 1 LIMIT 1"
            ).fetchone()
        finally:
            con.close()
    except sqlite3.Error:
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))

    if not row or not isinstance(row[0], str):
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))

    try:
        cred = json.loads(row[0])
    except json.JSONDecodeError:
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))

    if not isinstance(cred, dict):
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))

    token = cred.get("access") or cred.get("key")
    expires = cred.get("expires")
    now_ms = int(_now_utc().timestamp() * 1000)
    if not token or not isinstance(token, str):
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))
    if isinstance(expires, (int, float)) and expires <= now_ms:
        return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))

    meta = cred.get("metadata") if isinstance(cred.get("metadata"), dict) else {}
    server = meta.get("server") or "https://opencode.ai"
    parsed = urlparse(str(server))
    if parsed.scheme != "https" or not parsed.hostname:
        return _provider_error("opencode", "OpenCode", "invalid OpenCode server URL")
    origin = f"https://{parsed.hostname}" + (f":{parsed.port}" if parsed.port else "")

    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
        "User-Agent": "opencode/2.4.1",
    }
    org_id = meta.get("orgID")
    if isinstance(org_id, str) and org_id:
        headers["x-opencode-org-id"] = org_id

    try:
        data = _http_json(
            f"{origin}/zen/go/v1/usage",
            headers=headers,
            allowed_hosts=("opencode.ai", "*.opencode.ai"),
            timeout=timeout,
        )
    except ProviderHTTPStatusError as exc:
        if exc.status == 401:
            return _provider_error("opencode", "OpenCode", _not_signed_in("opencode"))
        if exc.status == 403:
            local = _read_opencode_local_usage(db_path)
            msg = "no active OpenCode Go subscription"
            if local is not None:
                msg += (
                    f" (local: {local['sessions']} sessions, "
                    f"{local['tokens']:,} tokens, ${local['cost_usd']:.2f})"
                )
            return _provider_error(
                "opencode",
                "OpenCode",
                msg,
                status="unavailable",
                local_usage=local,
            )
        return _provider_error("opencode", "OpenCode", f"API error (HTTP {exc.status})")
    except Exception as exc:
        return _provider_error("opencode", "OpenCode", str(exc))

    usage = data.get("usage") if isinstance(data, dict) else None
    if not isinstance(usage, dict):
        return _provider_error("opencode", "OpenCode", "unexpected response format", plan="Go")

    windows: list[dict[str, Any]] = []
    for key, label in (("rolling", "5h"), ("weekly", "weekly"), ("monthly", "monthly")):
        entry = usage.get(key)
        if not isinstance(entry, dict):
            continue
        pct = entry.get("percent")
        if not isinstance(pct, (int, float)):
            continue
        used_pct = _round_pct(pct)
        rem_pct = _round_pct(100.0 - used_pct)
        windows.append(
            _make_window(
                label,
                unit="percent",
                used_percent=used_pct,
                remaining_percent=rem_pct,
                rate_limited=entry.get("status") == "rate-limited",
                resets_at=entry.get("resetsAt"),
            )
        )

    if not windows:
        return _provider_error("opencode", "OpenCode", "no quota windows returned", plan="Go")

    return {
        "id": "opencode",
        "name": "OpenCode",
        "plan": "Go",
        "status": "ok",
        "error": None,
        "windows": windows,
        "local_usage": None,
    }


def _format_reset(resets_at: str | None, now: datetime) -> str:
    dt = _parse_iso(resets_at)
    if dt is None:
        return "-"
    local_dt = dt.astimezone()
    tz_name = local_dt.tzname() or "UTC"
    delta_secs = int((dt - now).total_seconds())
    if delta_secs <= 0:
        rel = "now"
    else:
        days, rem = divmod(delta_secs, 86400)
        hours, rem = divmod(rem, 3600)
        mins = rem // 60
        if days > 0:
            rel = f"in {days}d {hours}h" if hours > 0 else f"in {days}d"
        elif hours > 0:
            rel = f"in {hours}h {mins}m" if mins > 0 else f"in {hours}h"
        elif mins > 0:
            rel = f"in {mins}m"
        else:
            rel = "in <1m"
    return f"{local_dt.strftime('%Y-%m-%d %H:%M')} {tz_name} ({rel})"


def _format_used_and_limit(win: dict[str, Any]) -> tuple[str, str]:
    unit = win.get("unit")
    used = win.get("used")
    limit = win.get("limit")
    remaining = win.get("remaining")
    overage = win.get("overage")
    used_pct = win.get("used_percent")
    rem_pct = win.get("remaining_percent")
    unlimited = bool(win.get("unlimited"))
    rate_limited = bool(win.get("rate_limited"))

    if unit == "credits":
        used_str = f"{_fmt_num(used)} credits" if isinstance(used, (int, float)) else "-"
        if isinstance(overage, (int, float)) and overage > 0:
            used_str = f"{used_str} (+{_fmt_num(overage)} over)"
        limit_str = (
            "unlimited"
            if unlimited
            else (_fmt_num(limit) if isinstance(limit, (int, float)) else "-")
        )
        return used_str, limit_str

    if unit == "currency":
        cur = str(win.get("currency") or "USD")
        used_str = _fmt_money(float(used), cur) if isinstance(used, (int, float)) else "-"
        if isinstance(used_pct, (int, float)):
            used_str = f"{used_str} ({_fmt_pct(used_pct)})"
        if unlimited or not isinstance(limit, (int, float)):
            limit_str = "unlimited"
        else:
            limit_str = _fmt_money(float(limit), cur)
            if isinstance(remaining, (int, float)):
                limit_str = f"{limit_str} ({_fmt_money(float(remaining), cur)} left)"
        return used_str, limit_str

    if unit == "requests":
        if unlimited:
            used_str = _fmt_num(used) if isinstance(used, (int, float)) else "-"
            return used_str, "unlimited"
        if isinstance(used, (int, float)):
            used_str = _fmt_num(used)
            if isinstance(overage, (int, float)) and overage > 0:
                used_str = f"{used_str} (+{_fmt_num(overage)} over)"
            elif isinstance(used_pct, (int, float)):
                used_str = f"{used_str} ({_fmt_pct(used_pct)})"
        elif isinstance(used_pct, (int, float)):
            used_str = _fmt_pct(used_pct)
        else:
            used_str = "-"

        if isinstance(limit, (int, float)):
            limit_str = _fmt_num(limit)
            if isinstance(remaining, (int, float)):
                limit_str = f"{limit_str} ({_fmt_num(remaining)} left)"
        elif isinstance(rem_pct, (int, float)):
            limit_str = f"{_fmt_pct(rem_pct)} left"
        else:
            limit_str = "-"
        if rate_limited:
            limit_str = f"{limit_str} [limited]"
        return used_str, limit_str

    used_str = _fmt_pct(used_pct) if isinstance(used_pct, (int, float)) else "-"
    limit_str = f"{_fmt_pct(rem_pct)} left" if isinstance(rem_pct, (int, float)) else "-"
    if rate_limited:
        limit_str = f"{limit_str} [limited]"
    return used_str, limit_str


def render_table(providers: list[dict[str, Any]], now: datetime) -> str:
    headers = ("PROVIDER", "WINDOW", "USED", "RESETS AT")
    entries: list[tuple[str, tuple[str, ...] | str]] = []
    data_rows: list[tuple[str, str, str, str]] = [headers]

    for prov in providers:
        label = prov["name"]
        if prov.get("plan"):
            label = f"{label} ({prov['plan']})"
        windows = prov.get("windows") or []
        if prov.get("status") != "ok" or not windows:
            err = prov.get("error") or "unavailable"
            entries.append((label, err))
            data_rows.append((label, "", "", ""))
            continue
        for idx, win in enumerate(windows):
            used_str, _ = _format_used_and_limit(win)
            if win.get("rate_limited"):
                used_str = f"{used_str} [limited]"
            reset_str = _format_reset(win.get("resets_at"), now)
            if not win.get("resets_at") and win.get("used_percent") == 0:
                # Rolling windows only get a reset time once usage starts.
                reset_str = "starts on first use"
            row = (label if idx == 0 else "", win["name"], used_str, reset_str)
            entries.append((label, row))
            data_rows.append(row)

    widths = [max(len(r[i]) for r in data_rows) for i in range(len(headers))]

    lines = [
        "  ".join(headers[i].ljust(widths[i]) for i in range(len(headers))).rstrip()
    ]
    for label, payload in entries:
        if isinstance(payload, str):
            lines.append(f"{label.ljust(widths[0])}  {payload}")
        else:
            line = "  ".join(payload[i].ljust(widths[i]) for i in range(len(payload))).rstrip()
            lines.append(line)
    return "\n".join(lines)


def collect_usage(selected: list[str], timeout: float) -> list[dict[str, Any]]:
    fetchers = {
        "claude": fetch_claude,
        "gemini": fetch_gemini,
        "copilot": fetch_copilot,
        "opencode": fetch_opencode,
    }
    results: dict[str, dict[str, Any]] = {}
    with ThreadPoolExecutor(max_workers=len(selected)) as pool:
        futures = {name: pool.submit(fetchers[name], timeout) for name in selected}
        for name, fut in futures.items():
            try:
                results[name] = fut.result()
            except Exception as exc:
                results[name] = _provider_error(name, name.title(), str(exc))
    return [results[name] for name in selected]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="ai-usage",
        description="Show current usage and quota limits for AI providers on this devbox.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Output machine-readable JSON.",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT,
        help=f"Per-request HTTP timeout in seconds (default: {DEFAULT_TIMEOUT:g}).",
    )
    parser.add_argument(
        "--provider",
        action="append",
        choices=PROVIDER_ORDER,
        help="Query only the named provider (may be repeated).",
    )
    args = parser.parse_args(argv)

    if args.timeout <= 0:
        parser.error("--timeout must be positive")

    selected = list(dict.fromkeys(args.provider)) if args.provider else list(PROVIDER_ORDER)
    now = _now_utc()
    providers = collect_usage(selected, args.timeout)

    if args.as_json:
        payload = {
            "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "providers": providers,
        }
        print(json.dumps(payload, indent=2))
    else:
        print(render_table(providers, now))
    return 0


if __name__ == "__main__":
    sys.exit(main())
