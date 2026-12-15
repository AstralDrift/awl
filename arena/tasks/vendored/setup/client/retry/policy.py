"""How the client retries a failed request."""
from third_party.retrykit import backoff


class Policy:
    def __init__(self, tries, base, max_delay):
        self.tries, self.base, self.max_delay = tries, base, max_delay

    def delay(self, attempt):
        """Seconds to wait before retry number `attempt` (0-based)."""
        return backoff.exponential(attempt, self.base, self.max_delay)

    def schedule(self):
        return [self.delay(a) for a in range(self.tries - 1)]


def from_settings(cfg):
    r = cfg.get("retry", {})
    return Policy(tries=r.get("tries", 5), base=r.get("base_delay", 0.5),
                  max_delay=r.get("max_delay_seconds", backoff.DEFAULT_MAX_DELAY))
