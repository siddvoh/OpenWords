public enum FnKeyAction: Equatable {
    case startRecording
    case stopRecording
}

public struct FnKeyStateMachine {
    private var wasFnDown = false

    public init() {}

    public mutating func update(isFnDown: Bool) -> FnKeyAction? {
        defer { wasFnDown = isFnDown }

        if isFnDown && !wasFnDown {
            return .startRecording
        }

        if !isFnDown && wasFnDown {
            return .stopRecording
        }

        return nil
    }
}
