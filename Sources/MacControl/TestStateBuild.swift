// Only for the server that scripts/ci.sh builds with -D MACCONTROL_TEST_STATE to run tests/test_protocol.py.
// That server keeps its approvals in a folder of the test's own, so it must not be able to use this Mac: these take
// the place of the system's functions, and it reports both permissions as missing whatever its parent process has.
#if MACCONTROL_TEST_STATE
func AXIsProcessTrusted() -> Bool { false }
func CGPreflightScreenCaptureAccess() -> Bool { false }
#endif
