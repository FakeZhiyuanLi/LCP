"""Allow `python -m lcp_sync`, used by the installed service wrapper."""

from .cli import main

raise SystemExit(main())
