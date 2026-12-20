"""The injected kanban protocol must agree with who the session is and what it can call.

Two halves, two audiences. A dispatcher-spawned card session holds the reporting tools only and
the routing handlers refuse a ``HERMES_KANBAN_TASK`` caller, so it gets the lifecycle half and
never the fan-out playbook — even if a schema-assembly path leaks ``kanban_create`` into its
tool list. A session that owns no card and really holds ``kanban_create`` (an orchestrator
profile) gets the fan-out half and none of the headless card rules.
"""
from __future__ import annotations

from agent.prompt_builder import KANBAN_GUIDANCE, build_kanban_guidance

WORKER_NAMES = {
    "kanban_show", "kanban_complete", "kanban_block", "kanban_schedule",
    "kanban_request_review", "kanban_request_changes", "kanban_heartbeat",
    "kanban_comment", "kanban_attach", "kanban_attach_url", "kanban_attachments",
}
ORCHESTRATOR_NAMES = WORKER_NAMES | {"kanban_list", "kanban_create", "kanban_link", "kanban_unblock"}


def test_card_guidance_never_points_at_a_routing_tool():
    guidance = build_kanban_guidance(WORKER_NAMES, owns_card=True)

    for tool in ("`kanban_create`", "`kanban_link`", "`kanban_list`", "`kanban_unblock`", "created_cards"):
        assert tool not in guidance
    assert "`hermes kanban create`" in guidance, "the shell fallback must be forbidden by name"
    assert "summary or metadata" in guidance, "a card must be told where follow-up work goes"


def test_card_guidance_is_the_default_block():
    """``KANBAN_GUIDANCE`` is what a card session gets, and a leaked routing tool changes nothing."""
    assert build_kanban_guidance(WORKER_NAMES, owns_card=True) == KANBAN_GUIDANCE
    assert build_kanban_guidance(ORCHESTRATOR_NAMES, owns_card=True) == KANBAN_GUIDANCE


def test_card_guidance_without_reporting_tools_is_silent():
    """Neither half applies to a card session whose schema lacks the reporting tools."""
    assert build_kanban_guidance({"kanban_create"}, owns_card=True) == ""
    assert build_kanban_guidance(owns_card=True) == ""


def test_orchestrator_guidance_carries_the_fan_out_playbook():
    guidance = build_kanban_guidance(ORCHESTRATOR_NAMES)

    assert "## Orchestrator mode" in guidance
    assert "`kanban_create`" in guidance
    assert "created_cards" in guidance
    assert "parents=[...]" in guidance
    assert "Do not assign follow-up work to yourself" in guidance
    assert "Decision ownership" in guidance, "shared decisions are the orchestrator's call"


def test_orchestrator_guidance_requires_a_callable_create():
    """No routing tool means no fan-out advice: the schema and the prompt agree."""
    assert build_kanban_guidance(WORKER_NAMES) == ""
    assert build_kanban_guidance() == ""


def test_fan_out_guidance_requires_the_handlers_to_accept_it():
    """A cron run inside a worker or a delegate child holds no licence to fan out, even when
    ``kanban_create`` sits in its schema — the handlers refuse it. A card session keeps its
    lifecycle half, which does not depend on the fan-out gate."""
    assert build_kanban_guidance(ORCHESTRATOR_NAMES, fan_out_allowed=False) == ""
    assert build_kanban_guidance(
        ORCHESTRATOR_NAMES, owns_card=True, fan_out_allowed=False) == KANBAN_GUIDANCE


def test_orchestrator_guidance_omits_the_headless_card_protocol():
    """An orchestrator session owns no card and is not necessarily headless."""
    guidance = build_kanban_guidance(ORCHESTRATOR_NAMES)

    assert "You have been assigned ONE task" not in guidance
    assert "## Do NOT" not in guidance
    assert "You are running headless" not in guidance
    assert "kanban_show" not in guidance


def test_card_guidance_keeps_the_reporting_and_ownership_rules():
    guidance = build_kanban_guidance(WORKER_NAMES, owns_card=True)
    for tool in ("kanban_show", "kanban_complete", "kanban_block", "kanban_request_review",
                 "kanban_heartbeat", "kanban_comment"):
        assert tool in guidance
    assert "## Do NOT" in guidance
    assert "delegate_task" in guidance
