import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct ProblemReportReceiptTests {
    @Test(.bug(id: "problem-report-receipt-privacy", "A later report could include a previous server receipt"))
    func theDialogGetsTheReceiptButThePublicLogGetsOnlyTheUploadOutcome() throws {
        let data = Data(#"{"report_id":"ticket: test-server-note"}"#.utf8)
        let log = ProblemReportLog(text: "local note", gzip: Data(count: 123), scope: .currentRun)
        let receipt = try #require(ProblemReportUploadClient.acceptedReceipt(in: data, status: 201, for: log))

        #expect(receipt.id == "ticket: test-server-note")
        #expect(receipt.notice == "problem report uploaded status=201 bytes=123 scope=current_run")
    }
}
