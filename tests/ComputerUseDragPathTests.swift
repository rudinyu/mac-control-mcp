import Foundation

@main
struct ComputerUseDragPathTests {
    static func main() throws {
        let legacy = try ComputerUseDragPath.parse(nil, imageWidth: 100, imageHeight: 80)
        precondition(legacy.isEmpty, "omitted path must preserve the legacy straight drag")

        let parsed = try ComputerUseDragPath.parse([
            ["x": 20.5, "y": 30], ["x": 40, "y": 50.25]
        ], imageWidth: 100, imageHeight: 80)
        precondition(parsed == [ComputerUseDragWaypoint(x: 20.5, y: 30),
                                ComputerUseDragWaypoint(x: 40, y: 50.25)],
                     "waypoints must retain their exact screenshot-pixel coordinates and order")

        let maximum = (0..<ComputerUseDragPath.maximumWaypointCount).map { ["x": $0, "y": 1] }
        let parsedMaximum = try ComputerUseDragPath.parse(maximum, imageWidth: 100, imageHeight: 80)
        precondition(parsedMaximum.count == 32,
                     "the configured waypoint limit must be accepted")

        let start = ComputerUseDragWaypoint(x: 0, y: 0)
        let waypoint = ComputerUseDragWaypoint(x: 60.1, y: 30.2)
        let end = ComputerUseDragWaypoint(x: 90.3, y: 60.4)
        let plan = ComputerUseDragPath.eventPlan(from: start, through: [waypoint], to: end)
        precondition(plan.first == ComputerUseDragStep(kind: .mouseDown, point: start),
                     "a drag must begin with exactly one mouse-down")
        precondition(plan.last == ComputerUseDragStep(kind: .mouseUp, point: end),
                     "a drag must end with exactly one mouse-up")
        precondition(plan.filter { $0.kind == .mouseDown }.count == 1 &&
                     plan.filter { $0.kind == .mouseUp }.count == 1,
                     "a multi-segment drag must have one down and one up")
        precondition(plan.count == 2 + 2 * ComputerUseDragPath.dragStepsPerSegment,
                     "each segment must have twelve interpolated drag events")
        precondition(plan[ComputerUseDragPath.dragStepsPerSegment].point == waypoint,
                     "the first segment must end exactly on the supplied waypoint")
        precondition(plan[ComputerUseDragPath.dragStepsPerSegment + 1].kind == .mouseDragged,
                     "the waypoint is reached while the button remains down")
        precondition(plan[2 * ComputerUseDragPath.dragStepsPerSegment].point == end,
                     "the final interpolated drag event must land exactly on the destination")

        let legacyPlan = ComputerUseDragPath.eventPlan(from: start, through: legacy, to: end)
        precondition(legacyPlan.count == 2 + ComputerUseDragPath.dragStepsPerSegment,
                     "the no-path plan must keep the prior twelve-step straight interpolation")

        let invalidCases: [(Any?, ComputerUseDragPathError)] = [
            ("bad", .invalidPathType),
            ([Any](), .emptyPath),
            ((0...32).map { ["x": $0, "y": 1] }, .tooManyWaypoints),
            ([Any](["not a waypoint"]), .invalidWaypoint(0)),
            ([Any]([["x": 1]]), .invalidWaypoint(0)),
            ([Any]([["x": 1, "y": 2, "z": 3]]), .invalidWaypoint(0)),
            ([Any]([["x": true, "y": 2]]), .invalidCoordinate(0, "x")),
            ([Any]([["x": Double.infinity, "y": 2]]), .invalidCoordinate(0, "x")),
            ([Any]([["x": -1, "y": 2]]), .outOfBounds(0)),
            ([Any]([["x": 100, "y": 2]]), .outOfBounds(0)),
            ([Any]([["x": 1, "y": 80]]), .outOfBounds(0)),
        ]
        for (raw, expected) in invalidCases {
            do {
                _ = try ComputerUseDragPath.parse(raw, imageWidth: 100, imageHeight: 80)
                preconditionFailure("invalid path should be rejected: \(expected)")
            } catch let error as ComputerUseDragPathError {
                precondition(error == expected, "expected \(expected), got \(error)")
            }
        }

        print("Computer-use drag path tests passed")
    }
}
