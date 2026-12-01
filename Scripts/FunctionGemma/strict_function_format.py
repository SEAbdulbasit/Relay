"""Strict decoding of model-generated FunctionGemma syntax; no tool decisions.

This module never examines a prompt or repairs a name, value or type. Malformed
generation is an error, not an abstention. The candidate role admits one call.
"""
import json
import math
import re

START = "<start_function_call>"
END = "<end_function_call>"
RESPONSE = "<start_function_response>"
ESCAPE = "<escape>"
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
NUMBER = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?")


class FormatError(ValueError):
    pass


class Reader:
    def __init__(self, text):
        self.text, self.position = text, 0

    def take(self, literal):
        if not self.text.startswith(literal, self.position):
            raise FormatError("Unexpected FunctionGemma syntax.")
        self.position += len(literal)

    def whitespace(self):
        while self.position < len(self.text) and self.text[self.position] in " \t\r\n":
            self.position += 1

    def identifier(self):
        match = IDENTIFIER.match(self.text, self.position)
        if match is None:
            raise FormatError("Invalid function or argument name.")
        self.position = match.end()
        return match.group()

    def string(self):
        self.take(ESCAPE)
        end = self.text.find(ESCAPE, self.position)
        if end < 0:
            raise FormatError("Unterminated FunctionGemma string.")
        value = self.text[self.position:end]
        self.position = end + len(ESCAPE)
        return value

    def value(self, depth=0):
        if depth > 8:
            raise FormatError("Nested arguments exceed the protocol limit.")
        self.whitespace()
        if self.text.startswith(ESCAPE, self.position):
            return self.string()
        if self.text.startswith("{", self.position):
            return self.object(depth + 1)
        if self.text.startswith("[", self.position):
            self.take("["); self.whitespace()
            values = []
            if self.text.startswith("]", self.position):
                self.take("]"); return values
            while len(values) < 32:
                values.append(self.value(depth + 1)); self.whitespace()
                if self.text.startswith("]", self.position):
                    self.take("]"); return values
                self.take(",")
            raise FormatError("Too many array arguments.")
        for token, value in [("true", True), ("false", False), ("null", None)]:
            if self.text.startswith(token, self.position):
                self.take(token); return value
        match = NUMBER.match(self.text, self.position)
        if match:
            self.position = match.end()
            number = json.loads(match.group())
            if isinstance(number, float) and not math.isfinite(number):
                raise FormatError("Nonfinite argument.")
            return number
        raise FormatError("Unquoted strings and invalid values are not repaired.")

    def object(self, depth=0):
        self.take("{"); self.whitespace()
        result = {}
        if self.text.startswith("}", self.position):
            self.take("}"); return result
        while len(result) < 32:
            self.whitespace()
            key = self.string() if self.text.startswith(ESCAPE, self.position) else self.identifier()
            if key in result:
                raise FormatError("Duplicate argument.")
            self.whitespace(); self.take(":")
            result[key] = self.value(depth); self.whitespace()
            if self.text.startswith("}", self.position):
                self.take("}"); return result
            self.take(",")
        raise FormatError("Too many object arguments.")


def parse_generated(text, *, finish_reason, stop_token, response_tokens, text_tokens):
    if len(text.encode()) > 24 * 1024 or finish_reason != "stop":
        raise FormatError("Generation did not finish within its protocol budget.")
    reader = Reader(text)
    reader.whitespace()
    if reader.text.startswith(START, reader.position):
        reader.take(START); reader.take("call:")
        name = reader.identifier()
        arguments = reader.object()
        reader.take(END); reader.whitespace()
        if reader.text.startswith(RESPONSE, reader.position):
            reader.take(RESPONSE); reader.whitespace()
        if reader.position != len(reader.text):
            raise FormatError("A second call or trailing output is not a single proposal.")
        if stop_token not in response_tokens:
            raise FormatError("A function call must stop at the function-response boundary.")
        return {"content": "", "function": {"name": name, "arguments": arguments}}
    if any(marker in text for marker in ["<start_function", "<end_function", ESCAPE,
                                         "<start_of_turn>", "<end_of_turn>"]) or re.search(r"\bcall:[A-Za-z_][A-Za-z0-9_]*\s*\{", text):
        raise FormatError("Malformed call markers are not a genuine abstention.")
    if stop_token not in text_tokens or not text.strip():
        raise FormatError("No completed natural-language abstention was generated.")
    return {"content": text, "function": None}
