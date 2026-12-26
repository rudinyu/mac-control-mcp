import functools
import json
import os
import shutil
import subprocess
import sys
import time

TEST_STATE_VARIABLE = "MACCONTROL_TEST_STATE_DIRECTORY"
USER_HANDOFF_STATE_DIRECTORY = "tw.com.eaman.MacControl.curtain"

NO_DESKTOP_SESSION = (
    "This server process cannot reach the macOS desktop session, so the real lock state is unknown. "
    "It was probably started inside a command sandbox or over SSH; run the test outside the sandbox. "
    "Retrying from the same place gives the same result."
)


def user_state_directory():
    runtime_directory = subprocess.run(
        ["/usr/bin/getconf", "DARWIN_USER_DIR"], capture_output=True, text=True, check=True, timeout=5,
    ).stdout.strip()
    return os.path.join(runtime_directory, USER_HANDOFF_STATE_DIRECTORY)


def make_test_state(state, always):
    """A state folder for the test-state server in which the person always allowed these apps; {} is the whole screen."""
    directory = os.path.join(state, USER_HANDOFF_STATE_DIRECTORY)
    os.makedirs(directory, mode=0o700)
    os.chmod(state, 0o700)
    with open(os.open(os.path.join(directory, "app-approvals.json"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as answers:
        json.dump({"version": 1, "always": always, "sessions": [], "offersAlways": True}, answers)
    # A running MacControl.app publishes that its curtain is off, and without that the server reports a fault.
    published = os.path.join(user_state_directory(), "status")
    if os.path.isfile(published):
        shutil.copy(published, os.path.join(directory, "status"))
    return state


def require_test_state_server(path):
    """Tests that answer questions must not reach the person's own approvals, so they refuse the real server."""
    with open(path, "rb") as program:
        if TEST_STATE_VARIABLE.encode() not in program.read():
            sys.exit(f"{path} would save this test's answers in your own approvals. "
                     "Pass the server that scripts/ci.sh builds with -D MACCONTROL_TEST_STATE.")
    return path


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
MACCONTROL_BUNDLE_ID = "tw.com.eaman.MacControl"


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


def approve_before_launch(mcp, bundle_id):
    """Have the person approve a test app before a runner records the pointer and front app, because answering changes both.

    Nothing has this unique bundle ID yet, so the launch can only raise the question and then find no app.
    """
    error = mcp.call("mac_launch_app", {"bundle_id": bundle_id, "background": True})[1]
    if not isinstance(error, dict) or error.get("code") != "APP_NOT_FOUND" or error.get("delivered") is not False:
        code = error.get("code") if isinstance(error, dict) else "none"
        raise AssertionError(f"The test app was not approved, or something else has its bundle ID: code={code}")


def wait_until_left_alone(mcp, still_seconds=8, timeout=120):
    """Wait for the same front app, not MacControl, and a still pointer.

    MacControl needs five seconds without local use for background input and for the shared clipboard, and 30 for an
    action that may take the desktop.
    """
    deadline = time.monotonic() + timeout
    previous, since = None, time.monotonic()
    while previous is None or time.monotonic() - since < still_seconds:
        if time.monotonic() >= deadline:
            raise AssertionError("The pointer kept moving or MacControl stayed in front; no test app was launched")
        status, error = mcp.call("mac_status", {})[:2]
        if error is not None:
            raise AssertionError(f"mac_status failed: {error.get('code')}")
        front, cursor = status.get("frontmost_bundle_id"), status.get("cursor_display")
        current = None if front in (None, MACCONTROL_BUNDLE_ID) or not cursor else (front, cursor)
        if current is None or current != previous:
            previous, since = current, time.monotonic()
        time.sleep(0.25)
