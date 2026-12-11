"""Read-only Muse Gadget subscriptions feeding the durable Huawei push outbox.

The SDK is imported lazily. It requires an already paired device, not merely an
mgst maker token. Run this module as a supervised, persistent Linux process for
continuous subscriptions. The private FunctionGraph handler is a bounded
alternative; a timer's disconnected gaps are not guaranteed to replay.
"""
import asyncio
from collections import OrderedDict
from contextlib import suppress
import inspect
import logging
import os
import secrets
import signal
import time
import unicodedata

from sdk_store import ID, SdkStore
from storage import REPLY_TTL

LOG = logging.getLogger(__name__)
RELOAD_SECONDS = 10
LEASE_RENEW_SECONDS = 10
TOKEN_REFRESH_SECONDS = 3 * 3600
MAX_CACHED_REPLIES = 128
MAX_PREVIEW_CHARS = 120
MAX_TEXT_CHARS = 4096


class ReceiverFailure(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.code = code


def clean_preview(value):
    if not isinstance(value, str):
        return ""
    return "".join(c for c in value if c in "\n\t" or unicodedata.category(c) not in ("Cc", "Cs"))[:MAX_PREVIEW_CHARS]


def transcript_text(transcript, reply_id):
    if isinstance(transcript, str):
        return transcript[:MAX_TEXT_CHARS]
    if not isinstance(transcript, dict) or not isinstance(transcript.get("messages"), list):
        return ""
    for message in reversed(transcript["messages"][-128:]):
        if not isinstance(message, dict) or message.get("role") != "assistant" or message.get("id") != reply_id:
            continue
        content = message.get("content")
        if not isinstance(content, list):
            return ""
        return "\n".join(item["text"][:MAX_TEXT_CHARS] for item in content[:128]
                         if isinstance(item, dict) and item.get("type") == "text" and isinstance(item.get("text"), str))[:MAX_TEXT_CHARS]
    return ""


class CompletionMapper:
    """Map real SDK events, retaining real main-chat ids for local ACK matching.

    Sequence numbers belong to a connection and are deliberately not used as
    durable cursors. The database inbox and push outbox deduplicate message ids.
    """
    def __init__(self, account, conversation_id, route):
        self.account = account
        self.conversation = conversation_id
        self.route = route
        self.text = OrderedDict()
        self.retired = OrderedDict()

    def feed(self, record, now):
        if not isinstance(record, dict) or record.get("type") != "event":
            return None
        payload = record.get("payload")
        if not isinstance(payload, dict):
            return None
        actual = payload.get("session_id") or record.get("session_id") or self.conversation
        if not isinstance(actual, str) or not ID.fullmatch(actual):
            return None
        if self.conversation != "main" and actual != self.conversation:
            return None
        reply_id = payload.get("message_id") or record.get("message_id") or payload.get("id")
        if not isinstance(reply_id, str) or not ID.fullmatch(reply_id):
            return None
        key = (actual, reply_id)
        if key in self.retired:
            return None
        name = record.get("event")
        status = payload.get("status")
        if (payload.get("role") == "user" or name == "message.user" or payload.get("error")
                or payload.get("cancelled") is True or payload.get("canceled") is True
                or status in ("cancelled", "canceled", "failed", "error")):
            self._retire(key)
            return None
        if name == "delta.text_append" and isinstance(payload.get("text"), str):
            self.text[key] = (self.text.get(key, "") + payload["text"][:MAX_TEXT_CHARS])[:MAX_TEXT_CHARS]
            self.text.move_to_end(key)
            while len(self.text) > MAX_CACHED_REPLIES:
                self.text.popitem(last=False)
            return None
        if name not in ("delta.message_done", "message.assistant"):
            return None
        if status and status != "completed":
            self._retire(key)
            return None
        if name == "message.assistant" and payload.get("display_text_ready") is False:
            return None
        text = payload.get("display_text")
        if not isinstance(text, str):
            text = transcript_text(payload.get("transcript"), reply_id)
            if not text:
                content = payload.get("content")
                text = content if isinstance(content, str) else self.text.get(key, "")
        # Timestamp fields are optional in the SDK's public event format. When
        # supplied, reject expired replay rows instead of notifying old history.
        finished = payload.get("finished_at", record.get("finished_at", now))
        if type(finished) not in (int, float):
            return None
        if finished > 10 ** 12:
            finished /= 1000
        finished = int(finished)
        self._retire(key)
        if not now - REPLY_TTL <= finished <= now + 60:
            return None
        return {"type": "reply.completed", "accountId": self.account, "conversationId": actual,
                "replyId": reply_id, "finishedAt": finished, "url": self.route, "preview": clean_preview(text)}

    def _retire(self, key):
        self.text.pop(key, None)
        self.retired[key] = True
        while len(self.retired) > MAX_CACHED_REPLIES * 4:
            self.retired.popitem(last=False)


async def _wait_stop(stop, seconds):
    try:
        await asyncio.wait_for(stop.wait(), seconds)
    except asyncio.TimeoutError:
        pass


async def _official_session(store, lease, configuration, now, force_refresh=False):
    try:
        from musegadget import __version__, muse_api, server_hosts
        from musegadget.link_client import DeviceDescription, LinkSession
    except ImportError:
        raise ReceiverFailure("sdk_missing") from None
    pairing = configuration["pairing"]

    async def refresh():
        nonlocal pairing
        tokens, status = await asyncio.wait_for(asyncio.to_thread(
            muse_api.refresh_device_token, pairing["refresh_token"], pairing["node_id"],
            muse_api.api_root(pairing.get("api_url_v2", "")), configuration["sdk_token"] or None,
        ), 20)
        if not tokens:
            raise ReceiverFailure("auth_rejected" if status == 401 else "connection_failed")
        rotated = dict(pairing)
        rotated.update(access_token=tokens["access_token"], refresh_token=tokens["refresh_token"],
                       access_token_saved_at=int(time.time()))
        async with lease["lock"]:
            version = await asyncio.to_thread(store.update_pairing, lease["account"], lease["owner"],
                                              lease["version"], rotated, int(time.time()))
            if version is None:
                raise ReceiverFailure("configuration_changed")
            lease["version"] = version
            configuration["version"] = version
            configuration["pairing"] = pairing = rotated

    if force_refresh or pairing.get("access_token_saved_at", 0) <= now - TOKEN_REFRESH_SECONDS:
        await refresh()
    vms, status = await asyncio.wait_for(asyncio.to_thread(
        muse_api.fetch_vms_with_status, pairing["access_token"], muse_api.api_root(pairing.get("api_url_v2", "")),
    ), 20)
    if status == 401:
        await refresh()
        vms, status = await asyncio.wait_for(asyncio.to_thread(
            muse_api.fetch_vms_with_status, pairing["access_token"], muse_api.api_root(pairing.get("api_url_v2", "")),
        ), 20)
    if status != 200 or not vms:
        raise ReceiverFailure("auth_rejected" if status in (401, 403) else "connection_failed")
    preferred = pairing.get("preferred_vm_id")
    vm = next((v for v in vms if preferred and muse_api.vm_session_id(v) == preferred), None)
    vm = vm or next((v for v in vms if v.get("is_default")), vms[0])
    vm_id = muse_api.vm_session_id(vm)
    if not vm_id:
        raise ReceiverFailure("connection_failed")
    return LinkSession(
        noise_host=server_hosts.noise_host(pairing.get("noise_host")), vm_id=vm_id,
        vm_auth_token=vm["vm_auth_token"], register_device=False,
        device=DeviceDescription(pairing["node_id"], "ArkWeb Muse Push", __version__, {}),
        run_command=lambda *unused: {"ok": False, "error": "unsupported command"},
    )


async def _heartbeat(store, lease, stopped):
    while not stopped.is_set():
        try:
            async with lease["lock"]:
                alive = await asyncio.to_thread(store.renew, lease["account"], lease["owner"], lease["version"],
                                                int(time.time()), lease["state"])
        except Exception as error:
            LOG.warning("SDK lease renewal failed: %s", type(error).__name__)
            if time.monotonic() >= lease["valid_until"]:
                raise ReceiverFailure("storage_failed") from None
            await _wait_stop(stopped, 1)
            continue
        if not alive:
            raise ReceiverFailure("lease_lost")
        lease["valid_until"] = time.monotonic() + 60
        await _wait_stop(stopped, LEASE_RENEW_SECONDS)


async def _consume(service, store, lease, session, conversation, opened, stopped):
    mapper = CompletionMapper(lease["account"], conversation["conversationId"], conversation["url"])
    subscription = session.subscribe_chat(None if mapper.conversation == "main" else mapper.conversation,
                                           opened=opened)
    try:
        async for record in subscription:
            mapper.route = conversation["url"]
            event = mapper.feed(record, int(time.time()))
            if event is not None:
                # A durable inbox precedes outbox delivery. A lost HTTP response
                # or process crash cannot erase a successfully staged completion.
                delay = 1
                while not stopped.is_set():
                    now = int(time.time())
                    if now > event["finishedAt"] + REPLY_TTL:
                        lease["last_error"] = "storage_failed"
                        break
                    try:
                        accepted = await asyncio.to_thread(store.stage_event, lease["account"], lease["owner"],
                                                           lease["version"], event, now)
                    except Exception as error:
                        # Retain this bounded in-memory event while storage
                        # recovers. Reconnecting cannot recover it because the
                        # public SDK offers no durable replay cursor.
                        LOG.warning("SDK completion persistence failed: %s", type(error).__name__)
                        lease["last_error"] = "storage_failed"
                        if time.monotonic() >= lease["valid_until"]:
                            raise ReceiverFailure("lease_lost") from None
                        await _wait_stop(stopped, delay)
                        delay = min(10, delay * 2)
                        continue
                    if accepted is None:
                        raise ReceiverFailure("lease_lost")
                    lease["last_error"] = ""
                    break
    finally:
        with suppress(Exception):
            await asyncio.wait_for(subscription.aclose(), 2)
    raise ReceiverFailure("subscription_failed")


def _pump(service, store, account, now):
    for event in store.pending(account, now):
        service.store.enqueue_reply(event, event["preview"], now)
        store.complete(event)
    jobs = service.store.due(now)
    service.send_jobs(jobs)


async def _connected(service, store, lease, configuration, stop, heartbeat, session_factory, force_refresh):
    session = None
    connection = None
    session_stop = asyncio.Event()
    subscriptions = {}
    try:
        if session_factory is None:
            session = await _official_session(store, lease, configuration, int(time.time()), force_refresh)
        else:
            session = session_factory(configuration)
            if inspect.isawaitable(session):
                session = await session
        if stop.is_set():
            return
        if heartbeat.done():
            heartbeat.result()
        connection = asyncio.create_task(session.run(session_stop))
        ready = asyncio.create_task(session.wait_transport_ready())
        stopping = asyncio.create_task(stop.wait())
        try:
            done, _ = await asyncio.wait({ready, stopping, heartbeat}, return_when=asyncio.FIRST_COMPLETED)
            if stopping in done:
                return
            if heartbeat in done:
                heartbeat.result()
            await ready
        finally:
            ready.cancel()
            stopping.cancel()
            await asyncio.gather(ready, stopping, return_exceptions=True)
        last_reload = 0
        while not stop.is_set():
            if heartbeat.done():
                heartbeat.result()
            if connection.done():
                outcome = connection.result()
                value = getattr(outcome, "value", "")
                raise ReceiverFailure("auth_rejected" if value in ("auth_rejected", "forbidden", "unpaired")
                                      else "connection_failed")
            now = int(time.time())
            # Refresh a live connection too: it may otherwise run for weeks
            # without revisiting the token rotation on the next connection.
            if session_factory is None and configuration["pairing"].get("access_token_saved_at", 0) <= now - TOKEN_REFRESH_SECONDS:
                return
            if time.monotonic() - last_reload >= RELOAD_SECONDS:
                conversations = await asyncio.to_thread(store.conversations, lease["account"])
                desired = {item["conversationId"]: item for item in conversations}
                for key in list(subscriptions):
                    old = subscriptions[key]
                    if key not in desired:
                        if old["task"] is not None:
                            old["task"].cancel()
                            done, pending = await asyncio.wait({old["task"]}, timeout=3)
                            if pending:
                                raise ReceiverFailure("subscription_failed")
                        del subscriptions[key]
                    else:
                        # Update an exact client-recorded route without dropping
                        # the stream (and the replies arriving during a reset).
                        old["conversation"]["url"] = desired[key]["url"]
                for key, conversation in desired.items():
                    if key not in subscriptions:
                        opened = asyncio.Event()
                        task = asyncio.create_task(_consume(service, store, lease, session, conversation, opened, session_stop))
                        subscriptions[key] = {"conversation": conversation, "opened": opened, "task": task,
                                              "retry_at": 0, "backoff": 1}
                last_reload = time.monotonic()
            for key, item in subscriptions.items():
                task = item["task"]
                if task is not None and task.done():
                    try:
                        task.result()
                    except ReceiverFailure as error:
                        if key == "main" or error.code == "lease_lost":
                            raise
                    except Exception as error:
                        if key == "main":
                            raise ReceiverFailure("subscription_failed") from None
                        LOG.warning("SDK side subscription failed: %s", type(error).__name__)
                    else:
                        if key == "main":
                            raise ReceiverFailure("subscription_failed")
                    item["task"] = None
                    item["opened"].clear()
                    item["retry_at"] = time.monotonic() + item["backoff"]
                    item["backoff"] = min(60, item["backoff"] * 2)
                if item["task"] is None and time.monotonic() >= item["retry_at"]:
                    item["task"] = asyncio.create_task(_consume(service, store, lease, session,
                                                               item["conversation"], item["opened"], session_stop))
                if item["opened"].is_set():
                    item["backoff"] = 1
            main = subscriptions.get("main")
            state = "listening" if main is not None and main["opened"].is_set() else "connecting"
            if lease["state"] != state:
                lease["state"] = state
                async with lease["lock"]:
                    if not await asyncio.to_thread(store.renew, lease["account"], lease["owner"], lease["version"], now, state):
                        raise ReceiverFailure("lease_lost")
                    lease["valid_until"] = time.monotonic() + 60
            try:
                await asyncio.to_thread(_pump, service, store, lease["account"], now)
            except Exception as error:
                # Completed rows remain in the durable inbox. Preserve healthy
                # subscriptions while a transient outbox/database call retries.
                LOG.warning("SDK outbox pump failed: %s", type(error).__name__)
            await _wait_stop(stop, 1)
    finally:
        lease["state"] = "connecting"
        session_stop.set()
        tasks = [item["task"] for item in subscriptions.values() if item["task"] is not None]
        for task in tasks:
            task.cancel()
        if connection is not None:
            # Cancellation is bounded even if a network peer never completes a reset.
            try:
                await asyncio.wait_for(asyncio.shield(connection), 4)
            except Exception:
                connection.cancel()
            tasks.append(connection)
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)


async def run_receiver(service, sdk_store, account, stop, session_factory=None):
    """Monitor one configured account, with renewable single-owner leases.

    ``session_factory(configuration)`` injects a LinkSession-compatible object
    for network-independent integration tests. All DB and provider HTTP work
    runs outside the event loop.
    """
    owner = secrets.token_hex(16)
    backoff = 1
    force_refresh = False
    while not stop.is_set():
        version = await asyncio.to_thread(sdk_store.acquire, account, owner, int(time.time()))
        if version is None:
            await _wait_stop(stop, RELOAD_SECONDS)
            continue
        lease = {"account": account, "owner": owner, "version": version, "state": "connecting",
                 "lock": asyncio.Lock(), "valid_until": time.monotonic() + 60, "last_error": ""}
        internal_stop = asyncio.Event()
        heartbeat = asyncio.create_task(_heartbeat(sdk_store, lease, internal_stop))
        error_code = ""
        try:
            configuration = await asyncio.to_thread(sdk_store.read, account)
            if configuration is None or configuration["version"] != version:
                raise ReceiverFailure("configuration_changed")
            await _connected(service, sdk_store, lease, configuration, stop, heartbeat, session_factory, force_refresh)
            force_refresh = False
            backoff = 1
        except asyncio.CancelledError:
            raise
        except ReceiverFailure as error:
            error_code = error.code
            force_refresh = error_code == "auth_rejected"
        except Exception as error:
            # SDK exceptions may contain a URL or bearer. Keep logs to a type.
            LOG.warning("SDK receiver failed: %s", type(error).__name__)
            error_code = "connection_failed"
        finally:
            internal_stop.set()
            heartbeat.cancel()
            await asyncio.gather(heartbeat, return_exceptions=True)
            await asyncio.to_thread(sdk_store.release, account, owner, lease["version"], int(time.time()),
                                    error_code or lease["last_error"])
        if not stop.is_set():
            await _wait_stop(stop, backoff)
            backoff = min(30, backoff * 2)


async def _entry(seconds=None):
    from index import api
    if os.getenv("MUSE_PUSH_SDK") != "enabled":
        return {"error": "sdk_disabled"}
    account = os.getenv("MUSE_PUSH_SDK_ACCOUNT") or os.getenv("MUSE_PUSH_PILOT_ACCOUNT", "")
    if not ID.fullmatch(account):
        return {"error": "sdk_account_missing"}
    service = api()
    store = SdkStore(service.store)
    store.initialize()
    if not store.configured(account):
        return {"error": "sdk_unconfigured"}
    stop = asyncio.Event()
    timer = None
    loop = asyncio.get_running_loop()
    if seconds is None:
        for name in ("SIGINT", "SIGTERM"):
            value = getattr(signal, name, None)
            if value is not None:
                with suppress(NotImplementedError, RuntimeError):
                    loop.add_signal_handler(value, stop.set)
    else:
        timer = loop.call_later(seconds, stop.set)
    try:
        await run_receiver(service, store, account, stop)
    finally:
        if timer is not None:
            timer.cancel()
    return store.status(account, int(time.time()))


def handler(event, context):
    """Private bounded FunctionGraph entry; never attach an HTTP trigger."""
    if not isinstance(event, dict) or event.get("httpMethod") or event.get("requestContext"):
        return {"error": "private_entry_only"}
    try:
        seconds = max(1, min(800, int(os.getenv("MUSE_PUSH_SDK_RUN_SECONDS", "240"))))
        remaining = getattr(context, "getRemainingTimeInMilliSeconds", None)
        if callable(remaining):
            # An in-flight SDK token rotation must finish and be committed;
            # cancelling its worker can lose the server's replacement token.
            # Reserve the full refresh/fetch/retry sequence plus connection
            # closure instead of relying on the runtime killing the process.
            available = int(remaining()) // 1000 - 90
            if available <= 20:
                return {"error": "timeout_too_short"}
            seconds = min(seconds, available)
        return asyncio.run(_entry(seconds))
    except Exception as error:
        LOG.error("SDK receiver configuration failure: %s", type(error).__name__)
        return {"error": "sdk_configuration_failed"}


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    # A verbose third-party WebSocket log can contain the upgrade bearer.
    logging.getLogger("websockets").setLevel(logging.WARNING)
    result = asyncio.run(_entry())
    if result.get("error"):
        raise SystemExit(result["error"])
