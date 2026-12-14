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
