class AppError(Exception):
    """A handler error with a numeric code for the API (see docs/MIGRATION.md)."""

    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code
