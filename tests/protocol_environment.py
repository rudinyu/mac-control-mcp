import functools
import json
import sys
import time

NO_DESKTOP_SESSION = (
    "This server process cannot reach the macOS desktop session, so the real lock state is unknown. "
    "It was probably started inside a command sandbox or over SSH; run the test outside the sandbox. "
    "Retrying from the same place gives the same result."
)


def desktop_session_missing(status):
    """True only when mac_status explicitly says its process has no desktop session."""
    return status.get("desktop_session_available") is False


def is_locked_desktop_unavailable(status, curtain):
    """Recognize only the observed locked-screen/no-display Curtain fault combination."""
    return (
        status.get("screen_locked") is True
        and status.get("display_available") is False
        and curtain.get("state") == "fault"
        and curtain.get("native_screen_locked") is True
        and type(curtain.get("display_count")) is int
        and curtain.get("display_count") == 0
    )


APPROVAL_WAIT_SECONDS = 180


def approval_pending(result):
    """The server asked the person in the MacControl window and nothing has been sent. The call can be repeated."""
    if not isinstance(result, dict) or result.get("isError") is not True:
        return False
    try:
        error = json.loads(result["content"][0]["text"])["error"]
        return (error["code"] == "PERMISSION_DENIED" and error["delivered"] is False
                and error["message"].startswith("The user has not approved ")
                and " yet. Nothing was read or sent. " in error["message"])
    except (KeyError, IndexError, TypeError, ValueError):
        return False


def waits_for_approval(request):
    """For the ``request(self, method, params, ...)`` of a live runner's MCP client.

    Since 0.128.22 the person is asked before an agent first uses an app. While the question is open the call is
    repeated, so the person has time to answer. Every other answer, including a refusal, is returned at once.
    """
    @functools.wraps(request)
    def with_approval(self, method, params=None, *args, **kwargs):
        deadline = time.monotonic() + APPROVAL_WAIT_SECONDS
        told = False
        while True:
            answer = request(self, method, params, *args, **kwargs)
            # Some clients return the whole message and others only its result.
            result = answer.get("result", answer) if isinstance(answer, dict) else answer
            if method != "tools/call" or not approval_pending(result) or time.monotonic() >= deadline:
                return answer
            if not told:
                print("Waiting for an answer in the MacControl window: this test wants to use its own test app.",
                      file=sys.stderr, flush=True)
                told = True
            time.sleep(1)
    return with_approval
