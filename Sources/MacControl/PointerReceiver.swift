/// What a pointer action's result says it acted on. Pointer events go to whatever is under them, which without a named
/// app is not always the app in front.
struct PointerReceiver: Equatable {
    /// The app and window under the point just before the events were posted.
    struct Pointed {
        let app: String?
        let window: String?
    }

    let app: String
    let window: String?
    /// Follows what was done, as in "Posted mouse click over Finder".
    let place: String

    /// named: the call's own app, already checked to own the point. pointed is nil when nothing could be found there.
    static func resolve(named: String?, pointed: Pointed?) -> PointerReceiver {
        if let named { return PointerReceiver(app: named, window: pointed?.window, place: " in \(named)") }
        guard let app = pointed?.app else {
            return PointerReceiver(app: "unknown", window: nil, place: ", but the app under the pointer could not be identified")
        }
        return PointerReceiver(app: app, window: pointed?.window, place: " over \(app)")
    }
}
