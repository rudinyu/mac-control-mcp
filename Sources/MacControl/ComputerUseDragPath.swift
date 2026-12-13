import CoreFoundation
import CoreGraphics
import Foundation

struct ComputerUseDragWaypoint: Equatable {
    let x: Double
    let y: Double
}

enum ComputerUseDragStepKind: Equatable {
    case mouseDown
    case mouseDragged
    case mouseUp
}

struct ComputerUseDragStep: Equatable {
    let kind: ComputerUseDragStepKind
    let point: ComputerUseDragWaypoint
    let modifierFlags: CGEventFlags

    init(kind: ComputerUseDragStepKind, point: ComputerUseDragWaypoint, modifierFlags: CGEventFlags = []) {
        self.kind = kind
        self.point = point
        self.modifierFlags = modifierFlags
    }

    var abortReleaseModifierFlags: CGEventFlags { modifierFlags }
}

enum ComputerUseDragPathError: Error, Equatable, LocalizedError {
    case invalidPathType
    case emptyPath
    case tooManyWaypoints
    case invalidWaypoint(Int)
    case invalidCoordinate(Int, String)
    case outOfBounds(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPathType:
            return "path must be an array of waypoint objects. No input was sent."
        case .emptyPath:
            return "path must contain at least one intermediate waypoint when provided. No input was sent."
        case .tooManyWaypoints:
            return "path may contain at most 32 intermediate waypoints. No input was sent."
        case let .invalidWaypoint(index):
            return "path[\(index)] must contain only numeric x and y coordinates. No input was sent."
        case let .invalidCoordinate(index, name):
            return "path[\(index)].\(name) must be a finite number. No input was sent."
        case let .outOfBounds(index):
            return "path[\(index)] must be inside the exact returned screenshot. No input was sent."
        }
    }
}

enum ComputerUseDragPath {
    static let maximumWaypointCount = 32
    static let dragStepsPerSegment = 12

    /// A missing path preserves the legacy straight drag. A supplied path must
    /// be a nonempty list of exact, in-bounds image-pixel waypoints.
    static func parse(_ rawPath: Any?, imageWidth: Int, imageHeight: Int) throws -> [ComputerUseDragWaypoint] {
        guard let rawPath else { return [] }
        guard let values = rawPath as? [Any] else { throw ComputerUseDragPathError.invalidPathType }
        guard !values.isEmpty else { throw ComputerUseDragPathError.emptyPath }
        guard values.count <= maximumWaypointCount else { throw ComputerUseDragPathError.tooManyWaypoints }
        guard imageWidth > 0, imageHeight > 0 else { throw ComputerUseDragPathError.invalidPathType }

        return try values.enumerated().map { index, value in
            guard let fields = value as? [String: Any],
                  Set(fields.keys) == Set(["x", "y"]) else {
                throw ComputerUseDragPathError.invalidWaypoint(index)
            }
            let x = try coordinate(fields["x"], index: index, name: "x")
            let y = try coordinate(fields["y"], index: index, name: "y")
            guard x >= 0, y >= 0, x < Double(imageWidth), y < Double(imageHeight) else {
                throw ComputerUseDragPathError.outOfBounds(index)
            }
            return ComputerUseDragWaypoint(x: x, y: y)
        }
    }

    /// Produces one down, twelve interpolated drags per segment (ending exactly
    /// at each waypoint and the destination), and one final up.
    static func eventPlan(from start: ComputerUseDragWaypoint,
                          through waypoints: [ComputerUseDragWaypoint],
                          to end: ComputerUseDragWaypoint,
                          modifierFlags: CGEventFlags = []) -> [ComputerUseDragStep] {
        var steps = [ComputerUseDragStep(kind: .mouseDown, point: start, modifierFlags: modifierFlags)]
        for target in waypoints + [end] {
            let origin = steps.last!.point
            for number in 1...dragStepsPerSegment {
                let point: ComputerUseDragWaypoint
                if number == dragStepsPerSegment {
                    point = target
                } else {
                    let fraction = Double(number) / Double(dragStepsPerSegment)
                    point = ComputerUseDragWaypoint(
                        x: origin.x + (target.x - origin.x) * fraction,
                        y: origin.y + (target.y - origin.y) * fraction
                    )
                }
                steps.append(ComputerUseDragStep(kind: .mouseDragged, point: point,
                                                 modifierFlags: modifierFlags))
            }
        }
        steps.append(ComputerUseDragStep(kind: .mouseUp, point: end, modifierFlags: modifierFlags))
        return steps
    }

    private static func coordinate(_ value: Any?, index: Int, name: String) throws -> Double {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw ComputerUseDragPathError.invalidCoordinate(index, name)
        }
        let coordinate = number.doubleValue
        guard coordinate.isFinite else { throw ComputerUseDragPathError.invalidCoordinate(index, name) }
        return coordinate
    }
}
