import Foundation

package enum DumptruckChecks {
    @MainActor
    package static func runAll() async throws {
        if CommandLine.arguments.contains("--shoot-day") {
            try await ShootDayCheck.run()
            print("ShootDayCheck: PASS")
            return
        }
        ArcadeRulesCheck.run()
        print("ArcadeRulesCheck: PASS")

        await BatchSourceStagingCheck.run()
        print("BatchSourceStagingCheck: PASS")

        try CameraTermsCheck.run()
        print("CameraTermsCheck: PASS")

        try await ControlInterfaceCheck.run()
        print("ControlInterfaceCheck: PASS")
        try await ControlCommandsCheck.run()
        print("ControlCommandsCheck: PASS")

        try await DesktopQACheck.run()
        print("DesktopQACheck: PASS")

        try await EvidenceParserCheck.run()
        print("EvidenceParserCheck: PASS")

        try ExistingVerificationCheck.run()
        print("ExistingVerificationCheck: PASS")

        try ExtraDestinationFolderCheck.run()
        print("ExtraDestinationFolderCheck: PASS")

        try HistoryExportCheck.run()
        print("HistoryExportCheck: PASS")

        try IngestPresetCheck.run()
        print("IngestPresetCheck: PASS")

        try await JobFailureCheck.run()

        try JobJournalCheck.run()
        print("JobJournalCheck: PASS")

        OrphanEngineCheck.run()
        print("OrphanEngineCheck: PASS")

        try await QueueControlCheck.run()
        print("QueueControlCheck: PASS")

        try SourceDropRoutingCheck.run()
        print("SourceDropRoutingCheck: PASS")

        try await ShootDayCheck.run()
        print("ShootDayCheck: PASS")

        try await SetupFlowCheck.run()
        print("SetupFlowCheck: PASS")

        try LooseSourceStagingCheck.run()
        print("LooseSourceStagingCheck: PASS")

        TemplateRendererCheck.run()
        print("TemplateRendererCheck: PASS")

        try TerminalJournalCheck.run()
        print("TerminalJournalCheck: PASS")

        ThroughputCheck.run()
        print("ThroughputCheck: PASS")

        try await WebhookNotificationCheck.run()
        print("WebhookNotificationCheck: PASS")

        print("All registered check suites passed.")
    }
}
