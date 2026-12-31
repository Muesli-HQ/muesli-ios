import XCTest

@MainActor
final class MuesliSmokeUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing"]
        app.launch()
        return app
    }

    func testDashboardOpensInsightsAndChangesActivityMetric() {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-mock-dictations"]
        app.launch()
        let insights = app.buttons["dashboard.insights"]
        XCTAssertTrue(insights.waitForExistence(timeout: 8))
        insights.tap()
        XCTAssertTrue(app.navigationBars["Insights"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["insights.range"].exists)
        app.buttons["insights.range"].tap()
        app.buttons["30 days"].tap()
        XCTAssertTrue(app.staticTexts["Words dictated · 30 days"].waitForExistence(timeout: 5))
        app.buttons["insights.range"].tap()
        app.buttons["All time"].tap()
        XCTAssertTrue(app.staticTexts["Activity"].waitForExistence(timeout: 5))
        app.segmentedControls.buttons["Meetings"].tap()
        app.segmentedControls.buttons["Words"].tap()
        captureActionButton(app, name: "Insights with local and Mac history")
        app.segmentedControls.buttons["From Mac"].tap()
        XCTAssertTrue(app.staticTexts["Activity"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(insights.waitForExistence(timeout: 5))
    }

    func testAudioImportOpensFilesPicker() {
        let app = launchApp()
        app.buttons["tab.meetings"].tap()
        let importButton = app.buttons["meetings.importAudio"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        importButton.tap()
        // The system document-picker service cold-starts on CI. Its remote
        // accessibility tree can arrive well after the app finishes presenting.
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 60), "Files picker did not become available")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Audio import Files picker"
        attachment.lifetime = .keepAlways
        add(attachment)
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 10), "Files picker did not dismiss")
        XCTAssertTrue(importButton.isHittable)
    }

    func testSidebarButtonRespondsInsideRoundedCorner() {
        let app = launchApp()
        let sidebar = app.buttons["Open sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 8))
        // Inside the rounded rectangle, outside its former circular hit target.
        sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.14)).tap()
        XCTAssertTrue(app.staticTexts["Pin up to 3 sections"].waitForExistence(timeout: 5))
    }

    func testMainShellShowsVoiceNotesSmokeState() {
        let app = launchApp()

        XCTAssertTrue(app.staticTexts["muesli"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.alerts["Audio Import"].exists)
        XCTAssertTrue(app.buttons["Quick Note"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Notepad"].exists)
        XCTAssertTrue(app.staticTexts["Start Quick Note"].exists)
        XCTAssertTrue(app.staticTexts["Recent Voice Notes"].exists)
        XCTAssertTrue(app.buttons["Transcription model"].exists)
        XCTAssertFalse(app.staticTexts["Listening"].exists)

        let notepad = app.segmentedControls["dictation.captureMode"].buttons["Notepad"]
        XCTAssertTrue(notepad.isEnabled)
        XCTAssertTrue(notepad.isHittable)
        notepad.tap()
        XCTAssertTrue(notepad.isSelected)
        // The record control exposes its title as the button's accessibility
        // label and intentionally hides its child text from accessibility.
        let startNotepad = app.buttons["dictation.primaryButton"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label == %@", "Start Notepad"),
            object: startNotepad
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 3), .completed)
        XCTAssertTrue(startNotepad.isEnabled)
    }

    func testOnboardingModelSelectionDuringDownload() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-model-progress",
                               "-muesli.onboarding.currentStep", "3"]
        app.launch()
        let picker = app.buttons["transcriptionModel.picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Downloading Parakeet Compact"]
            .waitForExistence(timeout: 5))
        picker.tap()
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let target = list.buttons["Whisper Large Turbo"]
        for _ in 0..<4 where !target.isHittable {
            list.swipeUp()
        }
        // Leave the scrolled list open across several progress callbacks.
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(target.isHittable)
        target.tap()
        let selectedDownload = app.staticTexts["Downloading Whisper Turbo"]
        XCTAssertTrue(selectedDownload.waitForExistence(timeout: 5))
        picker.tap()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(picker.isHittable)
        XCTAssertTrue(selectedDownload.exists)
    }

    func testSavedKeyboardVerificationSurvivesRelaunchAndCanBeReset() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing", "--muesli-ui-testing-keyboard-permissions",
            "-muesli.onboarding.currentStep", "1",
            "-muesli.onboarding.keyboardEnabledConfirmed", "YES",
            "-muesli.onboarding.fullAccessConfirmed", "YES"
        ]
        app.launch()
        let status = app.staticTexts["onboarding.keyboardVerificationStatus.verified"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        let verify = app.buttons["onboarding.verifyAgain"]
        for _ in 0..<5 where !verify.isHittable { app.swipeUp() }
        verify.tap()
        XCTAssertTrue(app.staticTexts["onboarding.keyboardVerificationStatus.pending"].waitForExistence(timeout: 3))
        XCTAssertFalse(status.exists)
        XCTAssertFalse(app.buttons["Continue"].isEnabled)
    }

    private func actionButtonApp(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-action-button-onboarding"] + arguments
        app.launch()
        return app
    }

    private func captureActionButton(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testShortcutWaveformInDynamicIsland() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-island-waveform", "--muesli-ui-testing-island-copy"]
        app.launch()
        XCTAssertTrue(app.staticTexts["islandPreview.ready"].waitForExistence(timeout: 15),
                      app.staticTexts["islandPreview.failure"].exists
                        ? app.staticTexts["islandPreview.failure"].label : "Island preview did not become ready")
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // SpringBoard can expose the compact Live Activity before its widget
        // children acquire labels. Long-press the center of the activity itself.
        let island = springboard.otherElements.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND identifier CONTAINS %@",
                        "jindo-container-view:", "WidgetRenderer-Activities")
        ).firstMatch
        func expandIsland() {
            guard island.waitForExistence(timeout: 30) else {
                XCTFail("SpringBoard did not present the Live Activity")
                return
            }
            island.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
        }
        let listening = springboard.staticTexts["Listening"]
        expandIsland()
        if !listening.waitForExistence(timeout: 10) {
            // On slower CI simulators the first long-press can land before
            // SpringBoard accepts gestures on the activity. Press once more.
            expandIsland()
        }
        XCTAssertTrue(listening.waitForExistence(timeout: 30),
                      "Dynamic Island did not expand to show Listening")
        captureActionButton(springboard, name: "Dynamic Island expanded dictation")
        XCTAssertTrue(springboard.buttons["Stop keyboard dictation recording"].exists)
        try await Task.sleep(for: .seconds(6))
        captureActionButton(springboard, name: "Dynamic Island returned to quiet")
        springboard.buttons["Stop keyboard dictation recording"].tap()
        let transcribing = springboard.staticTexts["Transcribing"]
        if !transcribing.waitForExistence(timeout: 5) {
            // SpringBoard may collapse the expanded presentation after an intent.
            // Reopen it rather than waiting for expanded-only text in compact UI.
            expandIsland()
        }
        XCTAssertTrue(transcribing.waitForExistence(timeout: 30), "Stop intent did not produce the processing state")
        XCTAssertFalse(springboard.staticTexts["Listening"].exists)
        captureActionButton(springboard, name: "Dynamic Island processing after recording")
        XCTAssertFalse(springboard.buttons["Stop keyboard dictation recording"].exists)
        // A synthetic recording has no audio background execution. Foreground
        // it to explicitly finish transcription; retain the real Stop intent and
        // copy deep-link assertions without racing a background timer.
        app.activate()
        let finish = app.buttons["islandPreview.finish"]
        XCTAssertTrue(finish.waitForExistence(timeout: 10))
        finish.tap()
        // Finish only requests completion. Stay foregrounded until ActivityKit
        // has accepted copy state and the fixture has released its background task.
        XCTAssertTrue(app.staticTexts["islandPreview.copyPublished"].waitForExistence(timeout: 30),
                      "Fixture did not publish copy state before backgrounding")
        XCUIDevice.shared.press(.home)
        expandIsland()
        let copy = springboard.buttons["Open to copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 30), "Completed preview did not expose the copy link")
        captureActionButton(springboard, name: "Dynamic Island transcript ready to copy")
        copy.tap()
        XCTAssertTrue(app.alerts["Copied to clipboard"].waitForExistence(timeout: 8))
        captureActionButton(app, name: "Dictation copied in foreground")
        app.alerts["Copied to clipboard"].buttons["OK"].tap()
    }

    func testSettingsOpensActionButtonConfiguration() {
        let app = launchApp()
        let settings = app.buttons["tab.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.tap()

        let actionButton = app.staticTexts["Action Button"].firstMatch
        XCTAssertTrue(actionButton.waitForExistence(timeout: 5))
        XCTAssertTrue(actionButton.isHittable)
        captureActionButton(app, name: "Settings Action Button entry")
        actionButton.tap()

        // Settings resumes any saved setup step, including Prepare and Add.
        // Verify navigation into the actual setup screen instead of assuming
        // which step another test (or the user) previously left open.
        XCTAssertTrue(app.buttons["Close setup"].waitForExistence(timeout: 5))
        // A finished setup opens the summary instead of a setup step.
        let primary = app.buttons["actionButton.primaryAction"]
        let assignment = app.buttons["actionButton.openSettings"]
        let summary = app.buttons["actionButton.done"]
        XCTAssertTrue(primary.waitForExistence(timeout: 3) || assignment.waitForExistence(timeout: 3)
            || summary.waitForExistence(timeout: 3))
        captureActionButton(app, name: "Action Button opened from Settings")
    }

    func testCompletedActionButtonSetupDoesNotOccupyDashboard() {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "-muesli.actionButton.onboarding.completed", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["tab.settings"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["dictation.actionButtonInvitation"].exists)
        captureActionButton(app, name: "Dashboard after Action Button setup")
        app.buttons["tab.settings"].tap()
        let entry = app.staticTexts["Action Button"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        XCTAssertTrue(app.buttons["Close setup"].waitForExistence(timeout: 5))
    }

    func testActionButtonAddStepExplainsImportBeforeAssignment() {
        let app = actionButtonApp(["--muesli-ui-testing-action-button-add"])
        let add = app.buttons["actionButton.primaryAction"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        XCTAssertEqual(add.label, "Add to Shortcuts")
        XCTAssertFalse(app.buttons["actionButton.openSettings"].exists)
        captureActionButton(app, name: "Muesli guided import")
    }

    func testActionButtonClipboardSetupDoesNotRequireKeyboard() {
        let app = actionButtonApp()
        XCTAssertTrue(app.buttons["actionButton.mode.dictation"].waitForExistence(timeout: 8))
        app.buttons["actionButton.mode.dictation"].tap()
        app.buttons["actionButton.primaryAction"].tap()
        XCTAssertFalse(app.staticTexts["Verify the keyboard"].exists)
        XCTAssertFalse(app.textFields["onboarding.keyboardVerificationField"].exists)
        captureActionButton(app, name: "Muesli clipboard readiness")
    }

    func testActionButtonMeetingSetupDoesNotRequireKeyboard() {
        let app = actionButtonApp()
        XCTAssertTrue(app.buttons["actionButton.mode.meeting"].waitForExistence(timeout: 8))
        app.buttons["actionButton.mode.meeting"].tap()
        captureActionButton(app, name: "Muesli meeting choice")
        app.buttons["actionButton.primaryAction"].tap()
        XCTAssertTrue(app.staticTexts["Let Muesli listen."].exists)
        XCTAssertFalse(app.staticTexts["Verify the keyboard"].exists)
        XCTAssertFalse(app.segmentedControls["actionButton.delivery"].exists)
        captureActionButton(app, name: "Muesli meeting readiness")
    }

    func testActionButtonAssignmentUsesExactShortcutAndSettingsDestination() {
        let app = actionButtonApp(["--muesli-ui-testing-action-button-assignment", "--muesli-ui-testing-action-button-meeting"])
        XCTAssertTrue(app.buttons["actionButton.openSettings"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["actionButton.openSettings"].label, "Open Settings")
        XCTAssertTrue(app.staticTexts["Muesli Meeting Note"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["The button below opens Muesli’s settings. Go back to the main Settings list, then select Action Button."].exists)
        XCTAssertFalse(app.staticTexts["Your Action Button is ready"].exists)
        captureActionButton(app, name: "Muesli meeting assignment")
    }

    func testActionButtonAssignmentFinishesWithoutRecordingTest() {
        let app = actionButtonApp(["--muesli-ui-testing-action-button-returned"])
        let done = app.buttons["I’ve assigned it"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["actionButton.testResult"].exists)
        done.tap()
        XCTAssertFalse(app.buttons["actionButton.openSettings"].exists)
    }

    func testActionButtonPrimaryButtonIsTappableOutsideItsTitle() {
        let app = actionButtonApp()
        let primary = app.buttons["actionButton.primaryAction"]
        XCTAssertTrue(primary.waitForExistence(timeout: 8))
        // Near the right edge, well clear of the centred title.
        primary.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["BEFORE YOU BEGIN"].waitForExistence(timeout: 5))
    }

    func testConfiguredActionButtonOpensSummaryAndSwitchesInOneStep() {
        let app = actionButtonApp(["--muesli-ui-testing-action-button-manage"])
        let done = app.buttons["actionButton.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Your button is ready."].exists)
        let otherMode = app.buttons["actionButton.mode.meeting"].exists
            ? app.buttons["actionButton.mode.meeting"] : app.buttons["actionButton.mode.dictation"]
        XCTAssertTrue(otherMode.exists)
        otherMode.tap()
        XCTAssertTrue(app.buttons["actionButton.openSettings"].waitForExistence(timeout: 5)
            || app.buttons["actionButton.primaryAction"].exists)
        XCTAssertFalse(app.buttons["actionButton.done"].exists)
    }

    func testActionButtonAssignmentKeepsSettingsAccessibleAtLargestTextSize() {
        let app = actionButtonApp([
            "--muesli-ui-testing-action-button-assignment",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let settings = app.buttons["actionButton.openSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.exists)
        // A partially clipped button can already be hittable. Scroll until its
        // entire frame is inside the viewport before asserting accessibility.
        for _ in 0..<10 {
            let viewport = scrollView.frame.intersection(app.frame)
            if settings.isHittable && viewport.contains(settings.frame) { break }
            scrollView.swipeUp()
        }
        XCTAssertTrue(settings.isHittable)
        XCTAssertTrue(app.buttons["Close setup"].isHittable)
        XCTAssertTrue(scrollView.frame.intersection(app.frame).contains(settings.frame),
                      "Open Settings must be fully visible after scrolling")
        XCTAssertLessThanOrEqual(settings.frame.maxY, app.frame.maxY)
        captureActionButton(app, name: "Muesli assignment accessibility text size")
    }

    func testStartNotepadBeginsRecordingWithoutASecondMicTap() {
        addUIInterruptionMonitor(withDescription: "Microphone permission") { alert in
            let allowButton = alert.buttons["Allow"]
            guard allowButton.exists else { return false }
            allowButton.tap()
            return true
        }

        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-direct-start-notepad",
        ]
        app.launch()
        app.buttons["Notepad"].tap()
        let startNotepad = app.buttons.matching(NSPredicate(format: "label == %@", "Start Notepad")).firstMatch
        XCTAssertTrue(startNotepad.waitForExistence(timeout: 3))
        startNotepad.tap()

        XCTAssertTrue(app.textViews["notepad.editor"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["notepad.stopButton"].exists)
        let waveform = app.otherElements["notepad.waveform"]
        let stopBurst = app.buttons["notepad.stopButton"]
        XCTAssertTrue(waveform.exists)
        let discardBurst = app.buttons["notepad.discardBurstButton"]
        XCTAssertTrue(discardBurst.exists)
        XCTAssertLessThan(discardBurst.frame.maxX, waveform.frame.minX)
        XCTAssertLessThan(waveform.frame.maxX, stopBurst.frame.minX)
        XCTAssertEqual(stopBurst.frame.midY, discardBurst.frame.midY, accuracy: 1)
        XCTAssertEqual(
            waveform.frame.minX - discardBurst.frame.maxX,
            stopBurst.frame.minX - waveform.frame.maxX,
            accuracy: 1
        )
        XCTAssertFalse(app.staticTexts["notepad.recordingStatus"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Notepad direct-start active state"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        discardBurst.tap()
        XCTAssertTrue(app.textViews["notepad.editor"].exists)
        XCTAssertTrue(app.buttons["notepad.microphoneButton"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["notepad.stopButton"].exists)
    }

    func testActiveCapturePreviewReplacesModelControlWithWaveform() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-preview-waveform",
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Transcription model"].exists)
    }

    func testActiveQuickNoteUsesDedicatedStopAndDiscardControls() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-active-quick-note",
            "--muesli-preview-waveform",
        ]
        app.launch()

        let discard = app.buttons["Discard Recording"]
        let stopMatches = app.buttons.matching(NSPredicate(format: "label == %@", "Stop Recording"))
        XCTAssertTrue(stopMatches.firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(discard.exists)
        guard let stop = stopMatches.allElementsBoundByIndex.min(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else {
            return XCTFail("Expected a dedicated Stop Recording button")
        }
        XCTAssertFalse(app.buttons["Transcription model"].exists)
        XCTAssertEqual(discard.frame.midY, stop.frame.midY, accuracy: 1)
        XCTAssertEqual(discard.frame.width, stop.frame.width, accuracy: 1)
        XCTAssertEqual(discard.frame.height, stop.frame.height, accuracy: 1)
        XCTAssertEqual(
            (discard.frame.midX + stop.frame.midX) / 2,
            app.otherElements["dictation.recorderPanel"].frame.midX,
            accuracy: 2
        )

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Active Quick Note with unobstructed elapsed timer"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testTabSwitcherNavigatesToMeetings() {
        let app = launchApp()

        XCTAssertTrue(app.buttons["tab.meetings"].waitForExistence(timeout: 8))
        app.buttons["tab.meetings"].tap()

        XCTAssertTrue(app.staticTexts["Meetings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Start a new meeting"].waitForExistence(timeout: 5))
    }

    func testSettingsPrioritizeCoreWorkflowsAndAboutListsOpenSourceLibraries() {
        let app = launchApp()

        XCTAssertTrue(app.buttons["tab.settings"].waitForExistence(timeout: 8))
        app.buttons["tab.settings"].tap()

        XCTAssertTrue(app.staticTexts["Voice Notes"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Meetings"].exists)
        XCTAssertFalse(app.staticTexts["Status"].exists)

        let about = app.staticTexts["About"]
        // A partially visible row can receive a tap on the floating tab bar.
        let settingsTab = app.buttons["tab.settings"]
        for _ in 0..<5 {
            if about.exists && about.isHittable && about.frame.maxY < settingsTab.frame.minY { break }
            app.swipeUp()
        }
        XCTAssertTrue(about.isHittable)
        about.tap()

        XCTAssertTrue(app.staticTexts["About"].waitForExistence(timeout: 5))
        let openSourceHeader = app.staticTexts["OPEN SOURCE LIBRARIES"]
        for _ in 0..<4 where !openSourceHeader.exists {
            app.swipeUp()
        }
        XCTAssertTrue(openSourceHeader.exists)
        XCTAssertTrue(app.staticTexts["FluidAudio"].exists)
        XCTAssertTrue(app.staticTexts["WhisperKit"].exists)
        XCTAssertTrue(app.staticTexts["TelemetryDeck Swift SDK"].exists)
        XCTAssertTrue(app.staticTexts["SQLite"].exists)
    }

    func testModelsSettingsPrepareAutomaticallyWithoutPersistentPrepareButton() {
        let app = launchApp()

        XCTAssertTrue(app.buttons["tab.settings"].waitForExistence(timeout: 8))
        app.buttons["tab.settings"].tap()

        let models = app.staticTexts["Models"]
        for _ in 0..<3 where !models.exists {
            app.swipeUp()
        }
        XCTAssertTrue(models.exists)
        models.tap()

        XCTAssertTrue(app.otherElements["Transcription model"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Prepare Model"].exists)
        XCTAssertTrue(app.otherElements["model.card.parakeet"].exists)
        let variant = app.buttons["model.variant.parakeet"]
        XCTAssertTrue(variant.exists)
        variant.tap()
        let v3 = app.buttons["Parakeet v3"]
        XCTAssertTrue(v3.waitForExistence(timeout: 3))
        v3.tap()
        XCTAssertTrue(app.staticTexts["Fast, reliable dictation in 25 languages."].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["model.select.parakeet-v3"].exists)
        variant.tap()
        XCTAssertTrue(app.buttons["Parakeet Compact"].waitForExistence(timeout: 3))
        app.buttons["Parakeet Compact"].tap()

        let removeModel = app.buttons["model.remove.parakeet-tdt-ctc-110m"]
        let tabBar = app.buttons["tab.settings"]
        // Short drags without momentum, so the button isn't scrolled past.
        for _ in 0..<8 {
            if removeModel.exists,
               removeModel.isHittable,
               removeModel.frame.maxY < tabBar.frame.minY {
                break
            }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        }
        XCTAssertTrue(removeModel.isHittable)
        XCTAssertTrue(removeModel.isEnabled)
        XCTAssertLessThan(removeModel.frame.maxY, tabBar.frame.minY)
        removeModel.tap()

        XCTAssertTrue(app.buttons["Remove Download"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Cancel"].exists)
        app.buttons["Cancel"].tap()

        for _ in 0..<4 where !app.buttons["Cleanup"].isHittable {
            app.swipeDown()
        }
        app.buttons["Cleanup"].tap()
        XCTAssertTrue(app.otherElements["model.card.cleanup"].waitForExistence(timeout: 3))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Cleanup model card"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testVoiceNotePreviewExpandsAndShowsMetadataBadges() {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-mock-dictations"]
        app.launch()

        let readMore = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'dictation.readMore.'")
        ).firstMatch
        XCTAssertTrue(readMore.waitForExistence(timeout: 8))
        let notesBadge = app.descendants(matching: .any)["voiceNote.badge.notes"].firstMatch
        let longFormBadge = app.descendants(matching: .any)["voiceNote.badge.longForm"].firstMatch
        let playAudio = app.buttons["voiceNote.playAudio"].firstMatch
        XCTAssertTrue(notesBadge.exists)
        XCTAssertTrue(longFormBadge.exists)
        XCTAssertTrue(playAudio.exists)

        // The first preview can sit under the floating tab bar, which would
        // take the tap, so scroll it up first.
        let window = app.windows.firstMatch
        for _ in 0..<3 where readMore.frame.maxY > window.frame.height * 0.7 {
            app.swipeUp()
        }
        readMore.tap()

        XCTAssertTrue(app.buttons[readMore.identifier].waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons[readMore.identifier].label, "Show less")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Expanded voice note preview with metadata badges"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        app.buttons[readMore.identifier].tap()
        XCTAssertEqual(app.buttons[readMore.identifier].label, "Read more")
        let collapsedScreenshot = XCTAttachment(screenshot: app.screenshot())
        collapsedScreenshot.name = "Collapsed four-line voice note preview"
        collapsedScreenshot.lifetime = .keepAlways
        add(collapsedScreenshot)
    }

    func testMissingDurableMeetingSuppressesPhantomLiveRuntime() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-missing-active-meeting-history",
        ]
        app.launch()

        XCTAssertTrue(app.buttons["tab.meetings"].waitForExistence(timeout: 8))
        app.buttons["tab.meetings"].tap()

        XCTAssertTrue(app.staticTexts["Start a new meeting"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Live meeting"].exists)
        XCTAssertFalse(app.buttons["Return to Meeting"].exists)
    }

    func testInterruptedPersistedMeetingIsPresentedAsRecoveryNotLiveCapture() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-interrupted-meeting-recovery",
        ]
        app.launch()

        XCTAssertTrue(app.buttons["tab.meetings"].waitForExistence(timeout: 8))
        app.buttons["tab.meetings"].tap()

        XCTAssertTrue(app.staticTexts["Meeting needs recovery"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Live meeting"].exists)
        app.buttons["Return to Meeting"].tap()
        XCTAssertTrue(app.staticTexts["Interrupted Meeting"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Recording interrupted"].exists)
        XCTAssertFalse(app.staticTexts["Listening"].exists)
        XCTAssertFalse(app.staticTexts["Audio is being captured locally"].exists)
        XCTAssertTrue(app.buttons["meetingDetail.stopButton"].exists)
    }

    func testProcessingMeetingDoesNotExposeCaptureControls() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-processing-meeting",
        ]
        app.launch()

        XCTAssertTrue(app.buttons["tab.meetings"].waitForExistence(timeout: 8))
        app.buttons["tab.meetings"].tap()

        XCTAssertTrue(app.staticTexts["Meeting processing"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Live meeting"].exists)
        app.buttons["Return to Meeting"].tap()
        XCTAssertTrue(app.staticTexts["Processing Meeting"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Processing audio"].exists)
        XCTAssertFalse(app.buttons["meetingDetail.stopButton"].exists)
        XCTAssertFalse(app.buttons["meetingDetail.discardButton"].exists)
    }

    func testProcessedMeetingDefaultsFromRawTranscriptToGeneratedSummary() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-processing-meeting-summary",
        ]
        app.launch()

        XCTAssertTrue(app.buttons["tab.meetings"].waitForExistence(timeout: 8))
        app.buttons["tab.meetings"].tap()
        XCTAssertTrue(app.buttons["Return to Meeting"].waitForExistence(timeout: 5))
        app.buttons["Return to Meeting"].tap()

        XCTAssertTrue(app.scrollViews["meeting.detail"].waitForExistence(timeout: 10),
                      "Return to Meeting did not open the meeting details")
        let rawTranscript = app.staticTexts["Raw transcript should no longer be selected after processing."]
        XCTAssertTrue(rawTranscript.waitForExistence(timeout: 5))
        let finish = app.buttons["meetingPreview.finish"]
        XCTAssertTrue(finish.waitForExistence(timeout: 5))
        finish.tap()
        XCTAssertTrue(app.staticTexts["The generated meeting summary is selected by default."].waitForExistence(timeout: 25))
        XCTAssertTrue(rawTranscript.waitForNonExistence(timeout: 5))
    }

    func testSearchAudioPlaybackIsDisabledDuringAnotherRecording() {
        assertSearchAudioPlaybackDisabled(during: "--muesli-ui-testing-search-during-recording")
    }

    func testSearchAudioPlaybackIsDisabledDuringMeetingRecording() {
        assertSearchAudioPlaybackDisabled(during: "--muesli-ui-testing-search-during-meeting")
    }

    private func assertSearchAudioPlaybackDisabled(during recordingArgument: String) {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-search-audio", recordingArgument]
        app.launch()
        app.buttons["dashboard.search"].tap()
        let field = app.textFields["Search notes, dictations, and meetings"]
        field.tap()
        field.typeText("scratchpad")
        app.buttons.containing(.staticText, identifier: "Field recording").firstMatch.tap()
        let play = app.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 8))
        XCTAssertFalse(play.isEnabled)
        XCTAssertTrue(app.staticTexts["scratchpad keyword"].exists)
    }

    func testDashboardSearchOpensRetainedAudioWithoutDictationResult() {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-search-audio", "--muesli-ui-testing-session-only"]
        app.launch()
        app.buttons["dashboard.search"].tap()
        let field = app.textFields["Search notes, dictations, and meetings"]
        field.tap()
        field.typeText("Session-only")
        app.buttons.containing(.staticText, identifier: "Field recording").firstMatch.tap()
        XCTAssertTrue(app.buttons["Save to Files"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Share"].exists)
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Play"].isEnabled)
        XCTAssertTrue(app.staticTexts["Session-only transcript"].exists)
    }

    func testDashboardSearchOpensLegacyRecordingWithAudioAndScratchpad() {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-search-audio"]
        app.launch()
        app.buttons["dashboard.search"].tap()
        let field = app.textFields["Search notes, dictations, and meetings"]
        field.tap()
        field.typeText("keyword")
        app.buttons.containing(.staticText, identifier: "Field recording").firstMatch.tap()
        XCTAssertTrue(app.buttons["Delete Audio"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["scratchpad keyword"].exists)
        XCTAssertTrue(app.staticTexts["Original words"].exists)
    }

    func testDashboardSearchOpensMeetingFromTranscript() {
        let app = XCUIApplication()
        app.launchArguments = ["--muesli-ui-testing", "--muesli-ui-testing-live-meeting-transcript"]
        app.launch()
        let search = app.buttons["dashboard.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        let field = app.textFields["Search notes, dictations, and meetings"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("appeared")
        let match = app.buttons.containing(.staticText, identifier: "Live Transcript Meeting").firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 8))
        match.tap()
        XCTAssertTrue(app.scrollViews["meeting.detail"].waitForExistence(timeout: 8))
    }

    func testLiveMeetingDisplaysCompletedTranscriptChunksWithoutLeavingRecording() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-live-meeting-transcript",
        ]
        app.launch()

        XCTAssertTrue(app.buttons["tab.meetings"].waitForExistence(timeout: 8))
        app.buttons["tab.meetings"].tap()
        XCTAssertTrue(app.staticTexts["Live meeting"].waitForExistence(timeout: 5))
        app.buttons["Return to Meeting"].tap()

        XCTAssertTrue(app.staticTexts["Live Transcript"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["This transcript appeared while the meeting was still recording."].exists)
        XCTAssertTrue(app.buttons["meetingDetail.stopButton"].exists)
    }

    func testLongVoiceNoteActiveStateAndDiscardConfirmation() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-long-voice-note",
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts["Long Voice Note"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.textViews["longVoiceNote.scratchpad"].exists)
        XCTAssertTrue(app.buttons["longVoiceNote.stopButton"].exists)
        XCTAssertTrue(app.staticTexts["Audio saved locally"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Long voice note active state"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        app.buttons["Discard voice note"].tap()
        XCTAssertTrue(app.buttons["Discard Voice Note"].waitForExistence(timeout: 3))
    }

    func testEmptyNotepadIsAnEditorWithAReusableMicrophone() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-empty-notepad",
        ]
        app.launch()

        XCTAssertTrue(app.textViews["notepad.editor"].waitForExistence(timeout: 8))
        let microphone = app.buttons["notepad.microphoneButton"]
        XCTAssertTrue(microphone.exists)
        XCTAssertEqual(microphone.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 1)
        XCTAssertTrue(app.staticTexts["Tap the mic to start taking a note with Muesli"].exists)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Notepad idle microphone centered"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testCompletedLongVoiceNoteHidesProgressChecklist() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--muesli-ui-testing",
            "--muesli-ui-testing-completed-long-voice-note",
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts["Long Voice Note"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Completed long voice note transcript."].exists)
        XCTAssertFalse(app.staticTexts["Voice note ready"].exists)
        XCTAssertFalse(app.staticTexts["Audio saved"].exists)
        XCTAssertFalse(app.staticTexts["Transcribing"].exists)
    }
}
