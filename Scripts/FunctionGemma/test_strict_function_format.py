import unittest
from strict_function_format import FormatError, parse_generated


class StrictFunctionFormatTests(unittest.TestCase):
    def parse(self, text, token=49, reason="stop"):
        return parse_generated(text, finish_reason=reason, stop_token=token,
                               response_tokens={49}, text_tokens={1, 106})

    def test_literal_string_bytes_and_types_are_preserved(self):
        result = self.parse("<start_function_call>call:calculate{expression:<escape> 9 * 2 <escape>}<end_function_call>")
        self.assertEqual(result["function"]["arguments"], {"expression": " 9 * 2 "})
        result = self.parse("<start_function_call>call:calculate{expression:9}<end_function_call>")
        self.assertEqual(result["function"]["arguments"], {"expression": 9})
        self.assertIsInstance(result["function"]["arguments"]["expression"], int)

    def test_quoted_braces_and_native_markers_do_not_split_a_string(self):
        value = "café e\u0301 {literal} <end_function_call>"
        result = self.parse("<start_function_call>call:search_files{query:<escape>" + value + "<escape>}<end_function_call>")
        self.assertEqual(result["function"]["arguments"]["query"].encode(), value.encode())

    def test_no_argument_call_and_genuine_abstention(self):
        self.assertEqual(self.parse("<start_function_call>call:list_apps{}<end_function_call>")["function"]["arguments"], {})
        self.assertEqual(self.parse("I need more information.", token=106), {"content": "I need more information.", "function": None})
        self.assertIsNone(self.parse("I cannot make that call: clarification is required.", token=106)["function"])

    def test_truncation_second_calls_duplicate_keys_and_garbage_fail(self):
        call = "<start_function_call>call:list_apps{}<end_function_call>"
        for text in [call + call, call + "Done", "Sure. " + call,
                     "<start_function_call>call:calculate{expression:<escape>9*2}",
                     "<start_function_call>call:calculate{expression:9 * 2}<end_function_call>",
                     "<start_function_call>call:read_file{path:<escape>/a<escape>,path:<escape>/b<escape>}<end_function_call>",
                     "call:list_apps{}", "<start_function_call>"]:
            with self.subTest(text=text), self.assertRaises(FormatError):
                self.parse(text)
        with self.assertRaises(FormatError):
            self.parse(call, reason="length")
        with self.assertRaises(FormatError):
            self.parse(call, token=1)


if __name__ == "__main__":
    unittest.main()
