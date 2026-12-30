import assert from 'node:assert/strict';
import { test } from 'node:test';
import { readFileSync, writeFileSync, mkdtempSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import { createPublicKey, verify, createHash } from 'node:crypto';
import { checkLog, requiredCases } from './simulator-report.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const read = path => readFileSync(join(root, path), 'utf8');
const fixture = JSON.parse(read('Tests/MeshGramCoreTests/Fixtures/android-v1.json'));
const { hello: h, packet: p } = fixture;
const from64 = value => Buffer.from(value, 'base64');
const helloBytes = Buffer.from([h.frameId, h.originNodeId, h.alias, h.encryptionPublicKey, h.signingPublicKey,
  h.fingerprint, h.createdAtMs, h.maxHops, h.avatarData, 'profile-v2', String(h.discoverable)].join('|'));
const messageBytes = Buffer.from([p.id, p.originNodeId, p.senderAlias, p.senderEncryptionPublicKey,
  p.senderSigningPublicKey, p.senderFingerprint, p.targetNodeId, p.createdAtMs, p.maxHops,
  p.ephemeralPublicKey, p.nonce, p.ciphertext].join('|'));

test('protocol fixture binds the canonical Android fields, DER signatures and profile consent', () => {
  assert.deepEqual(helloBytes, from64(fixture.helloBytes));
  assert.deepEqual(messageBytes, from64(fixture.messageBytes));
  const key = createPublicKey({ key: from64(h.signingPublicKey), type: 'spki', format: 'der' });
  assert.equal(verify('sha256', helloBytes, key, from64(h.signature)), true);
  assert.equal(verify('sha256', messageBytes, key, from64(p.signature)), true);
  assert.equal(verify('sha256', Buffer.from(helloBytes.toString().replace(/true$/, 'false')), key, from64(h.signature)), false);
  assert.equal(createHash('sha256').update(`${h.encryptionPublicKey}|${h.signingPublicKey}`).digest('hex'), h.fingerprint);
});

test('independent Java JCE verifies signatures and decrypts the public fixture', () => {
  const salt = Buffer.from(`salt|${p.id}|${p.createdAtMs}|${p.targetNodeId}`);
  const aad = Buffer.from(`aad|${p.id}|${p.originNodeId}|${p.targetNodeId}|${p.createdAtMs}|${p.maxHops}`);
  const properties = { signingPublicKey: h.signingPublicKey, encryptionPublicKey: h.encryptionPublicKey,
    fingerprint: h.fingerprint, helloBytes: helloBytes.toString('base64'), helloSignature: h.signature,
    messageBytes: messageBytes.toString('base64'), messageSignature: p.signature,
    receiverPKCS8: fixture.receiverPKCS8, ephemeralPublicKey: p.ephemeralPublicKey,
    nonce: p.nonce, ciphertext: p.ciphertext, plaintext: fixture.plaintext,
    salt: salt.toString('base64'), aad: aad.toString('base64') };
  const folder = mkdtempSync(join(tmpdir(), 'meshgram-ios-vector-'));
  const path = join(folder, 'vector.properties');
  writeFileSync(path, Object.entries(properties).map(([key, value]) => `${key}=${value}`).join('\n'));
  const java = process.env.JAVA_HOME ? join(process.env.JAVA_HOME, 'bin', process.platform === 'win32' ? 'java.exe' : 'java') : 'java';
  const result = spawnSync(java, [join(root, 'Tools/AndroidVectorVerifier.java'), path], { encoding: 'utf8', timeout: 30_000 });
  assert.equal(result.status, 0, (result.stderr ?? '') + (result.stdout ?? ''));
  assert.match(result.stdout, /GCM passed/);
});

test('iOS constants match Android, not guessed BLE identifiers or hop ceilings', () => {
  const android = readFileSync(resolve(root, '../app/src/main/java/com/meshchat/app/mesh/BleMeshManager.kt'), 'utf8');
  const wire = read('Sources/MeshGramCore/WirePackets.swift');
  for (const uuid of ['88a7588a-8869-4453-91f8-f53db3564f06', '4db27553-b5d3-4626-95f6-b2e67a4b3597', '0ecae0e1-53f6-4df0-b0e8-01e1478196ab']) {
    assert.ok(wire.includes(uuid) && android.includes(uuid));
  }
  const helloMax = Number(android.match(/HELLO_MAX_HOPS = (\d+)/)[1]);
  const messageMax = Number(android.match(/MESSAGE_MAX_HOPS = (\d+)/)[1]);
  assert.ok(wire.includes(`helloMaxHops = ${helloMax}`));
  assert.ok(wire.includes(`messageMaxHops = ${messageMax}`));
  assert.match(read('Sources/MeshGramCore/PacketCrypto.swift'), /MeshWire\.messageMaxHops/);
});

test('Xcode project regeneration is deterministic and all object references resolve', () => {
  const before = read('MeshGram.xcodeproj/project.pbxproj');
  const uiScheme = read('MeshGram.xcodeproj/xcshareddata/xcschemes/MeshGramUI.xcscheme');
  const result = spawnSync(process.execPath, [join(root, 'Tools/generate-project.mjs')], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(read('MeshGram.xcodeproj/project.pbxproj'), before);
  assert.equal(read('MeshGram.xcodeproj/xcshareddata/xcschemes/MeshGramUI.xcscheme'), uiScheme);
  const ids = [...before.matchAll(/^([A-F0-9]{24}) = \{/gm)].map(match => match[1]);
  assert.equal(ids.length, new Set(ids).size);
  for (const [reference] of before.matchAll(/\b[A-F0-9]{24}\b/g)) assert.ok(ids.includes(reference));
  for (const file of ['MeshGramApp.swift', 'IdentityStore.swift', 'NearbyScanner.swift', 'ContactKeychainStore.swift', 'FriendshipPane.swift']) {
    assert.ok(before.includes(file));
    assert.ok(read(`App/${file}`).length > 50);
  }
  assert.match(read('MeshGram.xcodeproj/xcshareddata/xcschemes/MeshGram.xcscheme'), /BlueprintName="MeshGram"/);
});

test('prototype does not advertise implemented chat, background execution or plaintext key storage', () => {
  assert.match(read('App/MeshGramApp.swift'), /пока не подключены/);
  assert.doesNotMatch(read('App/Info.plist'), /UIBackgroundModes|NSAppTransportSecurity/);
  const storage = read('App/IdentityStore.swift');
  assert.match(storage, /kSecAttrAccessibleWhenUnlockedThisDeviceOnly/);
  assert.match(storage, /guard status == errSecItemNotFound/);
  assert.doesNotMatch(storage, /UserDefaults|write\(to:/);
  const contacts = read('App/ContactKeychainStore.swift');
  assert.match(contacts, /com\.meshgram\.ios\.contacts\.pins-v1/);
  assert.match(contacts, /kSecAttrAccessibleWhenUnlockedThisDeviceOnly/);
  assert.match(contacts, /errSecDuplicateItem/);
  assert.doesNotMatch(contacts, /SecItemDelete|SecItemUpdate|UserDefaults|write\(to:/);
});

test('Russian friendship setup is identity-bound, explicit and never a reload fallback', () => {
  const source = read('App/FriendshipPane.swift');
  assert.match(source, /@MainActor/);
  assert.match(source, /catch FriendStoreError\.notInitialized/);
  const reload = source.slice(source.indexOf('    func reload()'), source.indexOf('    func initializeNew()'));
  assert.doesNotMatch(reload, /createDirectory|initializeNew\(/);
  assert.match(source, /guard identityIsCurrent\(\) else/);
  assert.match(source, /guard phase == \.needsInitialization/);
  assert.ok(source.indexOf('createDirectory') < source.indexOf('repository.initializeNew()'));
  assert.ok(source.indexOf('attributes[.type]') < source.indexOf('repository.initializeNew()'));
  assert.match(source, /resolvingSymlinksInPath/);
  assert.match(source, /setAttributes\(\[\.posixPermissions: 0o700\], ofItemAtPath: parent\.path\)/);
  assert.ok(source.indexOf('guard permissions?.intValue == 0o700') < source.indexOf('repository.initializeNew()'));
  for (const text of ['Дружба', 'Создать защищённый список друзей?', 'Создать список', 'Отмена', 'Повторить чтение списка']) assert.ok(source.includes(text));
  assert.match(source, /Button\("Создать список"\) \{ model\.initializeNew\(\) \}/);
  assert.match(read('App/NearbyScanner.swift'), /identityIsCurrent: \{ \[weak self\] in self\?\.publicIdentity == identity \}/);
  assert.doesNotMatch(source, /SecItemDelete|SecItemUpdate|loadOrCreate|removeItem|UserDefaults/);
});

test('shared friendship model and secure callbacks remain identity/link bound without auto-init or send', () => {
  const scanner = read('App/NearbyScanner.swift'), model = read('App/FriendshipPane.swift');
  assert.match(model, /@ObservedObject private var model: FriendshipModel/);
  assert.doesNotMatch(model, /@StateObject/);
  assert.match(scanner, /@MainActor private var cachedFriendship/);
  assert.match(scanner, /if let cachedFriendship, cachedFriendship\.isBound\(to: identity\) \{ return cachedFriendship \}/);
  assert.match(scanner, /defer \{ Task \{ @MainActor \[weak self\] in self\?\.discardStaleFriendship\(\)/);
  assert.match(scanner, /pendingSecureReceives\.count < 8/);
  assert.match(scanner, /Task \{ @MainActor \[weak self, weak link\]/);
  const receive = scanner.slice(scanner.indexOf('    private func receiveFriendshipPayload'), scanner.indexOf('    private func received('));
  for (const text of ['current(link)', 'contactsAvailable', 'confirmationGate.candidate', 'book.match', 'model.phase == .ready', 'packet.originNodeId == candidate.nodeId', 'packet.senderFingerprint == candidate.fingerprint']) assert.ok(receive.includes(text));
  assert.doesNotMatch(receive, /FriendshipModel\(|friendship\(for:|writeValue|start\(\)|initializeNew/);
  const delivery = model.slice(model.indexOf('    func receiveFriendship'), model.indexOf('    func applyOwnerAction'));
  assert.match(delivery, /guard phase == \.ready/);
  assert.match(delivery, /nearby: false/);
  assert.doesNotMatch(delivery, /createDirectory|initializeNew\(|load\(|writeValue/);
  const dispatch = scanner.slice(scanner.indexOf('    private func received('));
  assert.ok(dispatch.indexOf('enqueueFriendship') < dispatch.indexOf('clearConfirmation(link, detail: "Проверяем новый пакет'));
  assert.match(read('UITests/FriendshipUITests.swift'), /stop\.tap\(\)/);
});

test('local owner consent uses a confirmed snapshot, fresh pins and durable commands without sending', () => {
  const source = read('App/FriendshipPane.swift');
  const action = source.slice(source.indexOf('    func applyOwnerAction'), source.indexOf('    func initializeNew'));
  for (const text of ['guard identityIsCurrent()', 'phase == .ready', 'state?.records.first', 'repository.state?.records.first', '== snapshot', '!snapshot.blocked', 'snapshot.incomingId != nil, !snapshot.accepted', 'let owner = try verifiedOwner()', 'repository.accept(snapshot, identity: owner, contacts: ContactKeychainStore()', 'repository.block(snapshot, identity: owner, ownerConfirmed: true)', 'case .changed:', 'repository.state == nil']) assert.ok(action.includes(text), text);
  const repo = read('Sources/MeshGramCore/FriendStateRepository.swift');
  const consent = repo.slice(repo.indexOf('private func mutateDisplayedRecord'), repo.indexOf('public func prepareFriendship'));
  for (const text of ['try checkedCurrent(identity: identity)', 'current.records.contains(expected)',
    'ContactPins.load(from: contacts)', '$0.nodeId == expected.nodeId && $0.fingerprint == expected.fingerprint']) {
    assert.ok(consent.includes(text), text);
  }
  assert.equal(consent.match(/try mutateDisplayedRecord\(expected, identity: identity\)/g)?.length, 2);
  assert.doesNotMatch(repo, /public func (?:accept\(peer:|block\(_ nodeId:)/);
  assert.doesNotMatch(action, /initializeNew\(|createDirectory|writeValue|\.start\(|prepareFriendship|SecItemDelete|SecItemUpdate|removeItem/);
  assert.match(source, /case setup, accept\(FriendRecord\), block\(FriendRecord\)/);
  assert.match(source, /\.alert\(confirmation\?\.title \?\? "", isPresented: Binding\(/);
  assert.match(source, /presenting: confirmation\)/);
  assert.doesNotMatch(source, /\.alert\(item:|return Alert\(/);
  for (const text of ['Принять локально', 'Заблокировать', 'Отмена', 'friendship.accept', 'friendship.block']) assert.ok(source.includes(text));
});

test('UI smoke uses only a new CI simulator and exports bounded screenshots, never owner data', () => {
  const project = read('MeshGram.xcodeproj/project.pbxproj');
  const scheme = read('MeshGram.xcodeproj/xcshareddata/xcschemes/MeshGramUI.xcscheme');
  const script = read('Tools/check-simulator-ui.sh').replaceAll('\r\n', '\n');
  const ui = read('UITests/FriendshipUITests.swift');
  assert.match(project, /com\.apple\.product-type\.bundle\.ui-testing/);
  assert.match(project, /TEST_TARGET_NAME = MeshGram/);
  assert.match(scheme, /TestableReference skipped="NO"/);
  assert.match(scheme, /MeshGramUITests\.xctest/);
  for (const text of ['GITHUB_ACTIONS', 'simctl create', 'simctl delete "$device"', 'xcresulttool export attachments', 'simulator-report.mjs']) assert.ok(script.includes(text));
  assert.doesNotMatch(script, /simctl (erase|delete) all|downloadRuntime|devicectl|idevice|\badb\b/);
  assert.ok(script.includes('ARCHS="$MESHGRAM_UI_ARCH" ONLY_ACTIVE_ARCH=YES'));
  assert.ok(script.indexOf('build-for-testing') < script.indexOf('simctl create'));
  assert.ok(script.indexOf('test-without-building') > script.indexOf('simctl bootstatus'));
  assert.match(script, /-test-timeouts-enabled YES -maximum-test-execution-time-allowance 300/);
  assert.match(script, /-default-test-execution-time-allowance 300/);
  assert.equal((script.match(/CODE_SIGNING_ALLOWED=YES/g) ?? []).length, 2);
  assert.equal((script.match(/CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual/g) ?? []).length, 2);
  assert.match(script, /codesign --verify --strict/);
  assert.match(script, /Signature=adhoc/);
  assert.doesNotMatch(script, /CODE_SIGNING_ALLOWED=NO|-allowProvisioningUpdates/);
  assert.equal(new Set(requiredCases).size, 6);
  assert.deepEqual([...script.matchAll(/^run_case (\w+)/gm)].map(m => m[1]), requiredCases);
  assert.deepEqual([...ui.matchAll(/func (test\w+)\(/g)].map(m => m[1]).sort(), [...requiredCases].sort());
  assert.ok(script.includes('-only-testing:"MeshGramUITests/FriendshipUITests/$method"'));
  const [seed, run] = script.split('run_case() (');
  assert.match(seed, /seed=\$\(xcrun simctl create [^\n]+\nvalid_device "\$seed"\ntrap 'discard "\$seed"' EXIT/);
  assert.ok(seed.includes('simctl bootstatus "$seed" -b\nxcrun simctl shutdown "$seed"'));
  assert.ok(run.includes('device=$(xcrun simctl clone "$seed"'));
  assert.ok(run.includes('valid_device "$device"\n  [[ "$device" != "$seed" ]]'));
  assert.ok(run.includes('trap \'discard "$device"\' EXIT'));
  assert.ok(run.includes('mkdir "$work/used-$device"'));
  assert.ok(run.includes('simctl bootstatus "$device" -b'));
  assert.ok(run.includes('-destination "platform=iOS Simulator,id=$device"'));
  assert.doesNotMatch(script, /id=\$seed|simctl (install|launch)/);
  assert.match(ui, /alert\.buttons\["Отмена"\]\.tap\(\)/);
  assert.match(ui, /alert\.buttons\["Создать список"\]\.tap\(\)/);
  assert.match(ui, /app\.terminate\(\); app\.launch\(\)/);
  assert.doesNotMatch(ui, /SecItem|privateKey|UserDefaults|removeItem/);
  const workflow = readFileSync(resolve(root, '..', '.github/workflows/ios-cloud-check.yml'), 'utf8');
  const [native, isolated] = workflow.split('  simulator-ui:');
  assert.ok(native.includes('meshgram-ios-synthetic-vector-'));
  assert.match(isolated, /needs: native-check/);
  assert.match(native, /timeout-minutes: 15/);
  assert.match(isolated, /timeout-minutes: 35/);
  assert.ok(isolated.includes('git sparse-checkout set ios .github/workflows app/src/main/java/com/meshchat/app/mesh'));
  assert.doesNotMatch(isolated, /meshgram-ios-synthetic-vector|meshgram-ios-device/);
  assert.match(isolated, /meshgram-ios-ui\/artifacts\//);
});

test('only the simulator test build can offer a synthetic invitation peer', () => {
  const flag = 'MESHGRAM_UI_TESTS';
  const script = read('Tools/check-simulator-ui.sh');
  assert.ok(script.includes("SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) " + flag + "'"));
  for (const file of ['Tools/build-device.sh', 'Tools/check-macos.sh', 'MeshGram.xcodeproj/project.pbxproj']) {
    assert.ok(!read(file).includes(flag));
  }
  const source = read('App/FriendshipPane.swift');
  const normal = source.replace(/#if targetEnvironment\(simulator\) && MESHGRAM_UI_TESTS[\s\S]*?#endif/g, '');
  assert.match(source, /arguments\.contains\("-MeshGramTestPeer"\)/);
  assert.match(source, /fixture-retry\.invite/);
  assert.match(source, /fixture\.incoming/);
  assert.match(source, /receiveFriendship\(packet, ownIdentity: owner, pins: pins\)/);
  assert.match(source, /fixture\.sendRequest/);
  assert.match(source, /fixture\.sendReply/);
  assert.match(source, /fixture\.receiveReply/);
  assert.match(source, /simulatedOutgoingID == record\.outgoingId/);
  const reply = source.slice(source.indexOf('func receiveTestReply('), source.indexOf('func receiveTestRequest('));
  assert.match(reply, /SimulatedPreviewPeer\.reply\(to: requestID/);
  assert.match(reply, /receiveFriendship\(packet, ownIdentity: owner, pins: pins\)/);
  assert.doesNotMatch(normal, /simulatedOutgoingID|receiveTestReply|Получить тестовый ответ/);
  assert.match(source, /prepareFriendshipTransfer\(action, expected: record,/);
  assert.match(source, /SimulatedPreviewPeer\.verify\(data, from: identity, action: action, expected: record\)/);
  assert.match(source, /simulatedIncomingID == record\.incomingId/);
  assert.match(source, /expected\.accepted, body\.requestId == expected\.incomingId, body\.inviteToken\.isEmpty/);
  assert.doesNotMatch(normal, /SimulatedFriendshipLink|sendTestPacket|simulatedIncomingID|Отправить (?:ответ )?в симуляторе|Симулятор (?:собрал|расшифровал)/);
  const check = source.slice(source.indexOf('private func checkConnection('), source.indexOf('var body:', source.indexOf('private func checkConnection(')));
  assert.match(check, /prepareCheck\(to: record/);
  assert.doesNotMatch(check, /sendTestPacket|prepareFriendshipTransfer|FriendshipWriteDriver|writeValue/);
  const consent = source.slice(source.indexOf('func applyOwnerAction'), source.indexOf('private func verifiedOwner'));
  assert.match(consent, /repository\.accept\(/);
  assert.doesNotMatch(consent, /sendTestPacket|prepareFriendshipTransfer|FriendshipWriteDriver|writeValue/);
  assert.doesNotMatch(normal, /SimulatedPreviewPeer|simulatedPeer|MeshGramTestPeer|fixture[.-]|MESHGRAM_UI_TESTS|temporaryDirectory|receiveTestRequest|Получить тестовую заявку/);
  assert.match(normal, /private var peer: any PreviewPeer \{\s*return scanner\s*\}/);
});

function successfulLog(method) {
  const test = "Test Case '-[MeshGramUITests.FriendshipUITests " + method + "]' ";
  return test + 'started.\n' + test + 'passed (2.125 seconds).\n'
    + 'Executed 1 test, with 0 failures (0 unexpected)\n';
}

test('one exact XCTest pass is required even if console totals look successful', () => {
  const [method, other] = requiredCases;
  const log = successfulLog(method);
  assert.equal(checkLog(method, log).seconds, 2.125);
  for (const invalid of ['', successfulLog(other), log + log, log.replace('passed', 'skipped'),
    log.replace('0 failures', '1 failure'), log + 'Executed 2 tests, with 0 failures']) {
    assert.equal(checkLog(method, invalid).passed, false);
  }
});

test('a successful simulator cannot hide a missing case, failed command or incomplete export', () => {
  const commit = 'a'.repeat(40);
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64');
  for (const fault of ['none', 'missing', 'wrong-test', 'build', 'export', 'lost-image', 'not-started']) {
    const work = mkdtempSync(join(tmpdir(), 'meshgram-test-report-'));
    mkdirSync(join(work, 'artifacts'));
    writeFileSync(join(work, 'selection.json'), '{}');
    const notStarted = fault === 'not-started';
    const faultIndex = notStarted ? 2 : fault === 'build' ? 1 : requiredCases.length - 1;
    for (const [index, method] of requiredCases.entries()) {
      const problem = index === faultIndex ? fault : 'none';
      if (problem === 'missing') continue;
      const dir = join(work, method);
      mkdirSync(join(dir, 'raw-attachments'), { recursive: true });
      if (problem === 'not-started') {
        writeFileSync(join(dir, 'status.txt'), '65 0');
        writeFileSync(join(dir, 'ui-test.log'), 'Timed out waiting for AX loaded notification\n');
        continue;
      }
      writeFileSync(join(dir, 'status.txt'), problem === 'build' ? '65 0' : problem === 'export' ? '0 1' : '0 0');
      writeFileSync(join(dir, 'ui-test.log'), successfulLog(problem === 'wrong-test' ? requiredCases[0] : method));
      writeFileSync(join(dir, 'raw-attachments', 'first.png'), png);
      if (problem !== 'lost-image') writeFileSync(join(dir, 'raw-attachments', 'second.png'), png);
    }
    const result = spawnSync(process.execPath, [join(root, 'Tools/simulator-report.mjs')], {
      env: { ...process.env, MESHGRAM_UI_WORK: work, GITHUB_SHA: commit }, encoding: 'utf8',
    });
    assert.equal(result.status === 0, fault === 'none', fault + ': ' + result.stderr);
    if (fault === 'missing') continue;
    const report = JSON.parse(readFileSync(join(work, 'artifacts/ui-summary.json'), 'utf8'));
    assert.equal(report.passed, fault === 'none', fault);
    assert.equal(report.uiTestCases, notStarted ? 5 : 6);
    assert.equal(report.uiFailures, notStarted ? null : 0);
    assert.deepEqual(report.cases.map(c => c.method), requiredCases);
    assert.deepEqual(report.cases.map(c => c.screenshotCount), [2, 2, notStarted ? 0 : 2, 2, 2, fault === 'lost-image' ? 1 : 2]);
    if (fault === 'none') {
      assert.deepEqual(report.screenshots.slice(-4).map(s => s.name),
        ['friendship-ui-09.png', 'friendship-ui-10.png', 'friendship-ui-11.png', 'friendship-ui-12.png']);
    }
  }
});
