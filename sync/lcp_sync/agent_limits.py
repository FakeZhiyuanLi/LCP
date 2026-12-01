"""In-app rate limits for agent calls, per agent token (grant) and per user.

Cloud agents call from their provider's shared addresses, so the address is not a
useful key; nginx keeps only a high per-address ceiling. The app runs as one
uvicorn worker, so fixed windows in memory are enough.
"""

import math
import threading

WINDOW_SECONDS = 60
PER_TOKEN = 120
PER_USER = 300
MAX_KEYS = 10_000

# Per-call response budgets (max_bytes): the UTF-8 length of a tool's JSON result text.
MIN_RESULT_BYTES = 2_000
MAX_RESULT_BYTES = 1024 * 1024
DEFAULT_RESULT_BYTES = 6_000  # below Grok's ~8 KB cut, with room for a client's own wrapping


class AgentRateLimiter:
    def __init__(self, per_token: int = PER_TOKEN, per_user: int = PER_USER, window: int = WINDOW_SECONDS) -> None:
        self.per_token = per_token
        self.per_user = per_user
        self.window = window
        self._windows: dict[str, tuple[float, int]] = {}
        self._lock = threading.Lock()

    def check(self, user_id: str, grant_id: str, now: float) -> int:
        """Count one call; return 0 if allowed, else the seconds until the window resets."""
        with self._lock:
            if len(self._windows) > MAX_KEYS:
                self._windows = {k: v for k, v in self._windows.items() if now - v[0] < self.window}
            waits = [
                self._count(f"grant:{grant_id}", self.per_token, now),
                self._count(f"user:{user_id}", self.per_user, now),
            ]
        return max(waits)

    def _count(self, key: str, limit: int, now: float) -> int:
        start, count = self._windows.get(key, (now, 0))
        if now - start >= self.window:
            start, count = now, 0
        count += 1
        self._windows[key] = (start, count)
        if count <= limit:
            return 0
        return max(1, math.ceil(start + self.window - now))
