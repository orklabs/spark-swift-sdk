import Foundation
import secp256k1

/// What became of a Spark send, as `SparkWallet.resolveSendOutcome(transferId:)` reads it from
/// the operators.
public enum SendOutcome: Sendable {
    /// The send committed: the receiver has the sats, or will once it claims them.
    case committed(SparkTransfer)
    /// Another committed send holds the transfer id. Check that transfer before paying again, over
    /// Spark or any other rail.
    case idInUse(SparkTransfer)
    /// The send can never commit, so paying again is safe.
    case notSent
    /// The operators cannot show either yet. Ask again later, or send the same payment again under
    /// the same transfer id: the operators commit an id at most once.
    case unknown
}

/// One attempt at a send, checked against what an operator stores under its id. The reference
/// SDK's `AttemptedSend` (0.16.0).
struct AttemptedSend: Sendable, Equatable {
    let transferId: String
    /// Each leaf the attempt sent, by id, to its receiver's identity key. Nil when what the attempt
    /// sent is not known, as for a resend under a refused attempt's id: either attempt's transfer
    /// would be this payment. Only the sender can then be checked.
    var leafReceivers: [String: Data]?
    /// The Spark invoice the attempt paid, empty for none. A reused id can carry another one.
    var sparkInvoice = ""
    /// The coordinator refused the attempt for an unavailable leaf, on a call sent once under a
    /// fresh id the SDK chose. See `SendOutcomeRules.refusedLeavingNoRow`.
    var refusedForUnavailableLeaf = false
    /// The operators refused the request itself, on a call sent once under a fresh id the SDK
    /// chose. Set only for that call's own lookup: see `SendOutcomeRules.refusalOnRequestStands`.
    var refusedOnRequest = false

    /// The attempt as a later lookup checks it: it keeps no refusal. Once the caller has the id,
    /// another send under it may be on its way, which a later lookup cannot see.
    var withoutRefusal: AttemptedSend {
        var attempt = self
        attempt.refusedForUnavailableLeaf = false
        attempt.refusedOnRequest = false
        return attempt
    }
}

/// What became of a send whose start call failed.
enum FailedSendOutcome: Sendable {
    case committed(Spark_Transfer)
    case idInUse(Spark_Transfer)
    /// `restsOnRefusal`: nothing shows the send but the refusal of its request, which one read
    /// alone does not confirm. See `SendOutcomeRules.refusalOnRequestStands`.
    case notSent(restsOnRefusal: Bool)
    /// The operators refused the call and none holds a row under its id. The call never
    /// committed, but a late copy of it still could, so only a resend under the same id settles it.
    case refused
    case unknown
}

/// What one operator reports for a transfer id.
enum OperatorView: Sendable {
    case unreachable
    case absent
    case present(Spark_Transfer)
}

/// What every operator reports for one transfer id.
struct SendViews: Sendable {
    var coordinator: OperatorView
    /// Every operator but the coordinator.
    var participants: [OperatorView]
}

/// How a failed send is looked up: how often the operators are asked, and how long it may take.
struct FailedSendLookup: Sendable {
    var attempts: Int
    var delay: Duration
    /// The lookup runs exactly when the coordinator may be unhealthy, so the whole of it is
    /// bounded, as well as each call.
    var overallTimeout: Duration
    var callTimeout: Duration

    static let standard = FailedSendLookup(
        attempts: 3, delay: .milliseconds(400), overallTimeout: .seconds(15), callTimeout: .seconds(5)
    )

    /// One round, for a refused send that no resend settled. A late copy of the refused call that
    /// landed meanwhile shows at once.
    static let lateCopy = FailedSendLookup(
        attempts: 1, delay: .zero, overallTimeout: .seconds(5), callTimeout: .seconds(5)
    )
}

/// Reads what became of a send from what each operator reports for its id. A port of the
/// reference SDK's `send-outcome.ts` (0.16.0), whose reasoning the comments keep.
enum SendOutcomeRules {
    /// Statuses in which the sender's funds have moved. A send that reached one of these happened,
    /// whatever the caller was told. Anything not listed counts as not committed, which keeps an
    /// unrecognized status from reporting a success.
    static let senderCommittedStatuses: Set<Spark_TransferStatus> = [
        .senderKeyTweaked, .receiverKeyTweakLocked, .receiverKeyTweakApplied,
        .receiverKeyTweaked, .receiverRefundSigned, .completed,
    ]

    /// A transfer here will not complete. Its leaves need not come back: an operator's forced
    /// cancel after the sender key tweak marks them lost.
    static let senderUnwoundStatuses: Set<Spark_TransferStatus> = [.returned, .expired]

    enum SenderMatch: Equatable {
        case ours, notOurs, cantTell
    }

    enum AttemptMatch: Equatable {
        case ours, otherRequest, notOurs, cantTell
    }

    /// `key` in compressed form, or nil when it does not parse. Operators return keys compressed,
    /// while an address can carry an uncompressed one; a key that does not parse cannot be compared.
    static func compressedKey(_ key: Data) -> Data? {
        let format: secp256k1.Format
        switch key.count {
        case 33: format = .compressed
        case 65: format = .uncompressed
        default: return nil
        }
        guard let publicKey = try? secp256k1.Signing.PublicKey(dataRepresentation: key, format: format) else {
            return nil
        }
        let xonly = publicKey.xonly
        return Data([xonly.parity ? 0x03 : 0x02]) + Data(xonly.bytes)
    }

    /// `senders` is authoritative. The deprecated single-sender field is read only when an
    /// operator leaves `senders` empty.
    static func matchSender(_ transfer: Spark_Transfer, identityPublicKey: Data) -> SenderMatch {
        let senderKeys = transfer.senders.isEmpty
            ? [compressedKey(transfer.senderIdentityPublicKey)]
            : transfer.senders.map { compressedKey($0.identityPublicKey) }
        guard let own = compressedKey(identityPublicKey), !senderKeys.contains(nil) else {
            return .cantTell
        }
        return senderKeys.contains(own) ? .ours : .notOurs
    }

    /// How a transfer stored under the attempted id relates to the attempt. The id is
    /// caller-supplied on some paths, and can hold an earlier request.
    static func matchAttempt(_ transfer: Spark_Transfer, _ attempt: AttemptedSend, identityPublicKey: Data) -> AttemptMatch {
        switch matchSender(transfer, identityPublicKey: identityPublicKey) {
        case .notOurs: return .notOurs
        case .cantTell: return .cantTell
        case .ours: break
        }
        guard let leafReceivers = attempt.leafReceivers else {
            return .ours
        }

        var receiverByID: [String: Data?] = [:]
        for receiver in transfer.receivers {
            receiverByID[receiver.id] = compressedKey(receiver.identityPublicKey)
        }
        var stored: [String: Data] = [:]
        for transferLeaf in transfer.leaves {
            // A partial response, or one from a lagging operator, cannot be compared.
            guard transferLeaf.hasLeaf, !transferLeaf.leaf.id.isEmpty,
                  case let receiver?? = receiverByID[transferLeaf.transferReceiverID] else {
                return .cantTell
            }
            stored[transferLeaf.leaf.id] = receiver
        }

        // Same leaves to the same receivers can still be a different payment: the operator binds
        // the invoice in its digest, and a reused id can carry a new one.
        guard transfer.sparkInvoice == attempt.sparkInvoice, stored.count == leafReceivers.count else {
            return .otherRequest
        }
        for (leafID, receiver) in leafReceivers {
            guard let expected = compressedKey(receiver), stored[leafID] == expected else {
                return .otherRequest
            }
        }
        return .ours
    }

    /// What became of a send, from what each operator reports for its id.
    ///
    /// `notSent` invites paying again, so it has to mean the send can never commit. One exception
    /// is a refusal of the request itself: see `refusalOnRequestStands`. A refusal for an
    /// unavailable leaf that left no row is `refused` instead: see `refusedLeavingNoRow`. The
    /// coordinator writes its row inside the request transaction. It shows nothing both while a
    /// send is in flight and after one unwinds, and its absence proves nothing on its own.
    static func resolve(_ views: SendViews, attempt: AttemptedSend, identityPublicKey: Data) -> FailedSendOutcome {
        switch views.coordinator {
        case .present(let transfer):
            return outcome(fromCoordinator: transfer, attempt: attempt, identityPublicKey: identityPublicKey)
        case .absent:
            let survey = surveyParticipants(views.participants, identityPublicKey: identityPublicKey)
            if rollbackProvesNotSent(survey) {
                return .notSent(restsOnRefusal: false)
            }
            if refusalOnRequestStands(attempt, survey) {
                return .notSent(restsOnRefusal: true)
            }
            if refusedLeavingNoRow(attempt, survey) {
                return .refused
            }
            return .unknown
        case .unreachable:
            return outcome(fromParticipants: views.participants, attempt: attempt, identityPublicKey: identityPublicKey)
        }
    }

    private static func outcome(
        fromCoordinator transfer: Spark_Transfer, attempt: AttemptedSend, identityPublicKey: Data
    ) -> FailedSendOutcome {
        let match = matchAttempt(transfer, attempt, identityPublicKey: identityPublicKey)
        switch match {
        case .notOurs:
            // Someone else's transfer holds the id. This attempt created nothing.
            return .notSent(restsOnRefusal: false)
        case .cantTell:
            return .unknown
        case .ours, .otherRequest:
            if senderCommittedStatuses.contains(transfer.status) {
                return match == .ours ? .committed(transfer) : .idInUse(transfer)
            }
            if senderUnwoundStatuses.contains(transfer.status) {
                return .notSent(restsOnRefusal: false)
            }
            return .unknown
        }
    }

    struct ParticipantSurvey: Equatable {
        /// Every participant answered, and none shows this send pending or committed, or a row
        /// this client cannot read.
        var settled = true
        /// Participants holding a row under the id: this send unwound, or another sender's transfer.
        var rows = 0
        /// Participants with no row for the id.
        var absent = 0
    }

    static func surveyParticipants(_ participants: [OperatorView], identityPublicKey: Data) -> ParticipantSurvey {
        var survey = ParticipantSurvey()
        for view in participants {
            switch view {
            case .unreachable:
                survey.settled = false
                return survey
            case .absent:
                survey.absent += 1
            case .present(let transfer):
                let sender = matchSender(transfer, identityPublicKey: identityPublicKey)
                if sender == .cantTell || (sender == .ours && !senderUnwoundStatuses.contains(transfer.status)) {
                    survey.settled = false
                    return survey
                }
                survey.rows += 1
            }
        }
        return survey
    }

    /// A refusal of the request itself answers only the copy of the call that got it. Another
    /// copy, sent before it by a layer below the SDK that the SDK cannot see, may have gone
    /// further. A send commits only once it has prepared on every participant, and a
    /// participant's row shows only once its whole prepare commits: after it has validated the
    /// package, stored the transfer and signed. The coordinator checks little before fanning out,
    /// so a copy can be on its way, unseen, for all of that. None of these refusals is caused by
    /// another copy, as a locked leaf is. So once every participant answers with nothing pending
    /// or committed the refusal stands, and the send is reported not sent. The lookup asks that of
    /// two reads, apart: a read right after the refusal is when an earlier copy is most likely
    /// still preparing. One still preparing through both reads could yet commit.
    ///
    /// A participant can refuse after others prepared, as when an invoice expires by its own
    /// clock, leaving rows rolled back on only some of them. Those rows only add to the case: an
    /// honest participant holding one refuses every later copy, and a dishonest one is no worse
    /// than no row. It takes at least one participant: the coordinator's own row does not show
    /// during its prepare.
    ///
    /// It trusts the coordinator, which every refusal comes through. A dishonest one could make a
    /// refusal up, keep the signed request, and send it to the participants after the lookup,
    /// since `start_transfer_v2` carries no expiry the operators enforce.
    ///
    /// It holds only for the lookup right after the refused call, before the caller has the id.
    /// Once it has, the caller can send under the id again, and a copy of that send on its way
    /// shows no row either. So an unresolved send keeps no refusal, and a later lookup reports it
    /// unknown.
    static func refusalOnRequestStands(_ attempt: AttemptedSend, _ survey: ParticipantSurvey) -> Bool {
        attempt.refusedOnRequest && survey.settled && survey.absent + survey.rows > 0
    }

    /// The coordinator commits a send only once every check has passed, and no error after its
    /// commit is FAILED_PRECONDITION. A refusal for an unavailable leaf therefore means the call
    /// this client sent never committed, and a fresh id the SDK chose holds nothing older. This
    /// trusts the coordinator not to commit and then refuse.
    ///
    /// It cannot rule out a later run of the same request. The refusal's cause is another flow's
    /// hold on the leaf, which can clear. A copy made below the SDK, or the request replayed by an
    /// operator that received it, could then commit under the id after this lookup found no row:
    /// a copy still being prepared shows nowhere yet. So it is not `notSent`, which invites paying
    /// under a new id. The send resends under this one, so the two cannot both commit, or reports
    /// the send unknown when no resend can go out. A row on some participants would refuse the
    /// resend while proving nothing alone, so the refusal counts only with no row anywhere.
    static func refusedLeavingNoRow(_ attempt: AttemptedSend, _ survey: ParticipantSurvey) -> Bool {
        attempt.refusedForUnavailableLeaf && survey.settled && survey.rows == 0
    }

    /// A participant keeps its row when the round rolls back, marked RETURNED, and it holds one row
    /// per id, so any row under the id makes it refuse a later copy of the call. Every round needs
    /// every operator. So when every participant holds a row under the id, this send unwound or
    /// another sender's transfer, one honest participant among them proves the id can never
    /// commit; with no participant, nothing does. A participant with no row could still prepare a
    /// copy, so a rollback shown beside one stays unknown, however long ago the send failed.
    static func rollbackProvesNotSent(_ survey: ParticipantSurvey) -> Bool {
        survey.settled && survey.absent == 0 && survey.rows > 0
    }

    /// Without the coordinator, participants can confirm a commit but never prove a rollback. A
    /// participant writes a committed status only after the coordinator decided. Every
    /// participant must agree, which trusts one when it is alone.
    private static func outcome(
        fromParticipants participants: [OperatorView], attempt: AttemptedSend, identityPublicKey: Data
    ) -> FailedSendOutcome {
        var committed: [Spark_Transfer] = []
        for view in participants {
            guard case .present(let transfer) = view,
                  senderCommittedStatuses.contains(transfer.status),
                  matchAttempt(transfer, attempt, identityPublicKey: identityPublicKey) == .ours else {
                return .unknown
            }
            committed.append(transfer)
        }
        return committed.first.map { .committed($0) } ?? .unknown
    }

    // MARK: - Lookup

    /// What became of a send whose start call failed. It never throws: a lookup that cannot
    /// answer, or does not answer within `lookup.overallTimeout`, is `unknown`. `views` reads what
    /// every operator reports for the id, or nil when it cannot.
    static func outcomeOfFailedSend(
        _ attempt: AttemptedSend,
        identityPublicKey: Data,
        lookup: FailedSendLookup,
        views: @escaping @Sendable () async -> SendViews?
    ) async -> FailedSendOutcome {
        await value(within: lookup.overallTimeout) {
            await lookUpOutcome(attempt, identityPublicKey: identityPublicKey, lookup: lookup, views: views)
        } ?? .unknown
    }

    private static func lookUpOutcome(
        _ attempt: AttemptedSend,
        identityPublicKey: Data,
        lookup: FailedSendLookup,
        views: @Sendable () async -> SendViews?
    ) async -> FailedSendOutcome {
        var refusalReadOnce = false
        for round in 0..<lookup.attempts {
            if round > 0 {
                do {
                    try await Task.sleep(for: lookup.delay)
                } catch {
                    return .unknown
                }
            }
            guard let sendViews = await views() else {
                continue
            }
            let outcome = resolve(sendViews, attempt: attempt, identityPublicKey: identityPublicKey)
            switch outcome {
            case .notSent(restsOnRefusal: true) where !refusalReadOnce:
                // An earlier copy of the refused call shows no row while it prepares, and is most
                // likely still preparing right after the refusal. So the refusal stands only once
                // a later read finds nothing either.
                refusalReadOnce = true
            case .unknown:
                // A preparing transfer usually commits or unwinds within moments. An unknown
                // answer is worth asking again.
                continue
            default:
                return outcome
            }
        }
        return .unknown
    }

    /// `operation`'s result, or nil once `limit` passes first, which cancels it. It returns once
    /// the operation ends, so the operation must end on cancellation, as gRPC calls and the
    /// authenticator's waits do.
    static func value<T: Sendable>(
        within limit: Duration,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first.flatMap { $0 }
        }
    }
}
