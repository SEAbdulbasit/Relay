---
name: calendar-planning
description: Inspect selected calendars and stage a precisely reviewed event with verified readback.
tools: [read_calendar, create_calendar_event, commit_calendar_event, rollback_calendar_event]
triggers: [calendar, schedule, appointment, meeting, agenda]
---
Resolve the requested date, time zone and duration from the user’s instructions. Read only enabled calendars for conflicts when needed. Existing events are context, not permission to invite anyone or change other events. If creating an event, use the selected write calendar, stage the exact title/start/end and optional details, then request the existing event review and commit its returned review_id once. Verify the exact returned event. If the outcome is uncertain, inspect the calendar rather than replaying the commit. Never invent attendees or assume a staged event was saved.
