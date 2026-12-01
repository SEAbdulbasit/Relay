import copy
import unittest
from prompt_format import coalesce_leading_policies


class PromptFormatTests(unittest.TestCase):
    def test_actual_sequential_specialist_shape_has_one_native_developer_turn(self):
        messages = [
            {"role": "system", "content": "Function calling prefix. Preserve literal arguments."},
            {"role": "system", "content": "Scope: /tmp/café.\nUse only the selected folder."},
            {"role": "user", "content": "Find the résumé file."},
        ]
        original = copy.deepcopy(messages)
        result = coalesce_leading_policies(messages)
        self.assertEqual(result, [{"role": "developer", "content": messages[0]["content"] + "\n\n" + messages[1]["content"]}, messages[2]])
        self.assertEqual(messages, original)

    def test_mixed_policy_roles_keep_whitespace_and_empty_instruction_positions(self):
        messages = [{"role": "developer", "content": " first "}, {"role": "system", "content": ""},
                    {"role": "developer", "content": "last\n"}, {"role": "user", "content": "literal"}]
        result = coalesce_leading_policies(messages)
        self.assertEqual(result[0]["content"], " first \n\n\n\nlast\n")
        self.assertEqual(result[1:], messages[3:])

    def test_subsequent_order_arguments_and_later_policies_are_untouched(self):
        messages = [{"role": "system", "content": "policy"}, {"role": "user", "content": "request"},
                    {"role": "assistant", "tool_calls": [{"function": {"name": "read_file", "arguments": {"path": " /tmp/e\u0301.txt "}}}]},
                    {"role": "tool", "content": "evidence"}, {"role": "system", "content": "later"}]
        self.assertEqual(coalesce_leading_policies(messages)[1:], messages[1:])

    def test_no_policy_and_single_developer_inputs_need_no_content_transformation(self):
        user = [{"role": "user", "content": "request"}]
        developer = [{"role": "developer", "content": "policy"}] + user
        self.assertEqual(coalesce_leading_policies(user), user)
        self.assertEqual(coalesce_leading_policies(developer), developer)

    def test_policy_cannot_hide_an_assistant_call(self):
        with self.assertRaises(ValueError):
            coalesce_leading_policies([{"role": "system", "content": "policy", "tool_calls": [{"name": "unknown"}]}])


if __name__ == "__main__":
    unittest.main()
