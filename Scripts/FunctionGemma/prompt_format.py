"""Provider translation for Relay's consecutive instruction messages."""


def coalesce_leading_policies(messages):
    """Preserve policy text/order, using the native template's developer turn.

    The input is not mutated. Only the initial adjacent system/developer block
    is joined, using Relay's native two-newline separator. User, assistant and
    tool messages, including later policy-role messages, retain their order.
    """
    count = 0
    for message in messages:
        if message.get("role") not in {"system", "developer"}:
            break
        if not isinstance(message.get("content"), str) or message.get("tool_calls") or message.get("tool_call_id"):
            raise ValueError("Leading policy messages must contain plain instructions only.")
        count += 1
    if count == 0:
        return list(messages)
    policy = dict(messages[0])
    policy["role"] = "developer"
    policy["content"] = "\n\n".join(message["content"] for message in messages[:count])
    return [policy] + list(messages[count:])
