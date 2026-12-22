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
