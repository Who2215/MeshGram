import MeshGramCore
import XCTest

final class FriendshipUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    private func requireInvalidName(_ message: String, in app: XCUIApplication) {
        let error = app.staticTexts["invite.nameError"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, message)
        let issue = app.buttons["invite.issue"]
        XCTAssertTrue(issue.exists)
        XCTAssertFalse(issue.isEnabled)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(app.buttons["invite.copy"].exists)
    }

    @MainActor
    private func cycleForeground(_ app: XCUIApplication) {
        XCTAssertEqual(app.state, .runningForeground)
        XCUIDevice.shared.press(.home)
        // Suspension can follow Home before the first sample. Never activate a terminated app.
        let background = NSPredicate { object, _ in
            guard let application = object as? XCUIApplication else { return false }
            let state = application.state
            return state == .runningBackground || state == .runningBackgroundSuspended
        }
        let transition = XCTNSPredicateExpectation(predicate: background, object: app)
        guard XCTWaiter.wait(for: [transition], timeout: 10) == .completed, background.evaluate(with: app) else {
            XCTFail("После нажатия «Домой» приложение не осталось в фоне. Состояние: \(app.state.rawValue)")
            return
        }
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }

    @MainActor
    private func returnFromHome(_ app: XCUIApplication, closing button: String = "invite.close") {
        cycleForeground(app)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                              object: app.buttons[button])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["invite.copy"].exists)
        XCTAssertFalse(app.buttons["invite.issue"].exists)
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            if towardTop { app.swipeDown() } else { app.swipeUp() }
        }
        XCTAssertTrue(element.exists && element.isHittable)
    }
    @MainActor
    private func requireStatus(_ fragment: String, in app: XCUIApplication) {
        let status = app.staticTexts["friendship.status"]
        reveal(status, in: app)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", fragment), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
    }
    @MainActor
    private func launchRussianApp(testPeer: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        if testPeer { app.launchArguments.append("-MeshGramTestPeer") }
        app.launch()
        return app
    }

    @MainActor
    private func createList(in app: XCUIApplication) {
        let setup = app.buttons["friendship.setup"]
        reveal(setup, in: app)
        setup.tap()
        let alert = app.alerts["Создать защищённый список друзей?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Создать список"].tap()
        requireStatus("создан и проверен", in: app)
        XCTAssertFalse(setup.exists)
        XCTAssertTrue(app.staticTexts["Список друзей пока пуст"].exists)
    }

    @MainActor
    func testRussianSetupCancelAndPersistenceOnFreshSimulator() throws {
        let app = launchRussianApp()
        let launchScreen = XCTAttachment(screenshot: app.screenshot())
        launchScreen.name = "friendship-launch"
        launchScreen.lifetime = .keepAlways
        add(launchScreen)
        let node = app.staticTexts["identity.nodeId"], fingerprint = app.staticTexts["identity.fingerprint"]
        reveal(node, in: app)
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        let expectedNode = node.label, expectedFingerprint = fingerprint.label
        XCTAssertFalse(expectedNode.isEmpty); XCTAssertEqual(expectedFingerprint.count, 64)
        let setup = app.buttons["friendship.setup"]
        reveal(setup, in: app)
        setup.tap()
        let alert = app.alerts["Создать защищённый список друзей?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Отмена"].tap()
        app.terminate(); app.launch()
        reveal(node, in: app)
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        XCTAssertEqual(node.label, expectedNode); XCTAssertEqual(fingerprint.label, expectedFingerprint)
        createList(in: app)
        let stop = app.buttons["Остановить поиск"]
        reveal(stop, in: app, towardTop: true)
        stop.tap()
        requireStatus("создан и проверен", in: app)
        XCTAssertFalse(setup.exists)
        app.terminate(); app.launch()
        reveal(node, in: app)
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        XCTAssertEqual(node.label, expectedNode); XCTAssertEqual(fingerprint.label, expectedFingerprint)
        requireStatus("список прочитан", in: app)
        XCTAssertFalse(setup.exists)
        XCTAssertTrue(app.staticTexts["Список друзей пока пуст"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "friendship-ready"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testRussianInvitationPreviewOnFreshSimulator() throws {
        let app = launchRussianApp()
        let node = app.staticTexts["identity.nodeId"], fingerprint = app.staticTexts["identity.fingerprint"]
        reveal(node, in: app)
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        let expectedNode = node.label, expectedFingerprint = fingerprint.label
        XCTAssertFalse(expectedNode.isEmpty); XCTAssertEqual(expectedFingerprint.count, 64)
        createList(in: app)

        let preview = app.buttons["friendship.preview"]
        reveal(preview, in: app)
        preview.tap()
        let field = app.secureTextFields["preview.code"], verify = app.buttons["preview.verify"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["fixture.connect"].exists)
        XCTAssertFalse(app.buttons["fixture.disconnect"].exists)
        XCTAssertTrue(verify.exists)
        XCTAssertFalse(verify.isEnabled)
        field.tap()
        field.typeText("12345")
        XCTAssertTrue(verify.isEnabled)
        verify.tap()
        let error = app.staticTexts["preview.error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Код не прошёл проверку. Уточните код и срок действия у отправителя.")
        XCTAssertFalse(field.exists)
        XCTAssertFalse(verify.exists)
        XCTAssertFalse(app.staticTexts["preview.fingerprint"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let rejected = XCTAttachment(screenshot: app.screenshot())
        rejected.name = "friendship-preview-rejected"
        rejected.lifetime = .keepAlways
        add(rejected)
        app.buttons["preview.retry"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(verify.exists)
        XCTAssertFalse(verify.isEnabled)
        XCTAssertFalse(error.exists)

        // A separate in-memory sender; exercise the real secure field, not a launch override.
        let sender = LocalIdentity()
        let code = try FriendInviteCodec.make(identity: sender, token: UUID().uuidString,
            alias: "Гость", createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        let expected = try FriendInvitePreview(code, localNodeId: expectedNode,
            localFingerprint: expectedFingerprint, pins: ContactBook(),
            now: Int64(Date().timeIntervalSince1970 * 1000))
        XCTAssertEqual(expected.fingerprint, sender.publicFingerprint)
        XCTAssertFalse(expected.matchesSavedKeys)
        field.tap()
        // The simulator can finish dispatching keys before the secure field reflects them.
        var remaining = code[...]
        while !remaining.isEmpty {
            let batch = remaining.prefix(320)
            field.typeText(String(batch))
            remaining = remaining.dropFirst(batch.count)
        }
        let complete = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value MATCHES %@", "•{\(code.count)}"), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 20), .completed,
                       "Защищённое поле не завершило ввод приглашения")
        XCTAssertTrue(verify.isEnabled)
        verify.tap()
        let shown = app.staticTexts["preview.fingerprint"]
        let accepted = shown.waitForExistence(timeout: 10)
        if !field.exists {
            let result = XCTAttachment(screenshot: app.screenshot())
            result.name = "friendship-preview-result"
            result.lifetime = .keepAlways
            add(result)
        }
        XCTAssertFalse(error.exists, "Подписанный тестовый код отклонён")
        XCTAssertTrue(accepted)
        XCTAssertEqual(shown.label, sender.publicFingerprint)
        XCTAssertTrue(app.staticTexts["Гость"].exists)
        XCTAssertTrue(app.staticTexts["Ключи не подтверждены. Сверьте отпечаток с отправителем лично."].exists)
        XCTAssertTrue(app.staticTexts["preview.nearbyRequired"].exists)
        XCTAssertFalse(app.buttons["preview.compareKeys"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(field.exists)
        returnFromHome(app, closing: "preview.close")
        XCTAssertFalse(shown.exists)
        reveal(preview, in: app)
        preview.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertFalse(shown.exists)
        XCTAssertTrue(verify.exists)
        XCTAssertFalse(verify.isEnabled)
        app.buttons["preview.close"].tap()
        let reload = app.buttons["friendship.reload"]
        reveal(reload, in: app, towardTop: true)
        reload.tap()
        requireStatus("список прочитан", in: app)
        XCTAssertTrue(app.staticTexts["Список друзей пока пуст"].exists)
        app.terminate()
        tryInitiatorExchange()
    }

    @MainActor
    private func tryInitiatorExchange() {
        let app = launchRussianApp(testPeer: true)
        requireStatus("список прочитан", in: app)
        let fingerprint = confirmSimulatedSender(in: app)
        let retry = app.buttons["preview.retry"]
        reveal(retry, in: app)
        retry.tap()
        let prepare = app.buttons["fixture.pinned"]
        XCTAssertTrue(prepare.waitForExistence(timeout: 10))
        prepare.tap()
        app.buttons["preview.request"].tap()
        let alert = app.alerts["Сохранить заявку на этом iPhone?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fingerprint)).firstMatch.exists)
        alert.buttons["Сохранить"].tap()

        let pending = app.staticTexts.matching(NSPredicate(format: "label == %@", "Заявка не отправлена")).firstMatch
        let receive = app.buttons.matching(NSPredicate(format: "label == %@", "Получить тестовый ответ")).firstMatch
        let friends = app.staticTexts.matching(NSPredicate(format: "label == %@", "Друг"))
        reveal(pending, in: app, towardTop: true)
        XCTAssertFalse(receive.exists)
        simulateTransfer(in: app, reply: false, capture: false)
        XCTAssertTrue(pending.exists)
        XCTAssertEqual(friends.count, 0)
        reveal(receive, in: app)
        receive.tap()
        XCTAssertTrue(friends.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(pending.exists)
        XCTAssertFalse(receive.exists)
        XCTAssertFalse(simulatedSendButton(in: app).exists)
        app.terminate()

        let restored = launchRussianApp()
        requireStatus("список прочитан", in: restored)
        let saved = restored.staticTexts.matching(NSPredicate(format: "label == %@", "Друг"))
        reveal(saved.firstMatch, in: restored)
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(connectionButton(in: restored).exists)
        XCTAssertFalse(restored.buttons.matching(NSPredicate(format: "label == %@", "Получить тестовый ответ")).firstMatch.exists)
    }

    @MainActor
    func testRussianKeyComparisonOnFreshSimulator() throws {
        let app = launchRussianApp(testPeer: true)
        createList(in: app)
        let preview = app.buttons["friendship.preview"]
        reveal(preview, in: app)
        preview.tap()
        let verify = app.buttons["preview.verify"], compare = app.buttons["preview.compareKeys"]
        let shown = app.staticTexts["preview.fingerprint"], retry = app.buttons["preview.retry"]
        let alert = app.alerts["Сравните данные на двух телефонах"]
        let save = alert.buttons["Данные совпадают, сохранить ключи"]
        let saved = app.staticTexts["Ключи сохранены на этом iPhone."]
        let disconnected = app.staticTexts["preview.error"]

        @MainActor
        func openComparison(disconnect: Bool = false) -> String {
            let prepare = app.buttons[disconnect ? "fixture.disconnect" : "fixture.connect"]
            XCTAssertTrue(prepare.waitForExistence(timeout: 10))
            XCTAssertFalse(alert.exists)
            XCTAssertFalse(shown.exists)
            XCTAssertFalse(verify.isEnabled)
            prepare.tap()
            XCTAssertTrue(verify.isEnabled)
            verify.tap()
            XCTAssertTrue(shown.waitForExistence(timeout: 10))
            let fingerprint = shown.label
            XCTAssertEqual(fingerprint.count, 64)
            XCTAssertFalse(saved.exists)
            XCTAssertTrue(compare.waitForExistence(timeout: 5))
            compare.tap()
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertTrue(save.exists)
            let expected = NSPredicate(format: "label CONTAINS %@", fingerprint)
            XCTAssertTrue(alert.staticTexts.matching(expected).firstMatch.exists)
            return fingerprint
        }

        _ = openComparison()
        returnFromHome(app, closing: "preview.close")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(shown.exists)
        XCTAssertFalse(saved.exists)
        reveal(app.staticTexts["Подтверждённых контактов пока нет"], in: app, towardTop: true)
        reveal(preview, in: app)
        preview.tap()

        // A reopened sheet needs a new observation, even with the same test keys.
        let fingerprint = openComparison()
        let dialog = XCTAttachment(screenshot: app.screenshot())
        dialog.name = "friendship-compare"
        dialog.lifetime = .keepAlways
        add(dialog)
        alert.buttons["Отмена"].tap()
        XCTAssertTrue(compare.waitForExistence(timeout: 5))
        XCTAssertFalse(alert.exists)
        XCTAssertFalse(saved.exists)
        retry.tap()

        let interrupted = openComparison(disconnect: true)
        XCTAssertEqual(interrupted, fingerprint)
        XCTAssertTrue(disconnected.waitForExistence(timeout: 20))
        XCTAssertEqual(disconnected.label, "Данные устройства изменились или связь прервалась. Повторите сверку.")
        XCTAssertFalse(alert.exists)
        XCTAssertFalse(shown.exists)
        XCTAssertFalse(saved.exists)
        retry.tap()

        let confirmed = openComparison()
        XCTAssertEqual(confirmed, fingerprint)
        save.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertFalse(compare.exists)

        app.terminate(); app.launch()
        let persisted = app.staticTexts.matching(NSPredicate(format: "label == %@", fingerprint)).firstMatch
        reveal(persisted, in: app)
        XCTAssertEqual(persisted.label, fingerprint)
        let restored = XCTAttachment(screenshot: app.screenshot())
        restored.name = "friendship-keys-restored"
        restored.lifetime = .keepAlways
        add(restored)
        requireStatus("список прочитан", in: app)
        XCTAssertTrue(app.staticTexts["Список друзей пока пуст"].exists)
    }

    @MainActor
    private func confirmSimulatedSender(in app: XCUIApplication) -> String {
        let preview = app.buttons["friendship.preview"]
        reveal(preview, in: app)
        preview.tap()
        let connect = app.buttons["fixture.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["preview.request"].exists)
        connect.tap()
        app.buttons["preview.verify"].tap()
        let shown = app.staticTexts["preview.fingerprint"]
        XCTAssertTrue(shown.waitForExistence(timeout: 10))
        let fingerprint = shown.label
        XCTAssertEqual(fingerprint.count, 64)
        app.buttons["preview.compareKeys"].tap()
        let comparison = app.alerts["Сравните данные на двух телефонах"]
        XCTAssertTrue(comparison.waitForExistence(timeout: 5))
        comparison.buttons["Данные совпадают, сохранить ключи"].tap()
        XCTAssertTrue(app.staticTexts["Ключи сохранены на этом iPhone."].waitForExistence(timeout: 10))
        return fingerprint
    }

    @MainActor
    private func connectionButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", "Проверить соединение")).firstMatch
    }

    @MainActor
    private func simulatedSendButton(in app: XCUIApplication, reply: Bool = false) -> XCUIElement {
        let label = reply ? "Отправить ответ в симуляторе" : "Отправить в симуляторе"
        return app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    @MainActor
    private func simulateTransfer(in app: XCUIApplication, reply: Bool, capture: Bool = true) {
        let button = simulatedSendButton(in: app, reply: reply)
        reveal(button, in: app)
        button.tap()
        let result = app.alerts["Проверка соединения"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        let expected = reply
            ? "Симулятор расшифровал ответ и сверил его с заявкой. На другие устройства ответ не отправлялся."
            : "Симулятор собрал и расшифровал заявку. На другие устройства она не отправлялась."
        XCTAssertTrue(result.staticTexts.matching(NSPredicate(format: "label == %@", expected)).firstMatch.exists)
        if capture {
            let picture = XCTAttachment(screenshot: app.screenshot())
            picture.name = reply ? "friendship-simulated-reply" : "friendship-simulated-request"
            picture.lifetime = .keepAlways
            add(picture)
        }
        result.buttons["Понятно"].tap()
        XCTAssertFalse(result.exists)
    }

    @MainActor
    private func checkConnection(in app: XCUIApplication, expected: String) {
        let button = connectionButton(in: app)
        reveal(button, in: app)
        button.tap()
        let result = app.alerts["Проверка соединения"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.staticTexts.matching(NSPredicate(format: "label == %@", expected)).firstMatch.exists)
        XCTAssertEqual(result.buttons.count, 1)
        result.buttons["Понятно"].tap()
        XCTAssertFalse(result.exists)
    }

    @MainActor
    func testRussianIncomingRequestOnFreshSimulator() throws {
        let app = launchRussianApp(testPeer: true)
        createList(in: app)
        let fingerprint = confirmSimulatedSender(in: app)
        app.buttons["preview.close"].tap()
        let invite = app.buttons["friendship.invite"], issue = app.buttons["invite.issue"]
        let deliver = app.buttons["fixture.incoming"]
        XCTAssertFalse(deliver.exists)
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(issue.waitForExistence(timeout: 10))
        issue.tap()
        let create = app.alerts["Создать приглашение?"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.buttons["Создать"].tap()
        XCTAssertTrue(app.buttons["invite.copy"].waitForExistence(timeout: 10))
        app.buttons["invite.close"].tap()
        reveal(deliver, in: app, towardTop: true)
        deliver.tap()

        let incoming = app.staticTexts.matching(NSPredicate(format: "label == %@", "Входящая заявка")).firstMatch
        let friend = app.staticTexts.matching(NSPredicate(format: "label == %@", "Друг"))
        let accept = app.buttons.matching(NSPredicate(format: "label == %@", "Принять заявку на этом iPhone")).firstMatch
        let alert = app.alerts["Принять заявку на этом iPhone?"]
        XCTAssertTrue(incoming.waitForExistence(timeout: 10))
        let sendReply = simulatedSendButton(in: app, reply: true)
        XCTAssertFalse(sendReply.exists)
        XCTAssertFalse(deliver.exists)
        XCTAssertFalse(connectionButton(in: app).exists)
        XCTAssertFalse(simulatedSendButton(in: app).exists)
        @MainActor
        func openDecision() {
            XCTAssertTrue(incoming.exists)
            XCTAssertFalse(friend.firstMatch.exists)
            reveal(accept, in: app)
            accept.tap()
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            let expected = NSPredicate(format: "label CONTAINS %@", fingerprint)
            XCTAssertTrue(alert.staticTexts.matching(expected).firstMatch.exists)
            XCTAssertTrue(alert.buttons["Принять локально"].exists)
        }

        openDecision()
        alert.buttons["Отмена"].tap()
        XCTAssertFalse(alert.exists)
        openDecision()
        cycleForeground(app)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: alert)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        openDecision()
        let dialog = XCTAttachment(screenshot: app.screenshot())
        dialog.name = "friendship-incoming-confirmation"
        dialog.lifetime = .keepAlways
        add(dialog)
        alert.buttons["Принять локально"].tap()
        XCTAssertTrue(friend.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(incoming.exists)
        XCTAssertFalse(accept.exists)
        XCTAssertTrue(app.staticTexts["friendship.status"].label.contains("Ответ собеседнику не отправлен"))
        XCTAssertTrue(sendReply.waitForExistence(timeout: 5))
        checkConnection(in: app, expected: "На момент проверки соединение было готово. Ответ не отправлен.")
        XCTAssertFalse(simulatedSendButton(in: app).exists)
        XCTAssertTrue(sendReply.exists)
        simulateTransfer(in: app, reply: true)
        XCTAssertFalse(sendReply.exists)
        XCTAssertEqual(friend.count, 1)

        app.terminate(); app.launch()
        requireStatus("список прочитан", in: app)
        reveal(friend.firstMatch, in: app)
        XCTAssertEqual(friend.count, 1)
        XCTAssertFalse(incoming.exists)
        XCTAssertFalse(accept.exists)
        XCTAssertTrue(connectionButton(in: app).exists)
        XCTAssertFalse(sendReply.exists)
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(issue.waitForExistence(timeout: 10))
        XCTAssertEqual(issue.label, "Создать приглашение")
        XCTAssertFalse(app.buttons["invite.revoke"].exists)
    }

    @MainActor
    func testRussianLocalRequestOnFreshSimulator() throws {
        let app = launchRussianApp(testPeer: true)
        createList(in: app)
        let fingerprint = confirmSimulatedSender(in: app)
        let preview = app.buttons["friendship.preview"], prepare = app.buttons["fixture.pinned"]
        let verify = app.buttons["preview.verify"], request = app.buttons["preview.request"]
        let shown = app.staticTexts["preview.fingerprint"]
        let retry = app.buttons["preview.retry"]
        reveal(retry, in: app)
        retry.tap()

        let alert = app.alerts["Сохранить заявку на этом iPhone?"]
        let save = alert.buttons["Сохранить"]
        @MainActor
        func openRequest() {
            XCTAssertTrue(prepare.waitForExistence(timeout: 10))
            XCTAssertFalse(request.isEnabled)
            XCTAssertFalse(verify.isEnabled)
            prepare.tap()
            XCTAssertTrue(request.isEnabled)
            request.tap()
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertTrue(save.exists)
            let expected = NSPredicate(format: "label CONTAINS %@", fingerprint)
            XCTAssertTrue(alert.staticTexts.matching(expected).firstMatch.exists)
        }

        openRequest()
        alert.buttons["Отмена"].tap()
        XCTAssertFalse(alert.exists)
        openRequest()
        returnFromHome(app, closing: "preview.close")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        reveal(app.staticTexts["Список друзей пока пуст"], in: app, towardTop: true)
        reveal(preview, in: app)
        preview.tap()
        openRequest()
        let dialog = XCTAttachment(screenshot: app.screenshot())
        dialog.name = "friendship-request"
        dialog.lifetime = .keepAlways
        add(dialog)
        save.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                              object: app.buttons["preview.close"])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 10), .completed)
        let pending = app.staticTexts.matching(NSPredicate(format: "label == %@", "Заявка не отправлена"))
        reveal(pending.firstMatch, in: app, towardTop: true)
        XCTAssertFalse(app.buttons["friendship.accept"].exists)
        checkConnection(in: app, expected: "На момент проверки соединение было готово. Заявка не отправлена.")
        XCTAssertEqual(pending.count, 1)
        XCTAssertFalse(simulatedSendButton(in: app, reply: true).exists)
        simulateTransfer(in: app, reply: false)
        XCTAssertEqual(pending.count, 1)
        XCTAssertFalse(app.buttons["friendship.accept"].exists)

        reveal(preview, in: app)
        preview.tap()
        XCTAssertTrue(prepare.waitForExistence(timeout: 10))
        prepare.tap()
        request.tap()
        let duplicate = app.staticTexts["preview.error"]
        XCTAssertTrue(duplicate.waitForExistence(timeout: 5))
        XCTAssertTrue(duplicate.label.contains("заявка уже существует"))
        XCTAssertFalse(alert.exists)
        app.buttons["preview.close"].tap()

        let cancelRequest = app.buttons.matching(NSPredicate(format: "label == %@", "Отменить заявку")).firstMatch
        let cancellation = app.alerts["Отменить неотправленную заявку?"]
        @MainActor
        func openCancellation() {
            reveal(cancelRequest, in: app, towardTop: true)
            cancelRequest.tap()
            XCTAssertTrue(cancellation.waitForExistence(timeout: 5))
            let expected = NSPredicate(format: "label CONTAINS %@", fingerprint)
            XCTAssertTrue(cancellation.staticTexts.matching(expected).firstMatch.exists)
        }

        openCancellation()
        cancellation.buttons["Оставить заявку"].tap()
        XCTAssertFalse(cancellation.exists)
        XCTAssertTrue(pending.firstMatch.exists)
        openCancellation()
        cycleForeground(app)
        let abandoned = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: cancellation)
        XCTAssertEqual(XCTWaiter.wait(for: [abandoned], timeout: 5), .completed)
        XCTAssertTrue(pending.firstMatch.exists)
        openCancellation()
        cancellation.buttons["Отменить заявку"].tap()
        let empty = app.staticTexts["Список друзей пока пуст"]
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        XCTAssertFalse(pending.firstMatch.exists)
        let reload = app.buttons["friendship.reload"]
        reveal(reload, in: app)
        reload.tap()
        reveal(empty, in: app, towardTop: true)
        XCTAssertFalse(cancelRequest.exists)
        XCTAssertFalse(simulatedSendButton(in: app).exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", "Получить тестовый ответ")).firstMatch.exists)
        reveal(preview, in: app)
        preview.tap()
        openRequest()
        save.tap()
        XCTAssertTrue(pending.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", "Получить тестовый ответ")).firstMatch.exists)

        app.terminate(); app.launch()
        requireStatus("список прочитан", in: app)
        reveal(pending.firstMatch, in: app)
        XCTAssertEqual(pending.count, 1)
        XCTAssertFalse(app.buttons["friendship.accept"].exists)
        checkConnection(in: app,
                        expected: "Не удалось подтвердить связь. Откройте приложение на обоих устройствах и нажмите «Найти устройства рядом». Ничего не отправлено.")
        XCTAssertFalse(simulatedSendButton(in: app).exists)
        XCTAssertEqual(pending.count, 1)

        let block = app.buttons.matching(NSPredicate(format: "label == %@", "Заблокировать на этом iPhone")).firstMatch
        let decision = app.alerts["Заблокировать на этом iPhone?"]
        let blocked = app.staticTexts.matching(NSPredicate(format: "label == %@", "Заблокирован")).firstMatch
        @MainActor
        func openBlock() {
            XCTAssertTrue(pending.firstMatch.exists)
            XCTAssertFalse(blocked.exists)
            reveal(block, in: app)
            block.tap()
            XCTAssertTrue(decision.waitForExistence(timeout: 5))
            let expected = NSPredicate(format: "label CONTAINS %@", fingerprint)
            XCTAssertTrue(decision.staticTexts.matching(expected).firstMatch.exists)
        }

        openBlock()
        decision.buttons["Отмена"].tap()
        XCTAssertFalse(decision.exists)
        openBlock()
        cycleForeground(app)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: decision)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        openBlock()
        decision.buttons["Заблокировать"].tap()
        XCTAssertTrue(blocked.waitForExistence(timeout: 10))
        XCTAssertFalse(pending.firstMatch.exists)
        XCTAssertFalse(connectionButton(in: app).exists)
        XCTAssertFalse(cancelRequest.exists)
        XCTAssertFalse(simulatedSendButton(in: app).exists)
        XCTAssertFalse(block.exists)

        app.terminate(); app.launch()
        requireStatus("список прочитан", in: app)
        reveal(blocked, in: app)
        XCTAssertFalse(pending.firstMatch.exists)
        XCTAssertFalse(block.exists)
        reveal(preview, in: app)
        preview.tap()
        XCTAssertTrue(prepare.waitForExistence(timeout: 10))
        prepare.tap()
        request.tap()
        XCTAssertTrue(duplicate.waitForExistence(timeout: 5))
        XCTAssertEqual(duplicate.label, "Этот контакт заблокирован на этом iPhone. Заявка не создана.")
        XCTAssertFalse(alert.exists)
        retry.tap()
        prepare.tap()
        verify.tap()
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        XCTAssertEqual(shown.label, fingerprint)
        XCTAssertTrue(app.staticTexts["Ключи совпадают с сохранёнными."].exists)
        app.buttons["preview.close"].tap()
        reveal(blocked, in: app, towardTop: true)
        XCTAssertFalse(pending.firstMatch.exists)
    }

    @MainActor
    func testRussianInvitationLifecycleOnFreshSimulator() throws {
        let app = launchRussianApp()
        createList(in: app)
        app.terminate(); app.launch()
        requireStatus("список прочитан", in: app)
        XCTAssertFalse(app.buttons["friendship.setup"].exists)
        XCTAssertTrue(app.staticTexts["Список друзей пока пуст"].exists)

        let invite = app.buttons["friendship.invite"]
        let issue = app.buttons["invite.issue"], copy = app.buttons["invite.copy"]
        let revoke = app.buttons["invite.revoke"]
        let create = app.alerts["Создать приглашение?"]
        let replace = app.alerts["Заменить приглашение?"]
        let cancel = app.alerts["Отозвать приглашение?"]
        reveal(invite, in: app)
        invite.tap()
        guard issue.waitForExistence(timeout: 10) else {
            let failed = XCTAttachment(screenshot: app.screenshot())
            failed.name = "friendship-form-unavailable"
            failed.lifetime = .keepAlways
            add(failed)
            XCTFail("Не появилась кнопка создания приглашения")
            return
        }
        XCTAssertEqual(issue.label, "Создать приглашение")
        let name = app.textFields["invite.name"]
        let clearName = app.buttons["invite.clearName"]
        XCTAssertEqual(clearName.label, "Очистить имя")
        clearName.tap()
        requireInvalidName("Введите имя для приглашения.", in: app)
        XCTAssertFalse(revoke.exists)
        let invalid = XCTAttachment(screenshot: app.screenshot())
        invalid.name = "friendship-name-required"
        invalid.lifetime = .keepAlways
        add(invalid)
        name.tap()
        name.typeText(String(repeating: "1", count: 32))
        XCTAssertTrue(issue.isEnabled)
        XCTAssertFalse(app.staticTexts["invite.nameError"].exists)
        name.typeText("2")
        requireInvalidName("Сократите имя до 32 знаков. Некоторые символы занимают несколько позиций.", in: app)
        XCTAssertFalse(revoke.exists)
        app.buttons["invite.close"].tap()
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(issue.waitForExistence(timeout: 5))
        XCTAssertTrue(issue.isEnabled)
        XCTAssertEqual(issue.label, "Создать приглашение")
        XCTAssertFalse(revoke.exists)
        issue.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.buttons["Отмена"].tap()
        XCTAssertFalse(copy.exists)
        XCTAssertFalse(revoke.exists)
        issue.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.buttons["Создать"].tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.label, "Скопировать код")
        XCTAssertEqual(issue.label, "Заменить приглашение")
        let invitation = XCTAttachment(screenshot: app.screenshot())
        invitation.name = "friendship-invite"
        invitation.lifetime = .keepAlways
        add(invitation)
        issue.tap()
        XCTAssertTrue(replace.waitForExistence(timeout: 5))
        replace.buttons["Отмена"].tap()
        XCTAssertTrue(copy.exists)
        app.buttons["invite.close"].tap()
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        XCTAssertFalse(copy.exists)
        name.tap()
        name.typeText("|")
        requireInvalidName("Уберите символ | из имени.", in: app)
        XCTAssertEqual(issue.label, "Заменить приглашение")
        XCTAssertTrue(revoke.exists)
        app.buttons["invite.close"].tap()
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        XCTAssertTrue(issue.isEnabled)
        XCTAssertFalse(copy.exists)
        issue.tap()
        XCTAssertTrue(replace.waitForExistence(timeout: 5))
        replace.buttons["Заменить"].tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        XCTAssertEqual(app.staticTexts["invite.notice"].label, "Код скопирован. Ничего не отправлено.")
        revoke.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.buttons["Отмена"].tap()
        XCTAssertTrue(copy.exists)
        returnFromHome(app)
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        XCTAssertFalse(copy.exists)

        // Leaving an unanswered alert must not revoke the stored invitation.
        revoke.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"),
                                              object: cancel.buttons["Отмена"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        returnFromHome(app)
        XCTAssertFalse(cancel.exists)
        let reload = app.buttons["friendship.reload"]
        reveal(reload, in: app)
        reload.tap()
        requireStatus("список прочитан", in: app)
        reveal(invite, in: app)
        invite.tap()
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        XCTAssertEqual(issue.label, "Заменить приглашение")
        XCTAssertFalse(copy.exists)
        XCTAssertFalse(cancel.exists)
        revoke.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.buttons["Отозвать"].tap()
        XCTAssertEqual(issue.label, "Создать приглашение")
        XCTAssertFalse(copy.exists)
        XCTAssertFalse(revoke.exists)
        XCTAssertEqual(app.staticTexts["invite.notice"].label, "Приглашение отозвано.")
    }
}
