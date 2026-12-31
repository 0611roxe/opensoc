from socgen.lib.support import stringify


class Error(Exception):
    def __init__(self, message, *, code="SOCGEN-E100", context=None, hint=None):
        super().__init__(message)
        self.code = code
        self.context = context
        self.hint = hint

    def formatted(self):
        fields = [self.code, str(self)]
        if self.context:
            fields.append(f"context={stringify(self.context)}")
        if self.hint:
            fields.append(f"hint={stringify(self.hint)}")
        return " ".join(map(stringify, fields))
