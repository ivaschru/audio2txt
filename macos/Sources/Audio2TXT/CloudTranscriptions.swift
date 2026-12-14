import Foundation

// Library owns this value on the main actor. Claim a recording before the
// first suspension, including when resuming an existing upload after restart.
// A pending price is not network work and must survive switching recordings.
struct CloudTranscriptions {
    struct Quote: Equatable {
        let id: UUID
        let job: String
        let price: Int
        let dictionary: TranscriptionDictionary
    }

    private var active = Set<UUID>()
    private(set) var quotes = [UUID: Quote]()
    var hasActiveRequests: Bool { !active.isEmpty }

    mutating func begin(_ id: UUID, job: String?, confirmed: Quote?) -> Bool {
        // A button from an old view must never start another job or silently
        // upload a new file. Consume only the price actually shown for this row.
        if let confirmed {
            guard confirmed.id == id, job == confirmed.job, quotes[id] == confirmed else { return false }
        } else if let pending = quotes[id], pending.job == job {
            return false
        }
        guard active.insert(id).inserted else { return false }
        quotes[id] = nil
        return true
    }

    mutating func finish(_ id: UUID) { active.remove(id) }

    mutating func offer(_ quote: Quote) { quotes[quote.id] = quote }

    mutating func dismiss(_ quote: Quote) {
        if quotes[quote.id] == quote { quotes[quote.id] = nil }
    }
}
