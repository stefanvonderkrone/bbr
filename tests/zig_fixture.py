"""Pass intentional rule snippets through for_source, not the strict disk loader."""

from contextlib import contextmanager
from unittest.mock import patch

import source_lines
from zig_facts import for_source


@contextmanager
def fragment_sources(root):
    def fixtures(selected_root, sources):
        assert selected_root.resolve() == root.resolve()
        for source in sources:
            path = root / source
            assert path.exists(), path
            for file in sorted(path.rglob("*.zig")) if path.is_dir() else (path,):
                yield file.relative_to(root), for_source(file.read_text(encoding="utf-8"))

    with patch.object(source_lines, "files", fixtures):
        yield
