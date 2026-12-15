"""Sends a request, retrying on failure as the retry policy says."""
import time

from client import settings
from client.retry import from_settings


def call(send, request, sleep=time.sleep, cfg=None):
    policy = from_settings(settings.load() if cfg is None else cfg)
    for attempt in range(policy.tries):
        try:
            return send(request)
        except ConnectionError:
            if attempt == policy.tries - 1:
                raise
            sleep(policy.delay(attempt))
