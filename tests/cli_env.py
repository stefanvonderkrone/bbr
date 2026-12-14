"""Give a CLI check the environment that `zig build test-cli` passes to it."""

import os
import sys
import tempfile

# bbr unpacks GrammarLibraries into its cache home, so every check gets a temporary one.
_cache_home = tempfile.TemporaryDirectory(prefix="bbr-test-cache-")


def cli_env(**variables):
    """Return the environment with a temporary XDG_CACHE_HOME and the given variables, or exit when the check does not run under `zig build test-cli`."""
    if os.environ.get("BBR_TEST_CLI") != "1":
        sys.exit(f"{sys.argv[0]}: run with `zig build test-cli`, which clears the caller's Credentials, Profile, and XDG homes.")
    return {**os.environ, "XDG_CACHE_HOME": _cache_home.name, **variables}
