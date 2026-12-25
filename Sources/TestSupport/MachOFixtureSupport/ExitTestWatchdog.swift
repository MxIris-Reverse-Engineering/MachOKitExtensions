import Foundation

/// Ends a child process that hangs, so that the exit test it runs fails
/// instead of stalling the whole run.
package enum ExitTestWatchdog {
    /// The exit code of a child process that did not finish in time.
    package static let exitCode: Int32 = 3

    /// Runs `body` and exits: with success when it answers `true`, with
    /// ``exitCode`` when it is still running after `seconds`.
    package static func exit(within seconds: Int = 10, _ body: () -> Bool) -> Never {
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
            Foundation.exit(exitCode)
        }
        Foundation.exit(body() ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
