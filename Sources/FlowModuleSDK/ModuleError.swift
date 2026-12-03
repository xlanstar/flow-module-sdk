package import FlowModuleABI

/// A `FLOW_ERROR_*` with its message: what a call to Flow failed with, and what a module throws to fail with a specific
/// code. Any other error a module throws reaches Flow as `.failed` with its description.
public struct ModuleError: Error, Sendable, Hashable, CustomStringConvertible {
    public struct Code: RawRepresentable, Sendable, Hashable {
        public var rawValue: Int32

        public init(rawValue: Int32) {
            self.rawValue = rawValue
        }

        public static let failed = Code(rawValue: FLOW_ERROR_FAILED)
        /// The video decoder recovered but lost its reference frames: Flow keeps it, flushes it, and decodes again from
        /// the keyframe before the current position.
        public static let resetRequired = Code(rawValue: FLOW_ERROR_RESET_REQUIRED)
        /// A component with the same id is registered.
        public static let duplicate = Code(rawValue: FLOW_ERROR_DUPLICATE)
        /// The module was deactivated.
        public static let revoked = Code(rawValue: FLOW_ERROR_REVOKED)
        /// A capability is missing from Flow or from `FlowModule.uses`.
        public static let incompatible = Code(rawValue: FLOW_ERROR_INCOMPATIBLE)
    }

    public var code: Code
    /// A short English phrase for logs.
    public var message: String

    public init(_ code: Code = .failed, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(message) (\(code.rawValue))" }
}

extension ModuleHost {
    /// Reports `error` to Flow: its code, with its message set in `flow`.
    package func fail(_ flow: UnsafeMutablePointer<FlowError>?, _ error: any Error) -> Int32 {
        let failure = error as? ModuleError ?? ModuleError(.failed, String(describing: error))
        setError(flow, failure.message)
        return failure.code.rawValue
    }

    /// Runs a call to Flow that takes a `FlowError`; throws its code and message, which it then frees.
    package func check(_ body: (UnsafeMutablePointer<FlowError>) -> Int32) throws(ModuleError) {
        var error = FlowError.empty()
        let code = body(&error)
        let message = takeMessage(&error)
        guard code == FLOW_OK else { throw ModuleError(ModuleError.Code(rawValue: code), message) }
    }
}
