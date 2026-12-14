import Foundation
import Testing
import GRPCCore
import secp256k1
@testable import SparkSDK

/// A coordinator and two participants as the send lookup reads them: the row each stores under the
/// transfer id, and operators that do not answer.
actor ScriptedOperators {
    enum Operator: Hashable, Sendable {
        case coordinator, first, second
    }

    private var rows: [Operator: Spark_Transfer] = [:]
    private var unreachable: Set<Operator> = []
    private var hangs = false
    private var afterRead: (Operator, Spark_Transfer)?
    /// How many times the lookup read the operators.
    private(set) var reads = 0

    func store(_ row: Spark_Transfer, on op: Operator) {
        rows[op] = row
    }

    /// Stores `row` once the next read is answered.
    func store(afterNextRead row: Spark_Transfer, on op: Operator) {
        afterRead = (op, row)
    }

    func setUnreachable(_ op: Operator) {
        unreachable.insert(op)
    }

    /// Every read waits for a minute.
    func setHangs() {
        hangs = true
    }

    func views() async -> SendViews? {
        reads += 1
        if hangs {
            try? await Task.sleep(for: .seconds(60))
            return nil
        }
        let views = SendViews(coordinator: view(.coordinator), participants: [view(.first), view(.second)])
        if let pending = afterRead {
            rows[pending.0] = pending.1
            afterRead = nil
        }
        return views
    }

    private func view(_ op: Operator) -> OperatorView {
        if unreachable.contains(op) {
            return .unreachable
        }
        return rows[op].map { .present($0) } ?? .absent
    }
}

/// The reference SDK's send-outcome tests (0.16.0), ported: what a Spark send whose start call
/// failed left on the operators, and what the caller is told.
@Suite("Send outcome")
struct SendOutcomeTests {
    static let transferID = "018f47f2-1c2d-7abc-8def-0123456789ab"
    static let leaf = "leaf-1"
    static let otherLeaf = "leaf-2"
    static let fast = FailedSendLookup(attempts: 3, delay: .zero, overallTimeout: .seconds(5), callTimeout: .seconds(1))

    let sender: Data
    let someoneElse: Data
    let receiver: Data
    let attempt: AttemptedSend

    init() throws {
        sender = try Self.publicKey(0x01)
        someoneElse = try Self.publicKey(0x02)
        receiver = try Self.publicKey(0x03)
        attempt = AttemptedSend(transferId: Self.transferID, leafReceivers: [Self.leaf: receiver])
    }

    static func publicKey(_ byte: UInt8, format: secp256k1.Format = .compressed) throws -> Data {
        try secp256k1.Signing.PrivateKey(dataRepresentation: Data(repeating: byte, count: 32), format: format)
            .publicKey.dataRepresentation
    }

    /// This send's transfer, as an operator stores it.
    func ours(_ status: Spark_TransferStatus) -> Spark_Transfer {
        FakeOperator.storedTransfer(id: Self.transferID, sender: sender, leaves: [(Self.leaf, receiver)], status: status)
    }

    /// Another sender's transfer under the same id.
    func theirs(_ status: Spark_TransferStatus) -> Spark_Transfer {
        FakeOperator.storedTransfer(id: Self.transferID, sender: someoneElse, leaves: [(Self.otherLeaf, sender)], status: status)
    }

    static func withUnreadableSender(_ transfer: Spark_Transfer) -> Spark_Transfer {
        var transfer = transfer
        transfer.senderIdentityPublicKey = Data()
        transfer.senders = transfer.senders.map { sender in
            var sender = sender
            sender.identityPublicKey = Data()
            return sender
        }
        return transfer
    }

    func outcome(
        of attempt: AttemptedSend? = nil,
        lookup: FailedSendLookup = Self.fast,
        on operators: ScriptedOperators
    ) async -> FailedSendOutcome {
        await SendOutcomeRules.outcomeOfFailedSend(attempt ?? self.attempt, identityPublicKey: sender, lookup: lookup) {
            await operators.views()
        }
    }

    static func kind(_ outcome: FailedSendOutcome) -> String {
        switch outcome {
        case .committed: "committed"
        case .idInUse: "idInUse"
        case .notSent(let restsOnRefusal): restsOnRefusal ? "notSentOnRefusal" : "notSent"
        case .refused: "refused"
        case .unknown: "unknown"
        }
    }

    static func transferID(of outcome: FailedSendOutcome) -> String? {
        switch outcome {
        case .committed(let transfer), .idInUse(let transfer): transfer.id
        default: nil
        }
    }

    // MARK: - The coordinator's row

    /// Every status placed on purpose: one read as committed by mistake reports a failed send as a
    /// success, and one read as rolled back invites a second payment. The switch has no default,
    /// so a new status fails to compile.
    static func expectedKind(_ status: Spark_TransferStatus) -> String {
        switch status {
        case .senderInitiated, .senderInitiatedCoordinator, .senderKeyTweakPending, .applyingSenderKeyTweak:
            "unknown"
        case .senderKeyTweaked, .receiverKeyTweakLocked, .receiverKeyTweakApplied, .receiverKeyTweaked,
             .receiverRefundSigned, .completed:
            "committed"
        case .returned, .expired:
            "notSent"
        case .UNRECOGNIZED:
            "unknown"
        }
    }

    @Test("Each status of the coordinator's row is placed", arguments: Spark_TransferStatus.allCases + [.UNRECOGNIZED(99)])
    func classifiesStatus(_ status: Spark_TransferStatus) async {
        let operators = ScriptedOperators()
        await operators.store(ours(status), on: .coordinator)
        #expect(Self.kind(await outcome(on: operators)) == Self.expectedKind(status))
    }

    @Test("A preparing transfer is asked about again, and settles once it commits")
    func settlesOnceCommitted() async {
        let operators = ScriptedOperators()
        await operators.store(ours(.senderKeyTweakPending), on: .coordinator)
        await operators.store(afterNextRead: ours(.senderKeyTweaked), on: .coordinator)
        let result = await outcome(on: operators)
        #expect(Self.kind(result) == "committed")
        #expect(Self.transferID(of: result) == Self.transferID)
        #expect(await operators.reads == 2)
    }

    // Operators return a transfer by id to any caller, so the one holding the id can be a
    // stranger's. The id is unique on the coordinator, so this send created nothing.
    @Test("Another sender's transfer under the id: not sent")
    func strangersTransfer() async {
        let operators = ScriptedOperators()
        await operators.store(theirs(.completed), on: .coordinator)
        #expect(Self.kind(await outcome(on: operators)) == "notSent")
    }

    // A caller retrying under its own id reaches the earlier committed send. Calling that "not
    // sent" invites paying a third time under a new id.
    @Test("An earlier send of ours under the id with other leaves: id in use")
    func earlierSendOtherLeaves() async {
        let operators = ScriptedOperators()
        await operators.store(
            FakeOperator.storedTransfer(id: Self.transferID, sender: sender, leaves: [(Self.otherLeaf, receiver)], status: .completed),
            on: .coordinator
        )
        let result = await outcome(on: operators)
        #expect(Self.kind(result) == "idInUse")
        #expect(Self.transferID(of: result) == Self.transferID)
    }

    @Test("An earlier send of ours under the id that paid another invoice: id in use")
    func earlierSendOtherInvoice() async {
        let operators = ScriptedOperators()
        await operators.store(
            FakeOperator.storedTransfer(
                id: Self.transferID, sender: sender, leaves: [(Self.leaf, receiver)], status: .completed,
                sparkInvoice: "sparkrt1-earlier-invoice"
            ),
            on: .coordinator
        )
        var attempt = attempt
        attempt.sparkInvoice = "sparkrt1-this-invoice"
        #expect(Self.kind(await outcome(of: attempt, on: operators)) == "idInUse")
    }

    @Test("A stored transfer with an extra leaf, or the leaf to another receiver: id in use")
    func otherRequestShapes() async {
        let shapes: [[(leafID: String, receiver: Data)]] = [
            [(Self.leaf, receiver), (Self.otherLeaf, receiver)],
            [(Self.leaf, someoneElse)],
        ]
        for leaves in shapes {
            let operators = ScriptedOperators()
            await operators.store(
                FakeOperator.storedTransfer(id: Self.transferID, sender: sender, leaves: leaves, status: .completed),
                on: .coordinator
            )
            #expect(Self.kind(await outcome(on: operators)) == "idInUse")
        }
    }

    // An address can carry a receiver key uncompressed, and operators return keys compressed.
    @Test("A receiver given as an uncompressed key still matches")
    func uncompressedReceiver() async throws {
        let operators = ScriptedOperators()
        await operators.store(ours(.completed), on: .coordinator)
        let uncompressed = try Self.publicKey(0x03, format: .uncompressed)
        #expect(uncompressed.count == 65)
        let attempt = AttemptedSend(transferId: Self.transferID, leafReceivers: [Self.leaf: uncompressed])
        #expect(Self.kind(await outcome(of: attempt, on: operators)) == "committed")
    }

    @Test("A stored transfer without its receivers cannot be compared: unknown")
    func withoutReceivers() async {
        let operators = ScriptedOperators()
        var partial = ours(.completed)
        partial.receivers = []
        await operators.store(partial, on: .coordinator)
        #expect(Self.kind(await outcome(on: operators)) == "unknown")
    }

    @Test("A stored leaf without its node cannot be compared: unknown")
    func leafWithoutNode() async {
        let operators = ScriptedOperators()
        var partial = ours(.completed)
        partial.leaves = partial.leaves.map { leaf in
            var leaf = leaf
            leaf.clearLeaf()
            return leaf
        }
        await operators.store(partial, on: .coordinator)
        #expect(Self.kind(await outcome(on: operators)) == "unknown")
    }

    // `senders` names every sender. The single-sender field is deprecated, and can name only one
    // of them, or none.
    @Test("The sender is read from senders: committed when only it names this wallet")
    func sendersNamesUs() async {
        let operators = ScriptedOperators()
        var row = ours(.completed)
        row.senderIdentityPublicKey = Data()
        await operators.store(row, on: .coordinator)
        let result = await outcome(on: operators)
        #expect(Self.kind(result) == "committed")
        #expect(Self.transferID(of: result) == Self.transferID)
    }

    @Test("Not sent when senders names another wallet, whatever the deprecated field says")
    func sendersNamesSomeoneElse() async {
        let operators = ScriptedOperators()
        var row = FakeOperator.storedTransfer(id: Self.transferID, sender: someoneElse, leaves: [(Self.leaf, receiver)], status: .completed)
        row.senderIdentityPublicKey = sender
        await operators.store(row, on: .coordinator)
        #expect(Self.kind(await outcome(on: operators)) == "notSent")
    }

    // notSent invites a second payment, so a sender that cannot be read must not pass for
    // someone else.
    @Test("A stored sender key that does not parse: unknown")
    func unreadableSender() async {
        let operators = ScriptedOperators()
        await operators.store(Self.withUnreadableSender(ours(.completed)), on: .coordinator)
        #expect(Self.kind(await outcome(on: operators)) == "unknown")
    }

    // After a restart the wallet no longer knows what the send carried.
    @Test("A committed send of ours reads as this one when the attempt is not known")
    func attemptNotKnown() async {
        let operators = ScriptedOperators()
        await operators.store(
            FakeOperator.storedTransfer(id: Self.transferID, sender: sender, leaves: [(Self.otherLeaf, receiver)], status: .completed),
            on: .coordinator
        )
        #expect(Self.kind(await outcome(of: AttemptedSend(transferId: Self.transferID), on: operators)) == "committed")
    }

    // MARK: - No row on the coordinator

    // The coordinator writes its row inside the request, so it shows nothing both while a send is
    // in flight and after one unwinds.
    @Test("Unknown while no operator shows the send")
    func noRowAnywhere() async {
        #expect(Self.kind(await outcome(on: ScriptedOperators())) == "unknown")
    }

    @Test("Not sent once every participant shows it rolled back", arguments: [Spark_TransferStatus.returned, .expired])
    func everyParticipantRolledBack(_ status: Spark_TransferStatus) async {
        let operators = ScriptedOperators()
        await operators.store(ours(status), on: .first)
        await operators.store(ours(status), on: .second)
        #expect(Self.kind(await outcome(on: operators)) == "notSent")
    }

    // A participant holding another sender's transfer under the id refuses any later copy of
    // this call.
    @Test("Not sent when the other participant holds another sender's transfer under the id")
    func rollbackAndStranger() async {
        let operators = ScriptedOperators()
        await operators.store(ours(.returned), on: .first)
        await operators.store(theirs(.senderKeyTweakPending), on: .second)
        #expect(Self.kind(await outcome(on: operators)) == "notSent")
    }

    // A participant with no row could still prepare a copy of the call, and a dishonest one could
    // claim a rollback for a round still in flight. No amount of waiting rules out a copy still on
    // its way.
    @Test("Unknown when one participant shows it rolled back and another has no row")
    func partialRollback() async {
        for attempt in [attempt, AttemptedSend(transferId: Self.transferID)] {
            let operators = ScriptedOperators()
            await operators.store(ours(.returned), on: .first)
            #expect(Self.kind(await outcome(of: attempt, on: operators)) == "unknown")
        }
    }

    // MARK: Refused for an unavailable leaf

    var refusedForLeaf: AttemptedSend {
        var refused = attempt
        refused.refusedForUnavailableLeaf = true
        return refused
    }

    // No operator holds a row under the id. The call never committed, but a late copy of it still
    // could, so this is not notSent: only a resend under the same id settles it.
    @Test("A refusal for an unavailable leaf, with no row anywhere: refused")
    func refusedNoRow() async {
        #expect(Self.kind(await outcome(of: refusedForLeaf, on: ScriptedOperators())) == "refused")
    }

    // That row would refuse a resend under the id, and alone proves nothing about a late copy.
    @Test("A refusal for an unavailable leaf with a partial rollback: unknown")
    func refusedPartialRollback() async {
        let operators = ScriptedOperators()
        await operators.store(ours(.returned), on: .first)
        #expect(Self.kind(await outcome(of: refusedForLeaf, on: operators)) == "unknown")
    }

    @Test("A refusal for an unavailable leaf, and every participant rolled back: not sent")
    func refusedFullRollback() async {
        let operators = ScriptedOperators()
        await operators.store(ours(.returned), on: .first)
        await operators.store(ours(.returned), on: .second)
        #expect(Self.kind(await outcome(of: refusedForLeaf, on: operators)) == "notSent")
    }

    @Test("A refusal for an unavailable leaf while a participant is pending, or an operator does not answer: unknown")
    func refusedButOpen() async {
        let pending = ScriptedOperators()
        await pending.store(ours(.senderKeyTweakPending), on: .second)
        let silentParticipant = ScriptedOperators()
        await silentParticipant.setUnreachable(.second)
        let silentCoordinator = ScriptedOperators()
        await silentCoordinator.setUnreachable(.coordinator)
        for operators in [pending, silentParticipant, silentCoordinator] {
            #expect(Self.kind(await outcome(of: refusedForLeaf, on: operators)) == "unknown")
        }
    }

    // MARK: Refusal of the request

    var refusedOnRequest: AttemptedSend {
        var refused = attempt
        refused.refusedOnRequest = true
        return refused
    }

    @Test("A refusal of the request, with no participant showing the send: not sent, on two reads")
    func requestRefusedNoRow() async {
        let operators = ScriptedOperators()
        #expect(Self.kind(await outcome(of: refusedOnRequest, on: operators)) == "notSentOnRefusal")
        // A read right after the refusal is when an earlier copy is most likely still preparing.
        #expect(await operators.reads == 2)
    }

    // Each row refuses any later copy of the call.
    @Test("A refusal of the request, with one row and one participant without: not sent")
    func requestRefusedWithRow() async {
        for row in [ours(.returned), theirs(.senderKeyTweakPending)] {
            let operators = ScriptedOperators()
            await operators.store(row, on: .first)
            #expect(Self.kind(await outcome(of: refusedOnRequest, on: operators)) == "notSentOnRefusal")
        }
    }

    @Test("A refusal of the request while a participant is pending, silent or unreadable: unknown")
    func requestRefusedButOpen() async {
        let pending = ScriptedOperators()
        await pending.store(ours(.senderKeyTweakPending), on: .second)
        let silent = ScriptedOperators()
        await silent.setUnreachable(.second)
        let unreadable = ScriptedOperators()
        await unreadable.store(Self.withUnreadableSender(ours(.returned)), on: .second)
        for operators in [pending, silent, unreadable] {
            #expect(Self.kind(await outcome(of: refusedOnRequest, on: operators)) == "unknown")
        }
    }

    @Test("A refusal of the request with no later read to confirm it: unknown")
    func requestRefusedOneRead() async {
        let once = FailedSendLookup(attempts: 1, delay: .zero, overallTimeout: .seconds(5), callTimeout: .seconds(1))
        #expect(Self.kind(await outcome(of: refusedOnRequest, lookup: once, on: ScriptedOperators())) == "unknown")
    }

    // The coordinator's own row does not show during its own prepare, and its silence proves
    // nothing: with no participant there is no row to show.
    @Test("With no participant to show a row: unknown")
    func noParticipants() {
        let views = SendViews(coordinator: .absent, participants: [])
        for attempt in [attempt, refusedOnRequest] {
            #expect(Self.kind(SendOutcomeRules.resolve(views, attempt: attempt, identityPublicKey: sender)) == "unknown")
        }
    }

    // MARK: Rollbacks that prove nothing

    // One participant must not be able to turn a send still in flight into a reason to pay again.
    @Test("One rollback beside a pending, silent or unreadable participant: unknown")
    func rollbackButOpen() async {
        let pending = ScriptedOperators()
        await pending.store(ours(.senderKeyTweakPending), on: .second)
        let silent = ScriptedOperators()
        await silent.setUnreachable(.second)
        let unreadable = ScriptedOperators()
        await unreadable.store(Self.withUnreadableSender(ours(.returned)), on: .second)
        for operators in [pending, silent, unreadable] {
            await operators.store(ours(.returned), on: .first)
            #expect(Self.kind(await outcome(on: operators)) == "unknown")
        }
    }

    // Each of them refuses any copy of this call, as the coordinator would.
    @Test("Every participant holding another sender's transfer under the id: not sent")
    func everyParticipantStranger() async {
        let operators = ScriptedOperators()
        await operators.store(theirs(.returned), on: .first)
        await operators.store(theirs(.returned), on: .second)
        #expect(Self.kind(await outcome(on: operators)) == "notSent")
    }

    @Test("Every rollback shown names a sender that does not parse: unknown")
    func unreadableRollbacks() async {
        let operators = ScriptedOperators()
        await operators.store(Self.withUnreadableSender(ours(.returned)), on: .first)
        await operators.store(Self.withUnreadableSender(ours(.returned)), on: .second)
        #expect(Self.kind(await outcome(on: operators)) == "unknown")
    }

    @Test("A participant claiming a commit the coordinator lacks: unknown")
    func participantClaimsCommit() async {
        let operators = ScriptedOperators()
        await operators.store(ours(.senderKeyTweaked), on: .first)
        #expect(Self.kind(await outcome(on: operators)) == "unknown")
    }

    // MARK: - The coordinator does not answer

    // A participant writes a committed status only after the coordinator decided, so they can
    // confirm a commit, but never prove a rollback.
    @Test("Without the coordinator, committed when every participant shows this send committed")
    func participantsConfirmCommit() async {
        let operators = ScriptedOperators()
        await operators.setUnreachable(.coordinator)
        await operators.store(ours(.senderKeyTweaked), on: .first)
        await operators.store(ours(.senderKeyTweaked), on: .second)
        let result = await outcome(on: operators)
        #expect(Self.kind(result) == "committed")
        #expect(Self.transferID(of: result) == Self.transferID)
    }

    @Test("Without the coordinator, unknown when a participant has no row, shows a rollback or another request")
    func participantsCannotProveRollback() async {
        let oneRow = ScriptedOperators()
        await oneRow.store(ours(.senderKeyTweaked), on: .first)
        let rolledBack = ScriptedOperators()
        await rolledBack.store(ours(.returned), on: .first)
        await rolledBack.store(ours(.returned), on: .second)
        let otherRequest = ScriptedOperators()
        let other = FakeOperator.storedTransfer(
            id: Self.transferID, sender: sender, leaves: [(Self.otherLeaf, receiver)], status: .completed
        )
        await otherRequest.store(other, on: .first)
        await otherRequest.store(other, on: .second)
        for operators in [oneRow, rolledBack, otherRequest] {
            await operators.setUnreachable(.coordinator)
            #expect(Self.kind(await outcome(on: operators)) == "unknown")
        }
    }

    // MARK: - The lookup itself

    @Test("A lookup that cannot read the operators answers unknown")
    func unreadableViews() async {
        let result = await SendOutcomeRules.outcomeOfFailedSend(attempt, identityPublicKey: sender, lookup: Self.fast) { nil }
        #expect(Self.kind(result) == "unknown")
    }

    @Test("A lookup answers unknown once its overall time is up")
    func overallTimeout() async {
        let operators = ScriptedOperators()
        await operators.setHangs()
        let started = ContinuousClock.now
        let quick = FailedSendLookup(attempts: 3, delay: .zero, overallTimeout: .milliseconds(50), callTimeout: .seconds(1))
        #expect(Self.kind(await outcome(lookup: quick, on: operators)) == "unknown")
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("A bounded operation returns its value in time, and nil once the limit passes")
    func boundedValue() async {
        #expect(await SendOutcomeRules.value(within: .seconds(5)) { 7 } == 7)
        let late = await SendOutcomeRules.value(within: .milliseconds(20)) { () async -> Int in
            try? await Task.sleep(for: .seconds(60))
            return 7
        }
        #expect(late == nil)
    }
}

/// The pieces a send's lookup is built from.
@Suite("Send outcome pieces")
struct SendOutcomePiecesTests {
    let attempt: AttemptedSend

    init() throws {
        attempt = AttemptedSend(
            transferId: SendOutcomeTests.transferID,
            leafReceivers: [SendOutcomeTests.leaf: try SendOutcomeTests.publicKey(0x03)]
        )
    }

    @Test("A key compares in its compressed form; one that does not parse cannot be compared")
    func compressedKeys() throws {
        let compressed = try SendOutcomeTests.publicKey(0x03)
        #expect(SendOutcomeRules.compressedKey(compressed) == compressed)
        #expect(SendOutcomeRules.compressedKey(try SendOutcomeTests.publicKey(0x03, format: .uncompressed)) == compressed)
        let other = try SendOutcomeTests.publicKey(0x05)
        #expect(SendOutcomeRules.compressedKey(try SendOutcomeTests.publicKey(0x05, format: .uncompressed)) == other)
        #expect(SendOutcomeRules.compressedKey(Data()) == nil)
        #expect(SendOutcomeRules.compressedKey(Data([0x04]) + compressed.dropFirst()) == nil)
        #expect(SendOutcomeRules.compressedKey(Data([0x02]) + Data(repeating: 0xFF, count: 32)) == nil)
    }

    @Test("Only INVALID_ARGUMENT is a refusal of the request, and only an unavailable leaf's FAILED_PRECONDITION a refusal for a leaf")
    func refusals() {
        #expect(SparkWallet.refusedOnRequest(RPCError(code: .invalidArgument, message: "bad package")))
        for code: RPCError.Code in [.failedPrecondition, .alreadyExists, .resourceExhausted, .unauthenticated, .unavailable] {
            #expect(!SparkWallet.refusedOnRequest(RPCError(code: code, message: "")))
        }
        #expect(!SparkWallet.refusedOnRequest(SparkError.invalidArgument("local")))

        let unavailable = "leaf 5e7d2f0a-0000-4000-8000-000000000001 is not available to transfer"
        #expect(SparkWallet.refusedForUnavailableLeaf(RPCError(code: .failedPrecondition, message: unavailable)))
        #expect(!SparkWallet.refusedForUnavailableLeaf(RPCError(code: .failedPrecondition, message: "transfers are disabled")))
        #expect(!SparkWallet.refusedForUnavailableLeaf(RPCError(code: .invalidArgument, message: unavailable)))
        #expect(!SparkWallet.refusedForUnavailableLeaf(SparkError.invalidResponse(unavailable)))
    }

    @Test("A call's attempts tell whether a copy went out, and whether more than one may have been handled")
    func callAttempts() {
        func log(_ attempts: [CallAttemptLog.Attempt]) -> CallAttemptLog {
            let log = CallAttemptLog()
            attempts.forEach(log.record)
            return log
        }
        // Nothing recorded cannot tell, so it counts as resent and as dispatched.
        #expect(log([]).resent)
        #expect(!log([]).failedBeforeDispatch)
        #expect(!log([.sent]).resent)
        #expect(!log([.refusedToken, .sent]).resent)
        #expect(log([.sent, .sent]).resent)
        #expect(log([.sent, .refusedToken]).resent)
        #expect(log([.notSent]).failedBeforeDispatch)
        #expect(log([.refusedToken, .notSent]).failedBeforeDispatch)
        #expect(!log([.refusedToken, .refusedToken]).failedBeforeDispatch)
        #expect(!log([.sent, .notSent]).failedBeforeDispatch)
        #expect(log([.sent, .notSent]).resent)
    }

    @Test("Sends under way and unresolved sends are tracked by id")
    func sendAttempts() {
        let attempts = SendAttempts()
        #expect(attempts.start("a"))
        #expect(!attempts.start("a"))
        attempts.finish("a")
        #expect(attempts.start("a"))

        var refused = attempt
        refused.refusedForUnavailableLeaf = true
        refused.refusedOnRequest = true
        attempts.recordUnresolved(refused)
        // Kept without its refusal.
        #expect(attempts.unresolvedAttempt(SendOutcomeTests.transferID) == attempt)
        attempts.settle(SendOutcomeTests.transferID)
        #expect(attempts.unresolvedAttempt(SendOutcomeTests.transferID) == nil)

        for index in 0...SendAttempts.capacity {
            attempts.recordUnresolved(AttemptedSend(transferId: "id-\(index)"))
        }
        #expect(attempts.unresolvedAttempt("id-0") == nil)
        #expect(attempts.unresolvedAttempt("id-1") != nil)
        #expect(attempts.unresolvedAttempt("id-\(SendAttempts.capacity)") != nil)
    }
}
