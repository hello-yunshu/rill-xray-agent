"""CI-only RillML consumer oracle (not shipped, not installed).

See docs/TEST_MIGRATION.md: the remote stable-index gate verifies a real
published RillML release independently of the Zig consumer. This package is the
oracle for that gate only; the product consumes RillML through zig/src/rillml*.zig.
"""
