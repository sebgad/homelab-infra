#!/usr/bin/env python3
"""Pre-generate paperless-ngx AI suggestions for tagged documents.

Runs as a sidecar in the paperless pod. Every poll interval it looks for
documents carrying the trigger tag, removes that tag, and calls the same
endpoint the "AI suggestions" button in the web UI calls. A document whose
generation fails gets its tag back.

This only *generates* suggestions, it never applies them. paperless caches the
result in redis under a 50 minute TTL (documents/caching.py), so opening such a
document within that window shows the suggestions instantly instead of waiting
on the LLM; after that the cache expires and the UI would query the LLM again.

The trigger tag is therefore removed *before* generating: saving a document
invalidates its cached suggestions, so untagging afterwards would discard the
result the run just produced. Afterwards the endpoint is asked a second time and
the answer timed - a slow answer means the entry was invalidated anyway and that
call has refilled it, which keeps the sidecar honest about what it left behind.

Talks to the API over localhost inside the pod, so it bypasses nginx and its
proxy timeouts entirely. Standard library only - no pip install at runtime.
"""

from __future__ import annotations

import json
import logging
import os
import signal
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from types import FrameType

logger = logging.getLogger("ai-suggest")

SUCCESS_STATUS = 200
LOADING_STATUS = 503


class ApiError(RuntimeError):
    """An API call failed in a way that is worth retrying later."""


def _env_str(name: str, default: str) -> str:
    """Read an environment variable, treating blank as unset."""
    return os.environ.get(name, "").strip() or default


def _env_int(name: str, default: int) -> int:
    """Read a positive integer setting, falling back on anything unusable."""
    raw = _env_str(name, str(default))
    try:
        value = int(raw)
    except ValueError:
        logger.warning("%s=%r is not a number, using %d", name, raw, default)
        return default
    if value < 1:
        logger.warning("%s=%d must be >= 1, using %d", name, value, default)
        return default
    return value


def _env_bool(name: str, default: bool) -> bool:
    """Read a boolean setting written the way a k8s manifest writes them."""
    return _env_str(name, "yes" if default else "no").lower() in (
        "1",
        "yes",
        "true",
        "on",
    )


@dataclass(frozen=True)
class Config:
    """Everything the sidecar reads from its environment."""

    base_url: str
    api_token: str
    trigger_tag: str
    poll_interval: int
    request_timeout: int
    max_attempts: int
    tag_settle_delay: int
    verify_cache: bool
    verify_threshold: int
    verify_attempts: int
    dry_run: bool
    llm_health_url: str
    llm_health_timeout: int

    @classmethod
    def from_env(cls) -> Config:
        """Build the configuration, deriving what can be derived."""
        endpoint = _env_str("LLM_ENDPOINT", "").rstrip("/")
        health_url = _env_str("LLM_HEALTH_URL", "")
        if not health_url and endpoint:
            # llama.cpp serves /health next to the OpenAI compatible /v1 tree,
            # and answers 503 while a model is still loading.
            health_url = f"{endpoint.removesuffix('/v1')}/health"

        return cls(
            base_url=_env_str("PAPERLESS_BASE_URL", "http://localhost:8000").rstrip(
                "/"
            ),
            api_token=os.environ.get("PAPERLESS_API_TOKEN", "").strip(),
            trigger_tag=_env_str("TRIGGER_TAG", "ai-suggest"),
            poll_interval=_env_int("POLL_INTERVAL", 60),
            # An ai_suggestions call runs two LLM queries back to back, each
            # bounded by PAPERLESS_AI_LLM_REQUEST_TIMEOUT. Stay well above that
            # so the server's own error surfaces instead of a client timeout.
            request_timeout=_env_int("REQUEST_TIMEOUT", 900),
            # A document that keeps failing (unparseable content, model refusing
            # to answer) would otherwise be retried forever. After this many
            # attempts it is left alone - tag included, so it stays visible.
            max_attempts=_env_int("MAX_ATTEMPTS", 3),
            # Pause between untagging a document and generating for it, so a
            # workflow triggered by the untag has saved the document before the
            # suggestions are cached - another save would drop them again.
            tag_settle_delay=_env_int("TAG_SETTLE_DELAY", 5),
            # After generating, ask once more and time it. A cache hit comes
            # back in milliseconds, so anything slower means the entry was
            # invalidated - and that same call has just put it back.
            verify_cache=_env_bool("VERIFY_CACHE", True),
            verify_threshold=_env_int("VERIFY_THRESHOLD", 5),
            verify_attempts=_env_int("VERIFY_ATTEMPTS", 2),
            dry_run=_env_bool("DRY_RUN", False),
            llm_health_url=health_url,
            llm_health_timeout=_env_int("LLM_HEALTH_TIMEOUT", 10),
        )


class PaperlessClient:
    """The slice of the paperless REST API this sidecar needs."""

    def __init__(self, base_url: str, api_token: str, request_timeout: int) -> None:
        self._base_url = base_url
        self._api_token = api_token
        self._request_timeout = request_timeout

    def call(
        self,
        method: str,
        path: str,
        *,
        params: dict | None = None,
        payload: dict | None = None,
        timeout: int | None = None,
    ) -> dict:
        """Perform one API call, raising ApiError for anything retryable."""
        url = f"{self._base_url}{path}"
        if params:
            url = f"{url}?{urllib.parse.urlencode(params)}"

        data = None
        headers = {
            "Authorization": f"Token {self._api_token}",
            "Accept": "application/json",
        }
        if payload is not None:
            data = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"

        request = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(
                request,
                timeout=timeout or self._request_timeout,
            ) as response:
                body = response.read()
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")[:300]
            raise ApiError(f"{method} {path} -> HTTP {exc.code}: {detail}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise ApiError(f"{method} {path} -> {type(exc).__name__}: {exc}") from exc

        if not body:
            return {}
        try:
            return json.loads(body)
        except json.JSONDecodeError as exc:
            raise ApiError(f"{method} {path} -> response was not JSON: {exc}") from exc

    def resolve_tag_id(self, name: str) -> int | None:
        """Look the trigger tag up by name, so the config stays readable."""
        result = self.call(
            "GET", "/api/tags/", params={"name__iexact": name}, timeout=30
        )
        for tag in result.get("results", []):
            if tag.get("name", "").lower() == name.lower():
                return tag["id"]
        return None

    def fetch_tagged_documents(self, tag_id: int) -> list[dict]:
        """Oldest first, so a backlog is worked off in the order it arrived."""
        result = self.call(
            "GET",
            "/api/documents/",
            params={
                "tags__id__all": tag_id,
                "ordering": "added",
                "page_size": 100,
            },
            timeout=60,
        )
        return result.get("results", [])

    def generate_suggestions(self, document_id: int) -> dict:
        """Run the LLM classification for one document and return its result."""
        return self.call("GET", f"/api/documents/{document_id}/ai_suggestions/")

    def _set_tags(self, document_id: int, tags: list[int]) -> None:
        """Write a document's tag list back."""
        self.call(
            "PATCH",
            f"/api/documents/{document_id}/",
            payload={"tags": tags},
            timeout=60,
        )

    def remove_tag(self, document_id: int, tag_id: int) -> None:
        """Drop just this tag, keeping whatever else was assigned meanwhile."""
        document = self.call("GET", f"/api/documents/{document_id}/", timeout=30)
        current = document.get("tags", [])
        remaining = [tag for tag in current if tag != tag_id]
        if len(remaining) == len(current):
            logger.info("document %d no longer carries the trigger tag", document_id)
            return
        self._set_tags(document_id, remaining)

    def add_tag(self, document_id: int, tag_id: int) -> None:
        """Put a tag back, e.g. after a failed generation."""
        document = self.call("GET", f"/api/documents/{document_id}/", timeout=30)
        current = document.get("tags", [])
        if tag_id in current:
            return
        self._set_tags(document_id, [*current, tag_id])


class LlmHealthProbe:
    """Availability check for the LLM server.

    The llama.cpp server runs on a workstation that is powered off most of the
    time, so this is the normal case rather than an error. State changes are
    logged, repeat polls are not - a line per poll would drown out everything
    else.
    """

    def __init__(self, health_url: str, timeout: int) -> None:
        self._health_url = health_url
        self._timeout = timeout
        self._was_available: bool | None = None

    @property
    def configured(self) -> bool:
        """Whether a health endpoint is known at all."""
        return bool(self._health_url)

    @property
    def health_url(self) -> str:
        """The endpoint being probed."""
        return self._health_url

    def _probe(self) -> tuple[bool, str | None]:
        """Ask the server once; return availability and, if down, why."""
        try:
            request = urllib.request.Request(self._health_url, method="GET")
            with urllib.request.urlopen(request, timeout=self._timeout) as response:
                if response.status == SUCCESS_STATUS:
                    return True, None
                return False, f"HTTP {response.status}"
        except urllib.error.HTTPError as exc:
            if exc.code == LOADING_STATUS:
                # Not an error - llama.cpp is still loading the model.
                return False, "still loading the model"
            return False, f"HTTP {exc.code}"
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            return False, f"{type(exc).__name__}: {exc}"

    def available(self) -> bool:
        """Whether the server is up with a model loaded."""
        if not self.configured:
            return True

        available, reason = self._probe()
        if available != self._was_available:
            if available:
                logger.info("LLM server at %s is available", self._health_url)
            else:
                logger.info(
                    "LLM server at %s is unavailable (%s) - holding",
                    self._health_url,
                    reason,
                )
            self._was_available = available
        return available


class SuggestionWorker:
    """Polls paperless for tagged documents and pre-generates suggestions."""

    def __init__(
        self,
        config: Config,
        client: PaperlessClient,
        health: LlmHealthProbe,
    ) -> None:
        self._config = config
        self._client = client
        self._health = health
        # Attempt counter per document id, reset once a document succeeds. Kept
        # in memory on purpose: a restart is a fair reason to retry a document.
        self._attempts: dict[int, int] = {}
        self._tag_id: int | None = None
        self._shutdown = False

    def request_shutdown(self, signum: int, _frame: FrameType | None) -> None:
        """Signal handler: finish the current document, then stop."""
        self._shutdown = True
        logger.info(
            "received signal %d, finishing current document then exiting",
            signum,
        )

    def process_document(self, document: dict, tag_id: int) -> None:
        """Drop the trigger tag, then generate suggestions for the document.

        The order is not cosmetic. paperless invalidates a document's cached
        LLM suggestions on every save (post_save receiver
        update_llm_suggestions_cache in documents/signals/handlers.py), and
        removing a tag is a save - through the REST API as well as through
        bulk_edit, which re-sends post_save from its celery task. Generating
        first and untagging afterwards therefore throws the fresh result away,
        and the web UI ends up running the LLM all over again.
        """
        document_id = document["id"]
        title = document.get("title") or "(untitled)"

        if self._config.dry_run:
            logger.info("dry run: keeping trigger tag on document %d", document_id)
        else:
            self._client.remove_tag(document_id, tag_id)
            # Any workflow reacting to the update runs in celery now; give it a
            # moment so its own save lands before the suggestions are cached.
            time.sleep(self._config.tag_settle_delay)

        logger.info("generating suggestions for document %d (%s)", document_id, title)
        started = time.monotonic()
        try:
            suggestions = self._client.generate_suggestions(document_id)
        except ApiError:
            if not self._config.dry_run:
                # Put the tag back so the document stays visible as unprocessed
                # instead of silently dropping out of the queue.
                self._restore_tag(document_id, tag_id)
            raise
        elapsed = time.monotonic() - started

        logger.info(
            "document %d done in %.1fs (title=%r, %d tag / %d correspondent matches)",
            document_id,
            elapsed,
            suggestions.get("title"),
            len(suggestions.get("tags", [])),
            len(suggestions.get("correspondents", [])),
        )

        if self._config.verify_cache:
            self._verify_cache_warm(document_id)

    def _verify_cache_warm(self, document_id: int) -> None:
        """Confirm the suggestions really are cached, refilling them if not.

        The endpoint answers from cache in milliseconds and only runs the LLM on
        a miss, so the round trip time doubles as a probe: a slow answer means
        something invalidated the entry between the generation and now - and the
        very same call has just refilled it.

        Failures here are logged, never raised: the document itself was
        processed, so it must not be counted as a failed attempt or re-tagged.
        """
        attempts = self._config.verify_attempts
        for attempt in range(1, attempts + 1):
            if self._shutdown:
                return

            started = time.monotonic()
            try:
                self._client.generate_suggestions(document_id)
            except ApiError as exc:
                logger.warning(
                    "could not verify the cache for document %d: %s",
                    document_id,
                    exc,
                )
                return
            elapsed = time.monotonic() - started

            if elapsed <= self._config.verify_threshold:
                logger.info(
                    "document %d served from cache in %.2fs - suggestions are warm",
                    document_id,
                    elapsed,
                )
                return

            logger.warning(
                "document %d took %.1fs to verify (round %d/%d) - its cached "
                "suggestions had been invalidated, this call refilled them",
                document_id,
                elapsed,
                attempt,
                attempts,
            )

        logger.error(
            "document %d keeps losing its cached suggestions after %d refill(s) - "
            "something invalidates it faster than it can be generated",
            document_id,
            attempts,
        )

    def _restore_tag(self, document_id: int, tag_id: int) -> None:
        """Re-tag a document whose generation failed, best effort."""
        try:
            self._client.add_tag(document_id, tag_id)
        except ApiError as exc:
            logger.error(
                "could not restore the trigger tag on document %d: %s",
                document_id,
                exc,
            )

    def _record_failure(self, document_id: int, exc: ApiError) -> bool:
        """Count a failed attempt. Returns False if the batch should stop."""
        if not self._health.available():
            # The server went away mid batch. That says nothing about this
            # document, so leave its attempt count alone and pick the queue up
            # again once the machine is back.
            logger.info(
                "document %d interrupted (%s) - LLM server gone, requeued",
                document_id,
                exc,
            )
            return False

        attempts = self._attempts.get(document_id, 0) + 1
        self._attempts[document_id] = attempts
        remaining = self._config.max_attempts - attempts
        if remaining > 0:
            logger.warning(
                "document %d failed (%s) - %d attempt(s) left",
                document_id,
                exc,
                remaining,
            )
        else:
            logger.error(
                "document %d failed (%s) - giving up, tag left in place",
                document_id,
                exc,
            )
        return True

    def run_once(self, tag_id: int) -> None:
        """Work off everything currently carrying the trigger tag."""
        if not self._health.available():
            return

        documents = self._client.fetch_tagged_documents(tag_id)
        pending = [
            document
            for document in documents
            if self._attempts.get(document["id"], 0) < self._config.max_attempts
        ]
        if not pending:
            return

        logger.info(
            "%d document(s) tagged %r to process",
            len(pending),
            self._config.trigger_tag,
        )
        for document in pending:
            if self._shutdown:
                return
            document_id = document["id"]
            try:
                self.process_document(document, tag_id)
                self._attempts.pop(document_id, None)
            except ApiError as exc:
                if not self._record_failure(document_id, exc):
                    return

    def _sleep(self) -> None:
        """Wait for the next poll, staying responsive to shutdown signals."""
        for _ in range(self._config.poll_interval):
            if self._shutdown:
                return
            time.sleep(1)

    def run(self) -> None:
        """Poll until asked to stop."""
        while not self._shutdown:
            try:
                if self._tag_id is None:
                    # Resolved lazily and re-resolved after failures: the pod
                    # starts alongside the backend, so the API is not up for the
                    # first seconds, and the tag may only be created later.
                    self._tag_id = self._client.resolve_tag_id(self._config.trigger_tag)
                    if self._tag_id is None:
                        logger.warning(
                            "tag %r does not exist yet",
                            self._config.trigger_tag,
                        )
                    else:
                        logger.info(
                            "tag %r resolved to id %d",
                            self._config.trigger_tag,
                            self._tag_id,
                        )
                if self._tag_id is not None:
                    self.run_once(self._tag_id)
            except ApiError as exc:
                logger.warning("polling failed: %s", exc)
                self._tag_id = None
            except Exception:  # pylint: disable=broad-exception-caught
                # A sidecar that dies on an unforeseen error is worse than one
                # that logs it and tries again on the next poll.
                logger.exception("unexpected error, continuing")

            self._sleep()

        logger.info("shutting down")


def main() -> int:
    """Wire everything together and run until signalled."""
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(message)s",
        stream=sys.stdout,
    )

    config = Config.from_env()
    if not config.api_token:
        logger.error("PAPERLESS_API_TOKEN is empty - cannot call the API")
        return 1

    health = LlmHealthProbe(config.llm_health_url, config.llm_health_timeout)
    worker = SuggestionWorker(
        config,
        PaperlessClient(config.base_url, config.api_token, config.request_timeout),
        health,
    )

    signal.signal(signal.SIGTERM, worker.request_shutdown)
    signal.signal(signal.SIGINT, worker.request_shutdown)

    logger.info(
        "watching tag %r at %s every %ds (dry_run=%s)",
        config.trigger_tag,
        config.base_url,
        config.poll_interval,
        config.dry_run,
    )
    if health.configured:
        logger.info("gating on LLM health at %s", health.health_url)
    else:
        logger.warning("no LLM health URL configured - documents run unconditionally")

    worker.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
