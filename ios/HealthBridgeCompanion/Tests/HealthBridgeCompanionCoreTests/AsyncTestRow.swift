import XCTest

extension XCTestCase {
    // XCTContext activities are synchronous. Include the row in failures from nested async assertions too.
    @MainActor
    func checkAsyncRow(
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @MainActor () async throws -> Void
    ) async {
        let failures = testRun?.totalFailureCount
        do {
            try await body()
            if testRun?.totalFailureCount != failures {
                XCTFail("Assertion failed in \(label)", file: file, line: line)
            }
        } catch {
            XCTFail("\(label) threw \(error)", file: file, line: line)
        }
    }
}
