import Combine
import Foundation
import MeshGramCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct InvitationVersion: Equatable {
    let token: String
    let expiry: Int64

    init(_ state: FriendState) {
        token = state.inviteToken
        expiry = state.inviteExpiresAtMs
    }
    var expires: Date { Date(timeIntervalSince1970: Double(expiry) / 1000) }
    func isActive(at date: Date) -> Bool { !token.isEmpty && date < expires }
}

@MainActor
fileprivate protocol PreviewPeer {
    var publicIdentity: NearbyScanner.PublicIdentity? { get }
    var contactsAvailable: Bool { get }
    func confirmationCandidate(matching preview: FriendInvitePreview) -> ContactConfirmationGate.Candidate?
    func confirmContact(_ candidate: ContactConfirmationGate.Candidate, matching preview: FriendInvitePreview?) -> Bool
}

extension NearbyScanner: PreviewPeer {}

private enum InviteRequestError: Error { case blocked }

@MainActor
final class FriendshipModel: ObservableObject {
    enum Phase: Equatable { case reading, needsInitialization, ready, unavailable }
    @Published private(set) var phase: Phase = .reading
    @Published private(set) var state: FriendState?
    @Published private(set) var status = "Читаем защищённый список друзей…"
    private let identity: NearbyScanner.PublicIdentity
    private let identityIsCurrent: @MainActor () -> Bool
    private var repository: FriendStateRepository?
    private var parent: URL?
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
    @Published private var simulatedIncomingID: String?
    @Published private var simulatedOutgoingID: String?
#endif

    init(identity: NearbyScanner.PublicIdentity, identityIsCurrent: @escaping @MainActor () -> Bool) {
        self.identity = identity; self.identityIsCurrent = identityIsCurrent
        reload()
    }
    func isBound(to identity: NearbyScanner.PublicIdentity) -> Bool { self.identity == identity }
    func invalidateIfStale() { if !identityIsCurrent() { invalidate() } }
    private func invalidate() {
        repository = nil; parent = nil; state = nil; phase = .unavailable
        status = "Идентичность недоступна или изменилась. Прежние данные не изменяются."
    }
    func reload() {
        guard identityIsCurrent() else { invalidate(); return }
        phase = .reading; state = nil
        do {
            if repository == nil {
                guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                    throw FriendStoreError.invalidStorage
                }
                let keys = try KeychainFriendStateKey(localNodeId: identity.nodeId, ownFingerprint: identity.fingerprint)
                let blobs = try FileFriendStateBlob(directory: support.appendingPathComponent("friendstate-v1", isDirectory: true))
                repository = FriendStateRepository(keys: keys, blobs: blobs, localNodeId: identity.nodeId, ownFingerprint: identity.fingerprint)
                parent = support
            }
            guard let repository else { throw FriendStoreError.invalidStorage }
            let restored = try repository.load()
            guard identityIsCurrent() else { invalidate(); return }
            state = restored; phase = .ready
            status = "Защищённый список прочитан. Отправка заявок ещё не подключена."
        } catch FriendStoreError.notInitialized {
            phase = .needsInitialization
            status = "Защищённый список ещё не создан. Начальная настройка выполняется только с вашего согласия."
        } catch {
            phase = .unavailable
            status = "Защищённый список недоступен или не прошёл проверку. Данные не очищены; создание нового списка запрещено."
        }
    }
    func prepareFriendship(_ action: FriendPacket.Action, expected: FriendRecord,
                           candidate: ContactConfirmationGate.Candidate, ownAlias: String, ownAvatarData: String,
                           activeGate: () -> ContactConfirmationGate?) throws -> PreparedFriendshipPacket {
        let owner = try verifiedOwner()
        guard let repository, state?.records.contains(expected) == true else { throw FriendStoreError.conflict }
        do {
            return try repository.prepareFriendship(action, expected: expected, identity: owner, candidate: candidate,
                contacts: ContactKeychainStore(), ownAlias: ownAlias, ownAvatarData: ownAvatarData,
                now: { Int64(Date().timeIntervalSince1970 * 1000) }, activeGate: activeGate)
        } catch {
            if repository.state == nil {
                state = nil; phase = .unavailable
                status = "Список друзей недоступен. Повторите чтение вручную. Ничего не отправлено."
            }
            throw error
        }
    }
    func receiveFriendship(_ packet: SecureMessagePacket, ownIdentity: LocalIdentity, pins: ContactBook) {
        guard identityIsCurrent() else { invalidate(); return }
        guard phase == .ready, let repository else { return }
        do {
            let result = try repository.receiveFriendship(packet, identity: ownIdentity, pins: pins, nearby: false,
                                                         now: Int64(Date().timeIntervalSince1970 * 1000))
            guard identityIsCurrent() else { invalidate(); return }
            switch result.outcome {
            case .changed:
                state = result.state
                status = "Входящие данные дружбы проверены и сохранены. Ответ не отправлялся."
            case .ignored:
                status = "Повторный пакет не изменил список. Ответ не отправлялся."
            case .rejected:
                status = "Входящий пакет не соответствует правилам дружбы. Список не изменён."
            }
        } catch {
            if repository.state == nil {
                state = nil; phase = .unavailable
                status = "Защищённый список недоступен. Данные не сброшены; повторите чтение вручную."
            } else {
                status = "Входящий пакет не применён. Прежний список сохранён."
            }
        }
    }
    enum OwnerAction { case accept, block, cancelRequest }

    func applyOwnerAction(to snapshot: FriendRecord, action: OwnerAction) {
        guard identityIsCurrent() else { invalidate(); return }
        guard phase == .ready, let repository,
              state?.records.first(where: { $0.nodeId == snapshot.nodeId }) == snapshot,
              repository.state?.records.first(where: { $0.nodeId == snapshot.nodeId }) == snapshot,
              !snapshot.blocked else {
            status = "Запись изменилась или список недоступен. Откройте подтверждение ещё раз."
            return
        }
        do {
            let owner = try verifiedOwner()
            let result: FriendState.Transition
            let success: String
            switch action {
            case .accept:
                guard snapshot.incomingId != nil, !snapshot.accepted else {
                    status = "Входящая заявка уже недоступна. Список не изменён."; return
                }
                result = try repository.accept(snapshot, identity: owner, contacts: ContactKeychainStore(),
                                               ownerConfirmed: true, now: Int64(Date().timeIntervalSince1970 * 1000))
                success = "Согласие сохранено только на этом iPhone. Ответ собеседнику не отправлен."
            case .block:
                result = try repository.block(snapshot, identity: owner, ownerConfirmed: true)
                success = "Блокировка сохранена на этом iPhone. Сообщение собеседнику не отправлялось."
            case .cancelRequest:
                result = try repository.cancelLocalRequest(snapshot, identity: owner, ownerConfirmed: true)
                success = "Заявка отменена. Контакт не заблокирован, ключи сохранены."
            }
            guard identityIsCurrent() else { invalidate(); return }
            switch result.outcome {
            case .changed:
                state = result.state
                status = success
            case .ignored:
                status = "Действие не изменило список. Ничего не отправлялось."
            case .rejected:
                state = result.state
                status = "Действие отклонено: заявка изменилась или устарела. Ничего не отправлялось."
            }
        } catch MeshProtocolError.untrustedPeer {
            status = "Подтверждённые ключи не совпали. Согласие не сохранено."
        } catch {
            guard phase == .ready else { return }
            if repository.state == nil {
                state = nil; phase = .unavailable
                status = "Не удалось проверить результат действия. Повторите чтение списка."
            } else {
                status = "Действие не подтверждено. Прежние данные не сбрасываются."
            }
        }
    }

    private func verifiedOwner() throws -> LocalIdentity {
        guard identityIsCurrent(), let owner = try IdentityStore.loadExisting(),
              owner.nodeId == identity.nodeId, owner.publicFingerprint == identity.fingerprint else {
            invalidate()
            throw ConsentError.unauthorized
        }
        guard phase == .ready, let state, repository?.state == state else { throw FriendStoreError.conflict }
        return owner
    }

    private func verifyInvitation(_ expected: InvitationVersion) throws -> LocalIdentity {
        let owner = try verifiedOwner()
        guard let state, InvitationVersion(state) == expected else { throw FriendStoreError.conflict }
        return owner
    }

    fileprivate func verifyCurrentState(_ expected: InvitationVersion) throws {
        _ = try verifyInvitation(expected)
        // A second writer may have changed an invitation or blocked a contact.
        do {
            guard let repository, try repository.load() == state, identityIsCurrent() else {
                throw FriendStoreError.conflict
            }
        } catch {
            state = nil; phase = .unavailable
            status = "Не удалось подтвердить актуальность приглашения. Повторите чтение списка."
            throw error
        }
    }

    fileprivate func previewInvitation(_ code: String) throws -> FriendInvitePreview {
        guard let state else { throw FriendStoreError.notLoaded }
        let owner = try verifyInvitation(InvitationVersion(state))
        let pins = try ContactPins.load(from: ContactKeychainStore())
        return try FriendInvitePreview(code, localNodeId: owner.nodeId, localFingerprint: owner.publicFingerprint,
                                       pins: pins, now: Int64(Date().timeIntervalSince1970 * 1000))
    }

    fileprivate func canRequest(_ preview: FriendInvitePreview) -> Bool {
        guard phase == .ready, identityIsCurrent(), let state, repository?.state == state,
              preview.matchesSavedKeys else { return false }
        return !state.records.contains { $0.nodeId == preview.nodeId }
    }

    fileprivate func requestPrompt(_ code: String) throws -> FriendInviteRequestPrompt {
        guard let state else { throw FriendStoreError.notLoaded }
        let owner = try verifyInvitation(InvitationVersion(state))
        let pins = try ContactPins.load(from: ContactKeychainStore())
        let prompt = try FriendInviteRequestPrompt(code, identity: owner, pins: pins,
                                                   now: Int64(Date().timeIntervalSince1970 * 1000))
        guard canRequest(prompt.preview) else {
            prompt.cancel()
            if state.records.contains(where: { $0.nodeId == prompt.preview.nodeId && $0.blocked }) {
                throw InviteRequestError.blocked
            }
            throw FriendStoreError.conflict
        }
        return prompt
    }

    fileprivate func confirmRequest(_ prompt: FriendInviteRequestPrompt, code: String) throws {
        guard canRequest(prompt.preview), let state, let repository else { throw FriendStoreError.conflict }
        let owner = try verifyInvitation(InvitationVersion(state))
        do {
            let result = try repository.requestFromInvite(code, prompt: prompt, ownerConfirmed: true,
                identity: owner, contacts: ContactKeychainStore(), now: Int64(Date().timeIntervalSince1970 * 1000))
            guard identityIsCurrent() else { invalidate(); throw ConsentError.unauthorized }
            guard result.outcome == .changed else { throw FriendStoreError.conflict }
            self.state = result.state
            status = "Заявка сохранена на этом iPhone. Она не отправлена."
        } catch {
            if repository.state == nil {
                self.state = nil; phase = .unavailable
                status = "Не удалось проверить сохранение заявки. Повторите чтение списка."
            }
            throw error
        }
    }

    fileprivate func allowsKeyComparison(_ preview: FriendInvitePreview) -> Bool {
        guard phase == .ready, identityIsCurrent(), let state, repository?.state == state else { return false }
        return !state.records.contains {
            $0.nodeId == preview.nodeId && ($0.blocked || $0.fingerprint != preview.fingerprint)
        }
    }

    fileprivate func confirmPreviewKeys(_ candidate: ContactConfirmationGate.Candidate,
                                        preview: FriendInvitePreview, scanner: any PreviewPeer) -> Bool {
        guard let state, scanner.publicIdentity == identity, allowsKeyComparison(preview) else { return false }
        do {
            try verifyCurrentState(InvitationVersion(state))
            return scanner.confirmContact(candidate, matching: preview)
        } catch { return false }
    }

    fileprivate func confirmInvitation(_ expected: InvitationVersion, alias: String?) throws -> String? {
        let owner = try verifyInvitation(expected)
        guard let repository else { throw FriendStoreError.notLoaded }
        do {
            let code: String?
            if let alias {
                code = try repository.issueInviteCode(identity: owner, alias: alias, ownerConfirmed: true,
                                                      now: Int64(Date().timeIntervalSince1970 * 1000))
            } else {
                guard !expected.token.isEmpty else { throw FriendStoreError.conflict }
                _ = try repository.revokeInvite()
                code = nil
            }
            guard identityIsCurrent() else { invalidate(); throw ConsentError.unauthorized }
            guard let saved = repository.state else { throw FriendStoreError.readback }
            state = saved
            status = code == nil ? "Приглашение отозвано." : "Приглашение создано. Ничего не отправлено."
            return code
        } catch {
            if repository.state == nil {
                state = nil; phase = .unavailable
                status = "Не удалось проверить сохранение приглашения. Повторите чтение списка."
            }
            throw error
        }
    }

    func initializeNew() {
        guard identityIsCurrent() else { invalidate(); return }
        guard phase == .needsInitialization, let repository, let parent else { return }
        phase = .reading; state = nil
        do {
            // Prepare the app-owned parent before adding a new key; no file writes occur in reload.
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
            let attributes = try FileManager.default.attributesOfItem(atPath: parent.path)
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  parent.resolvingSymlinksInPath().path.hasPrefix(home + "/"),
                  FileManager.default.isWritableFile(atPath: parent.path) else { throw FriendStoreError.invalidStorage }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            let permissions = try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber
            guard permissions?.intValue == 0o700 else { throw FriendStoreError.invalidStorage }
            guard identityIsCurrent() else { invalidate(); return }
            let created = try repository.initializeNew()
            state = created; phase = .ready
            status = "Защищённый список создан и проверен. Ключи идентичности и контактов не менялись."
        } catch {
            phase = .unavailable
            status = "Настройка не подтверждена. Данные и ключи не сбрасываются. Повторите чтение; автоматическое восстановление выключено."
        }
    }
}

private extension FriendRecord {
    var connectionCheckAction: FriendPacket.Action? {
        guard !blocked else { return nil }
        if accepted { return incomingId == nil ? nil : .accept }
        return outgoingId != nil && incomingId == nil ? .request : nil
    }
}

@MainActor
struct FriendshipPane: View {
    @ObservedObject private var model: FriendshipModel
    @Environment(\.scenePhase) private var scenePhase
    let scanner: NearbyScanner
    private enum Confirmation: Identifiable {
        case setup, accept(FriendRecord), block(FriendRecord), cancelRequest(FriendRecord)
        case connection(String)
        var id: String {
            switch self {
            case .setup: return "setup"
            case .connection: return "connection"
            case .accept(let record): return "accept|" + record.nodeId + "|" + record.fingerprint
            case .block(let record): return "block|" + record.nodeId + "|" + record.fingerprint
            case .cancelRequest(let record): return "cancel|" + record.nodeId + "|" + (record.outgoingId ?? "")
            }
        }
        var title: String {
            switch self {
            case .setup: return "Создать защищённый список друзей?"
            case .connection: return "Проверка соединения"
            case .accept: return "Принять заявку на этом iPhone?"
            case .block: return "Заблокировать на этом iPhone?"
            case .cancelRequest: return "Отменить неотправленную заявку?"
            }
        }
        var message: String {
            switch self {
            case .connection(let result): return result
            case .setup:
                return "Будут созданы отдельный ключ хранения и пустой закрытый список. Прежние ключи идентичности и контактов не заменяются. Существующий список не будет сброшен."
            case .accept(let record):
                return "\(record.alias)\n\(record.nodeId)\n\nОтпечаток: \(record.fingerprint)\n\nСогласие сохранится только здесь. Ответ собеседнику ещё не отправляется."
            case .cancelRequest(let record):
                return "\(record.alias)\n\(record.nodeId)\n\nОтпечаток: \(record.fingerprint)\n\nЗаявка исчезнет из списка. Контакт не будет заблокирован. Подтверждённые ключи останутся на этом iPhone."
            case .block(let record):
                return "\(record.alias)\n\(record.nodeId)\n\nОтпечаток: \(record.fingerprint)\n\nЛокальные заявки будут отменены. Сообщение собеседнику не отправится. Разблокировка пока не подключена."
            }
        }
    }
    @State private var confirmation: Confirmation?
    @State private var showingInvitation = false
    @State private var showingPreview = false
    init(model: FriendshipModel, scanner: NearbyScanner) {
        self.model = model
        self.scanner = scanner
    }

    private func checkConnection(to record: FriendRecord, action: FriendPacket.Action) {
        guard scenePhase == .active, model.phase == .ready else { return }
        do {
            try prepareCheck(to: record, action: action)
            let detail = action == .request ? "Заявка не отправлена." : "Ответ не отправлен."
            confirmation = .connection("На момент проверки соединение было готово. " + detail)
        } catch ContactPinError.staleConfirmation {
            confirmation = .connection("Не удалось подтвердить связь. Откройте приложение на обоих устройствах и нажмите «Найти устройства рядом». Ничего не отправлено.")
        } catch ConsentError.expired {
            confirmation = .connection("Срок действия заявки истёк. Ничего не отправлено.")
        } catch {
            confirmation = .connection("Не удалось проверить заявку или ключи контакта. Повторите чтение списка и сверьте ключи. Ничего не отправлено.")
        }
    }

    private func prepareCheck(to record: FriendRecord, action: FriendPacket.Action) throws {
        // Use a neutral name and discard the packet. No outbox, send or persistent readiness flag.
        let alias = "Участник"
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
        if ProcessInfo.processInfo.arguments.contains("-MeshGramTestPeer"),
           SimulatedPreviewPeer.matches(record), let owner = scanner.publicIdentity {
            try SimulatedPreviewPeer.check(action, record: record, model: model, owner: owner, alias: alias)
            return
        }
#endif
        guard let candidate = scanner.friendshipCandidate(for: record) else {
            throw ContactPinError.staleConfirmation
        }
        _ = try scanner.prepareFriendship(action, expected: record, candidate: candidate, ownAlias: alias)
    }

    var body: some View {
        Section("Дружба") {
            Text(model.status).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("friendship.status")
            if model.phase == .needsInitialization {
                Button("Настроить хранение дружбы") { confirmation = .setup }
                    .accessibilityIdentifier("friendship.setup")
            }
            if let state = model.state {
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
                if ProcessInfo.processInfo.arguments.contains("-MeshGramTestPeer"),
                   model.phase == .ready, state.records.isEmpty, !state.inviteToken.isEmpty,
                   scanner.contactsAvailable, scanner.confirmedContacts.count == 1 {
                    Button("Получить тестовую заявку") { model.receiveTestRequest() }
                        .accessibilityIdentifier("fixture.incoming")
                }
#endif
                if state.records.isEmpty { Text("Список друзей пока пуст") }
                ForEach(state.records, id: \.nodeId) { record in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(record.alias).font(.headline)
                        Text(record.blocked ? "Заблокирован" : record.accepted ? "Друг" :
                             record.incomingId != nil ? "Входящая заявка" :
                             record.outgoingId != nil ? "Заявка не отправлена" : "Ожидает подтверждения")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(record.nodeId).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        Text(record.fingerprint).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        if model.phase == .ready && !record.blocked {
                            if let action = record.connectionCheckAction {
                                Button("Проверить соединение") { checkConnection(to: record, action: action) }
                                    .accessibilityIdentifier("friendship.checkConnection")
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
                                if model.canSimulate(action, for: record) {
                                    Button(action == .accept ? "Отправить ответ в симуляторе" : "Отправить в симуляторе") {
                                        guard scenePhase == .active else { return }
                                        do {
                                            try model.sendTestPacket(action, for: record)
                                            confirmation = .connection(action == .accept
                                                ? "Симулятор расшифровал ответ и сверил его с заявкой. На другие устройства ответ не отправлялся."
                                                : "Симулятор собрал и расшифровал заявку. На другие устройства она не отправлялась.")
                                        } catch {
                                            confirmation = .connection("Не удалось проверить отправку в симуляторе.")
                                        }
                                    }
                                    .accessibilityIdentifier(action == .accept ? "fixture.sendReply" : "fixture.sendRequest")
                                }
                                if model.canReceiveTestReply(for: record) {
                                    Button("Получить тестовый ответ") {
                                        guard scenePhase == .active else { return }
                                        model.receiveTestReply(for: record)
                                    }
                                    .accessibilityIdentifier("fixture.receiveReply")
                                }
#endif
                            }
                            if record.incomingId != nil && !record.accepted {
                                Button("Принять заявку на этом iPhone") { confirmation = .accept(record) }
                                    .accessibilityIdentifier("friendship.accept")
                            }
                            if record.canCancelLocalRequest {
                                Button("Отменить заявку") { confirmation = .cancelRequest(record) }
                                    .accessibilityIdentifier("friendship.cancelRequest")
                            }
                            Button("Заблокировать на этом iPhone", role: .destructive) { confirmation = .block(record) }
                                .accessibilityIdentifier("friendship.block")
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("friendship.record")
                }
            }
            Button("Повторить чтение списка") { model.reload() }
                .disabled(model.phase == .reading).accessibilityIdentifier("friendship.reload")
            if model.phase == .ready {
                Button { showingInvitation = true } label: {
                    Label("Приглашение в друзья", systemImage: "person.badge.plus")
                }
                .accessibilityIdentifier("friendship.invite")
                .sheet(isPresented: $showingInvitation) { InvitationForm(model: model) }
                Button { showingPreview = true } label: {
                    Label("Проверить приглашение", systemImage: "envelope.open")
                }
                .accessibilityIdentifier("friendship.preview")
                .sheet(isPresented: $showingPreview) { InvitationPreviewForm(model: model, scanner: scanner) }
            }
            Text("Подтверждённый ключ сам по себе не означает дружбу. Принятие и блокировка требуют вашего подтверждения и сохраняются только на этом iPhone. Ответы, отправка заявок и чат ещё не подключены.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .alert(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation) { action in
            switch action {
            case .connection:
                EmptyView()
            case .setup:
                Button("Создать список") { model.initializeNew() }
            case .accept(let record):
                Button("Принять локально") {
                    guard scenePhase == .active else { return }
                    model.applyOwnerAction(to: record, action: .accept)
                }
            case .block(let record):
                Button("Заблокировать", role: .destructive) {
                    guard scenePhase == .active else { return }
                    model.applyOwnerAction(to: record, action: .block)
                }
            case .cancelRequest(let record):
                Button("Отменить заявку", role: .destructive) {
                    guard scenePhase == .active else { return }
                    model.applyOwnerAction(to: record, action: .cancelRequest)
                }
            }
            if case .connection = action {
                Button("Понятно", role: .cancel) {}
            } else if case .cancelRequest = action {
                Button("Оставить заявку", role: .cancel) {}
            } else {
                Button("Отмена", role: .cancel) {}
            }
        } message: { action in
            Text(action.message)
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { confirmation = nil }
        }
        .onChange(of: model.phase) { _ in confirmation = nil }
    }
}

#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
private extension FriendshipModel {
    func canSimulate(_ action: FriendPacket.Action, for record: FriendRecord) -> Bool {
        guard ProcessInfo.processInfo.arguments.contains("-MeshGramTestPeer"), phase == .ready,
              SimulatedPreviewPeer.matches(record), record.connectionCheckAction == action else { return false }
        switch action {
        case .request: return record.canCancelLocalRequest
        case .accept: return simulatedIncomingID != nil && simulatedIncomingID == record.incomingId
        case .profile: return false
        }
    }

    func sendTestPacket(_ action: FriendPacket.Action, for record: FriendRecord) throws {
        guard canSimulate(action, for: record), state?.records.contains(record) == true,
              let repository else { throw ConsentError.unauthorized }
        let owner = try verifiedOwner()
        let (gate, candidate) = try SimulatedPreviewPeer.connection(for: record, owner: identity)
        let link = SimulatedFriendshipLink(gate: gate)
        let clock = { Int64(Date().timeIntervalSince1970 * 1000) }
        do {
            let queue = try repository.prepareFriendshipTransfer(action, expected: record, identity: owner,
                candidate: candidate, contacts: ContactKeychainStore(), ownAlias: "Участник",
                frameKey: .random(in: 1...UInt32.max), maximumWriteLength: 188, now: clock, activeGate: link.activeGate)
            let driver = FriendshipWriteDriver(queue: queue, transport: link, now: clock)
            driver.start()
            if let error = driver.failure { throw error }
            guard driver.state == .completed, let data = link.packet else { throw MeshProtocolError.invalidFrame }
            try SimulatedPreviewPeer.verify(data, from: identity, action: action, expected: record)
            if action == .request { simulatedOutgoingID = record.outgoingId }
            if action == .accept { simulatedIncomingID = nil }
        } catch {
            if repository.state == nil { reload() }
            throw error
        }
    }

    func canReceiveTestReply(for record: FriendRecord) -> Bool {
        canSimulate(.request, for: record) && simulatedOutgoingID == record.outgoingId
    }

    func receiveTestReply(for record: FriendRecord) {
        do {
            guard canReceiveTestReply(for: record), state?.records.contains(record) == true,
                  let requestID = simulatedOutgoingID else { throw ConsentError.unauthorized }
            let owner = try verifiedOwner()
            let pins = try ContactPins.load(from: ContactKeychainStore())
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let hello = try PacketCrypto.makeHello(identity: owner, createdAtMs: now)
            let packet = try SimulatedPreviewPeer.reply(to: requestID, hello: hello, recipient: identity,
                                                        pins: pins, now: now)
            receiveFriendship(packet, ownIdentity: owner, pins: pins)
            if state?.isFriend(record.nodeId, fingerprint: record.fingerprint) == true {
                simulatedOutgoingID = nil
            }
        } catch {
            status = "Не удалось получить тестовый ответ."
        }
    }

    func receiveTestRequest() {
        do {
            let owner = try verifiedOwner()
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            guard let state, state.records.isEmpty, !state.inviteToken.isEmpty, now < state.inviteExpiresAtMs
            else { throw ConsentError.unauthorized }
            let pins = try ContactPins.load(from: ContactKeychainStore())
            let hello = try PacketCrypto.makeHello(identity: owner, createdAtMs: now)
            let (packet, requestID) = try SimulatedPreviewPeer.request(hello: hello, recipient: identity, pins: pins,
                                                                       inviteToken: state.inviteToken, now: now)
            receiveFriendship(packet, ownIdentity: owner, pins: pins)
            if self.state?.records.first?.incomingId == requestID { simulatedIncomingID = requestID }
        } catch {
            status = "Не удалось подготовить тестовую заявку."
        }
    }
}

// One synchronous, in-memory attempt. A write acknowledgement does not verify the request.
private final class SimulatedFriendshipLink: FriendshipWriteTransport {
    private let gate: ContactConfirmationGate
    private var assembler = FrameAssembler()
    private(set) var packet: Data?

    init(gate: ContactConfirmationGate) { self.gate = gate }
    func activeGate() -> ContactConfirmationGate? { gate }
    func write(_ data: Data, reply: @escaping (Bool) -> Void) {
        guard packet == nil else { reply(false); return }
        do {
            packet = try assembler.receive(data)
            reply(true)
        } catch {
            reply(false)
        }
    }
}

// Only the isolated UI runner supplies a synthetic peer. No code or keys come from launch arguments.
@MainActor
private final class SimulatedPreviewPeer: PreviewPeer {
    private static let sender = LocalIdentity()
    private let scanner: NearbyScanner
    private var gate = ContactConfirmationGate()
    private var dropOnCompare = false
    var publicIdentity: NearbyScanner.PublicIdentity? { scanner.publicIdentity }
    var contactsAvailable: Bool { scanner.contactsAvailable }
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    init(scanner: NearbyScanner) { self.scanner = scanner }

    static func matches(_ record: FriendRecord) -> Bool {
        sender.nodeId == record.nodeId && sender.publicFingerprint == record.fingerprint
    }

    static func connection(for record: FriendRecord, owner: NearbyScanner.PublicIdentity) throws
        -> (ContactConfirmationGate, ContactConfirmationGate.Candidate) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let pins = try ContactPins.load(from: ContactKeychainStore())
        var observed = ContactConfirmationGate()
        try observed.observe(PacketCrypto.makeHello(identity: sender, createdAtMs: now),
                             peerId: UUID(), localNodeId: owner.nodeId, nowMs: now)
        guard let candidate = observed.friendshipCandidate(for: record, pins: pins, nowMs: now) else {
            throw ContactPinError.staleConfirmation
        }
        return (observed, candidate)
    }

    static func check(_ action: FriendPacket.Action, record: FriendRecord, model: FriendshipModel,
                      owner: NearbyScanner.PublicIdentity, alias: String) throws {
        let (observed, candidate) = try connection(for: record, owner: owner)
        _ = try model.prepareFriendship(action, expected: record, candidate: candidate,
                                       ownAlias: alias, ownAvatarData: "", activeGate: { observed })
    }

    static func verify(_ data: Data, from owner: NearbyScanner.PublicIdentity,
                       action: FriendPacket.Action, expected: FriendRecord) throws {
        let packet = try JSONDecoder().decode(SecureMessagePacket.self, from: data)
        let clear = try PacketCrypto.decrypt(packet, identity: sender, trustedNodeId: owner.nodeId,
                                             trustedFingerprint: owner.fingerprint)
        let body = try JSONDecoder().decode(FriendPacket.self, from: clear)
        guard body.action == action, body.alias == "Участник", body.avatarData.isEmpty else {
            throw ConsentError.invalidPayload
        }
        switch action {
        case .request:
            guard body.requestId == expected.outgoingId, body.inviteToken == expected.outgoingInviteToken
            else { throw ConsentError.invalidPayload }
        case .accept:
            guard expected.accepted, body.requestId == expected.incomingId, body.inviteToken.isEmpty
            else { throw ConsentError.invalidPayload }
        case .profile: throw ConsentError.unauthorized
        }
    }

    private static func encrypt(_ body: FriendPacket, hello: HelloPacket, recipient: NearbyScanner.PublicIdentity,
                                pins: ContactBook, now: Int64) throws -> SecureMessagePacket {
        guard pins.match(nodeId: sender.nodeId, fingerprint: sender.publicFingerprint) == .confirmed
        else { throw ConsentError.unauthorized }
        return try PacketCrypto.encrypt(JSONEncoder().encode(body), identity: sender, recipient: hello,
            trustedNodeId: recipient.nodeId, trustedFingerprint: recipient.fingerprint, createdAtMs: now)
    }

    static func reply(to requestID: String, hello: HelloPacket, recipient: NearbyScanner.PublicIdentity,
                      pins: ContactBook, now: Int64) throws -> SecureMessagePacket {
        let body = try FriendPacket(action: .accept, requestId: requestID, alias: "Тестовый узел")
        return try encrypt(body, hello: hello, recipient: recipient, pins: pins, now: now)
    }

    static func request(hello: HelloPacket, recipient: NearbyScanner.PublicIdentity, pins: ContactBook,
                        inviteToken: String, now: Int64) throws -> (SecureMessagePacket, String) {
        let body = try FriendPacket(action: .request, requestId: UUID().uuidString.lowercased(),
                                    alias: "Тестовый узел", inviteToken: inviteToken)
        let packet = try encrypt(body, hello: hello, recipient: recipient, pins: pins, now: now)
        return (packet, body.requestId)
    }

    func connect(disconnect: Bool) throws -> String {
        guard let owner = publicIdentity, try ContactPins.load(from: ContactKeychainStore()).contacts.isEmpty
        else { throw ConsentError.unauthorized }
        gate.invalidateAll()
        let hello = try PacketCrypto.makeHello(identity: Self.sender, createdAtMs: now)
        try gate.observe(hello, peerId: UUID(), localNodeId: owner.nodeId, nowMs: now)
        dropOnCompare = disconnect
        return try FriendInviteCodec.make(identity: Self.sender, token: UUID().uuidString, alias: "Тестовый узел", createdAtMs: now)
    }

    static func pinnedInvite() throws -> String {
        let pins = try ContactPins.load(from: ContactKeychainStore())
        // Only a second synthetic invitation survives a test app relaunch, never the sender's keys.
        let retry = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-retry.invite")
        guard pins.match(nodeId: sender.nodeId, fingerprint: sender.publicFingerprint) == .confirmed else {
            return try String(contentsOf: retry, encoding: .utf8)
        }
        func makeCode() throws -> String {
            try FriendInviteCodec.make(identity: sender, token: UUID().uuidString, alias: "Тестовый узел",
                                       createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        }
        try makeCode().write(to: retry, atomically: true, encoding: .utf8)
        return try makeCode()
    }

    func opened(_ candidate: ContactConfirmationGate.Candidate) {
        guard dropOnCompare else { return }
        // An old disconnect must never invalidate a later connection.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.gate.invalidate(candidate.peerId)
        }
    }

    func confirmationCandidate(matching preview: FriendInvitePreview) -> ContactConfirmationGate.Candidate? {
        guard let pins = try? ContactPins.load(from: ContactKeychainStore()) else { return nil }
        return gate.candidate(matching: preview, pins: pins, nowMs: now)
    }

    func confirmContact(_ candidate: ContactConfirmationGate.Candidate, matching preview: FriendInvitePreview?) -> Bool {
        guard let preview, confirmationCandidate(matching: preview) == candidate else { return false }
        do {
            _ = try ContactPins.confirm(candidate, gate: gate, storage: ContactKeychainStore(),
                                        confirmedAtMs: now, matching: preview)
            scanner.reloadContacts()
            return scanner.contactsAvailable
        } catch { return false }
    }
}
#endif

@MainActor
private struct InvitationPreviewForm: View {
    @ObservedObject var model: FriendshipModel
    @ObservedObject var scanner: NearbyScanner
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var result: FriendInvitePreview?
    @State private var request: FriendInviteRequestPrompt?
    @State private var showingRequest = false
    @State private var comparison = ContactConfirmationGate.Comparison()
    @State private var showingComparison = false
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
    @State private var simulatedPeer: SimulatedPreviewPeer?

    private func preparePeer(disconnect: Bool) {
        let source = simulatedPeer ?? SimulatedPreviewPeer(scanner: scanner)
        do {
            draft = try source.connect(disconnect: disconnect)
            simulatedPeer = source
        } catch {
            clear()
            self.error = "Не удалось подготовить тестовый узел."
        }
    }
#endif
    private var peer: any PreviewPeer {
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
        if let simulatedPeer { return simulatedPeer }
#endif
        return scanner
    }
    @State private var savedKeys = false
    @State private var error: String?
    @FocusState private var editing: Bool
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var input: Binding<String> {
        Binding(get: { draft }, set: { value in
            // A final keyboard update must not overwrite the result or restore the code.
            guard error == nil, result == nil, request == nil else { return }
            guard value.utf8.count <= FriendInviteCodec.maximumInputBytes else {
                draft = ""
                error = "Код слишком длинный. Вставьте только приглашение."
                return
            }
            draft = value
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                if let result {
                    Section("Подпись проверена") {
                        Text(verbatim: result.alias).font(.headline)
                        Text(savedKeys ? "Ключи сохранены на этом iPhone." :
                             result.matchesSavedKeys ? "Ключи совпадают с сохранёнными." :
                             "Ключи не подтверждены. Сверьте отпечаток с отправителем лично.")
                        Text("Идентификатор узла").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: result.nodeId).font(.system(.caption, design: .monospaced))
                        Text("Отпечаток ключей").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: result.fingerprint).font(.system(.caption, design: .monospaced))
                            .accessibilityIdentifier("preview.fingerprint")
                        if !savedKeys && !result.matchesSavedKeys {
                            if !model.allowsKeyComparison(result) || !peer.contactsAvailable {
                                Text("Сверка недоступна. Проверьте состояние контакта и хранилища.")
                            } else if let candidate = peer.confirmationCandidate(matching: result) {
                                Button("Сверить ключи рядом") {
                                    guard scenePhase == .active, model.allowsKeyComparison(result),
                                          peer.confirmationCandidate(matching: result) == candidate else {
                                        clear()
                                        error = "Данные устройства изменились или связь прервалась. Повторите сверку."
                                        return
                                    }
                                    comparison.begin(candidate)
                                    showingComparison = true
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
                                    simulatedPeer?.opened(candidate)
#endif
                                }
                                    .accessibilityIdentifier("preview.compareKeys")
                            } else {
                                Text("Для сверки нужен один подходящий узел рядом. Запустите поиск и проверьте код ещё раз.")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("preview.nearbyRequired")
                            }
                        }
                    }
                    Section {
                        let expiry = Date(timeIntervalSince1970: Double(result.expiresAtMs) / 1000)
                        Text("Срок по коду: до \(expiry.formatted(date: .numeric, time: .shortened))")
                        Text("Без связи с отправителем нельзя узнать, отозван код или уже использован.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if savedKeys || result.matchesSavedKeys {
                            Text("Чтобы подготовить заявку, нажмите «Проверить другой код» и вставьте приглашение ещё раз.")
                                .font(.footnote)
                        }
                    }
                } else if let error {
                    Section("Проверка не пройдена") {
                        Text(error).accessibilityIdentifier("preview.error")
                    }
                } else {
                    Section {
                        SecureField("Код или ссылка", text: input)
                            .focused($editing)
                            .keyboardType(.asciiCapable)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .accessibilityIdentifier("preview.code")
                        Button("Проверить код") { check() }
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("preview.verify")
                        if scanner.contactsAvailable && !scanner.confirmedContacts.isEmpty {
                            Button("Подготовить заявку") { beginRequest() }
                                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .accessibilityIdentifier("preview.request")
                        }
#if targetEnvironment(simulator) && MESHGRAM_UI_TESTS
                        if ProcessInfo.processInfo.arguments.contains("-MeshGramTestPeer") {
                            if scanner.confirmedContacts.isEmpty {
                                Button("Подготовить тестовое приглашение") { preparePeer(disconnect: false) }
                                    .accessibilityIdentifier("fixture.connect")
                                Button("Подготовить разрыв связи") { preparePeer(disconnect: true) }
                                    .accessibilityIdentifier("fixture.disconnect")
                            } else {
                                Button("Подготовить проверенный код") {
                                    do { draft = try SimulatedPreviewPeer.pinnedInvite() }
                                    catch { clear(); self.error = "Тестовые ключи не совпадают." }
                                }.accessibilityIdentifier("fixture.pinned")
                            }
                        }
#endif
                    } header: {
                        Text("Полученное приглашение")
                    } footer: {
                        Text("Вставьте приглашение вручную. Проверка выполняется только на этом iPhone и не открывает ссылку.")
                    }
                }
                if error != nil || result != nil {
                    Button("Проверить другой код") { clear() }
                        .accessibilityIdentifier("preview.retry")
                }
                Text("Просмотр не добавляет контакт, не подтверждает ключи и не отправляет заявку.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .alert("Сохранить заявку на этом iPhone?", isPresented: $showingRequest, presenting: request) { prompt in
                Button("Сохранить") {
                    guard request === prompt else { return }
                    guard scenePhase == .active else { clear(); return }
                    do {
                        try model.confirmRequest(prompt, code: draft)
                        clear()
                        dismiss()
                    } catch {
                        clear()
                        self.error = "Не удалось подтвердить заявку. Проверьте список и код."
                    }
                }
                Button("Отмена", role: .cancel) { if request === prompt { clear() } }
            } message: { prompt in
                let preview = prompt.preview
                Text("\(preview.alias)\n\nИдентификатор: \(preview.nodeId)\n\nОтпечаток: \(preview.fingerprint)\n\nЗаявка останется на этом iPhone. Она не отправится и не добавит человека в друзья.")
            }
            .navigationTitle("Проверка приглашения")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { clear(); dismiss() }.accessibilityIdentifier("preview.close")
                }
            }
        }
        .privacySensitive()
        .alert("Сравните данные на двух телефонах", isPresented: $showingComparison,
               presenting: comparison.pending) { prompt in
            Button("Данные совпадают, сохранить ключи") {
                guard comparison.pending == prompt else { return }
                guard scenePhase == .active, let result else { clear(); return }
                if let candidate = comparison.take(prompt, current: peer.confirmationCandidate(matching: result)),
                   model.confirmPreviewKeys(candidate, preview: result, scanner: peer) {
                    savedKeys = true
                } else {
                    clear()
                    error = "Не удалось подтвердить ключи. Проверьте контакт и повторите сверку."
                }
            }
            Button("Отмена", role: .cancel) { comparison.cancel(prompt) }
        } message: { prompt in
            let candidate = prompt.candidate
            Text("Идентификатор: \(candidate.nodeId)\n\nОтпечаток: \(candidate.fingerprint)\n\nСравните оба значения полностью. Ключи сохранятся только на этом iPhone. Заявка не отправится.")
        }
        .onReceive(clock) { time in
            if let preview = request?.preview ?? result, Int64(time.timeIntervalSince1970 * 1000) >= preview.expiresAtMs {
                clear()
                error = "Срок приглашения истёк."
            } else if let request, !model.canRequest(request.preview) {
                clear()
                error = "Список изменился. Проверьте контакт ещё раз."
            } else if let prompt = comparison.pending, let result,
                      !model.allowsKeyComparison(result) || peer.confirmationCandidate(matching: result) != prompt.candidate {
                clear()
                error = "Данные устройства изменились или связь прервалась. Повторите сверку."
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { clear(); dismiss() }
        }
        .onChange(of: model.phase) { phase in
            if phase != .ready { clear(); dismiss() }
        }
        .onDisappear { clear() }
    }

    private func beginRequest() {
        guard scenePhase == .active, model.phase == .ready, request == nil, result == nil, error == nil else { return }
        do {
            request = try model.requestPrompt(draft)
            editing = false
            showingRequest = true
        } catch InviteRequestError.blocked {
            clear()
            self.error = "Этот контакт заблокирован на этом iPhone. Заявка не создана."
        } catch FriendStoreError.conflict {
            clear()
            self.error = "Проверьте список: контакт уже добавлен или заявка уже существует."
        } catch MeshProtocolError.untrustedPeer {
            clear()
            self.error = "Сначала проверьте код и сверьте ключи с отправителем."
        } catch {
            clear()
            self.error = "Не удалось подготовить заявку. Проверьте код и срок его действия."
        }
    }

    private func check() {
        guard scenePhase == .active, model.phase == .ready, request == nil else { clear(); return }
        // Read the submitted value before focus changes can update the secure field.
        defer { draft = ""; editing = false }
        do {
            result = try model.previewInvitation(draft)
            error = nil
        } catch MeshProtocolError.untrustedPeer {
            self.error = "Это ваш код или ключи не совпадают с сохранёнными."
        } catch is MeshProtocolError, is DecodingError, is ConsentError {
            self.error = "Код не прошёл проверку. Уточните код и срок действия у отправителя."
        } catch {
            self.error = "Не удалось проверить приглашение. Проверьте код и доступность сохранённых ключей."
        }
    }

    private func clear() {
        request?.cancel()
        request = nil
        showingRequest = false
        editing = false
        draft = ""
        result = nil
        showingComparison = false
        comparison = ContactConfirmationGate.Comparison()
        savedKeys = false
        error = nil
    }
}

@MainActor
private struct InvitationForm: View {
    private struct Action {
        let version: InvitationVersion
        let alias: String?
        var title: String {
            if alias == nil { return "Отозвать приглашение?" }
            return version.token.isEmpty ? "Создать приглашение?" : "Заменить приглашение?"
        }
        var button: String {
            if alias == nil { return "Отозвать" }
            return version.token.isEmpty ? "Создать" : "Заменить"
        }
        var message: String {
            guard let alias else { return "Прежний код больше не позволит подать заявку." }
            let warning = version.token.isEmpty ? "" : "Прежний код перестанет действовать. "
            return "\(warning)Получатель увидит имя «\(alias)» и открытые ключи. Для добавления в друзья понадобится ваше согласие."
        }
    }

    private struct Issued {
        let version: InvitationVersion
        let code: String
    }

    @ObservedObject var model: FriendshipModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var alias = "Участник"
    @State private var pending: Action?
    @State private var issued: Issued?
    @State private var notice = ""
    @State private var expired: InvitationVersion?
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private var version: InvitationVersion? { model.state.map(InvitationVersion.init) }
    private var name: String { alias.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameError: String? {
        let value = name
        if value.isEmpty { return "Введите имя для приглашения." }
        if value.contains("|") { return "Уберите символ | из имени." }
        if value.rangeOfCharacter(from: .controlCharacters) != nil {
            return "Уберите из имени невидимые управляющие символы."
        }
        if value.utf16.count > 32 {
            return "Сократите имя до 32 знаков. Некоторые символы занимают несколько позиций."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if model.phase == .ready, let version {
                    Section {
                        HStack {
                            TextField("Ваше имя", text: $alias)
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("invite.name")
                            if !alias.isEmpty {
                                Button { alias = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Очистить имя")
                                .accessibilityIdentifier("invite.clearName")
                            }
                        }
                        if let nameError {
                            Text(nameError)
                                .font(.footnote).foregroundStyle(.orange)
                                .accessibilityIdentifier("invite.nameError")
                        }
                        Button(version.token.isEmpty ? "Создать приглашение" : "Заменить приглашение") {
                            guard nameError == nil else { return }
                            pending = Action(version: version, alias: name)
                        }
                        .disabled(nameError != nil)
                        .accessibilityIdentifier("invite.issue")
                    } header: {
                        Text("Имя для нового приглашения")
                    } footer: {
                        Text("Код действует сутки для одной заявки. Приложение не отправляет его автоматически.")
                    }
                    if !version.token.isEmpty {
                        Section {
                            if expired != version && version.isActive(at: Date()) {
                                Text("Действует до \(version.expires.formatted(date: .numeric, time: .shortened))")
                                if let issued, issued.version == version, scenePhase == .active {
                                    Button("Скопировать код") { copy(issued) }
                                        .accessibilityIdentifier("invite.copy")
                                    Text("Копия останется только на этом iPhone не более двух минут. Передайте её лично. После закрытия формы повторное копирование недоступно.")
                                        .font(.footnote).foregroundStyle(.secondary)
                                } else {
                                    Text("Для повторного копирования создайте новое приглашение взамен прежнего.")
                                }
                            } else {
                                Text("Срок действия приглашения истёк.")
                            }
                            Button("Отозвать приглашение", role: .destructive) {
                                pending = Action(version: version, alias: nil)
                            }.accessibilityIdentifier("invite.revoke")
                        }
                    }
                    if !notice.isEmpty {
                        Text(notice).accessibilityIdentifier("invite.notice")
                    }
                } else {
                    Text(model.status)
                }
            }
            .navigationTitle("Приглашение в друзья")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }.accessibilityIdentifier("invite.close")
                }
            }
            .alert(pending?.title ?? "", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { action in
                Button(action.button, role: action.version.token.isEmpty ? nil : .destructive) { confirm(action) }
                Button("Отмена", role: .cancel) {}
            } message: { action in
                Text(action.message)
            }
        }
        .onReceive(clock) { time in
            guard let version, !version.token.isEmpty, expired != version, !version.isActive(at: time) else { return }
            expired = version
            issued = nil
            notice = ""
        }
        .onChange(of: version) { current in
            expired = nil
            if let pending, pending.version != current { self.pending = nil }
            if let issued, issued.version != current { self.issued = nil; notice = "" }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { pending = nil; issued = nil; dismiss() }
        }
        .onDisappear { pending = nil; issued = nil }
    }

    private func confirm(_ action: Action) {
        guard scenePhase == .active else { return }
        issued = nil
        do {
            if let code = try model.confirmInvitation(action.version, alias: action.alias), let version {
                issued = Issued(version: version, code: code)
            }
            notice = model.status
        } catch {
            notice = "Не удалось подтвердить действие. Закройте форму и повторите чтение списка."
        }
    }

    private func copy(_ item: Issued) {
        guard scenePhase == .active, issued?.version == item.version else { return }
        do {
            try model.verifyCurrentState(item.version)
            let time = Date()
            guard item.version.isActive(at: time) else { throw ConsentError.expired }
            UIPasteboard.general.setItems([[UTType.plainText.identifier: item.code]], options: [
                .localOnly: true, .expirationDate: min(item.version.expires, time.addingTimeInterval(120))
            ])
            notice = "Код скопирован. Ничего не отправлено."
        } catch {
            issued = nil
            notice = "Код не скопирован. Проверьте срок действия и перечитайте список."
        }
    }
}
