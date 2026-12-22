"""Separate backend ownership, delegating process startup and cleanup to Server."""
from server import Server


class Backend(Server):
    def __init__(self, emulator, firmware, workspace, compiler, output, trace, deadline, sanitize):
        options = ("--build-zig", str(compiler)) if compiler is not None else ()
        super().__init__(emulator, firmware, workspace, output, trace, deadline, sanitize, options=options)
