import Foundation
import Testing
@testable import CPMDiveCore
import CPMDiveTestSupport

@Test func fakeLogSinkRecordsEntriesWithoutWritingOutput() {
    let sink = FakeLogSink()

    sink.log(.warning, category: "test", "mensagem registrada")

    #expect(sink.records() == [LogRecord(level: .warning, category: "test", message: "mensagem registrada")])
}
