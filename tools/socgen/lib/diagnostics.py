class Error(Exception):
    def __init__(
        self,
        message: str,
        *,
        code: str = "SOCGEN-E100",
        context: str | None = None,
        hint: str | None = None,
    ):
        super().__init__(message)
        self.code = code
        self.context = context
        self.hint = hint

    def formatted(self) -> str:
        fields = [self.code, str(self)]
        if self.context:
            fields.append(f"context={self.context}")
        if self.hint:
            fields.append(f"hint={self.hint}")
        return " ".join(fields)
