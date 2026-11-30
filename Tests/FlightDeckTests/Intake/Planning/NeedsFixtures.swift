import Foundation
import IntakeKit

/// A planning round's change set with human needs in it, as a checkpoint's `changeset.json`
/// carries one: two tasks, and up to three needs (a declared credential, an inferred DNS record
/// and a sign-off that blocks nothing).
enum NeedsFixtures {
    static let observedAt = Date(timeIntervalSince1970: 1_800_000_000)

    static let titles = [
        "new:api": "Wire the billing API client to the sandbox",
        "new:deploy": "Deploy the webhook receiver to staging",
    ]

    private static func task(_ id: String) -> ChangeOp {
        .createBead(NewBead(tempId: id, title: titles["new:\(id)"]!, description: "Do it."))
    }

    private static func need(_ id: String, _ title: String, _ need: Need) -> ChangeOp {
        .createBead(NewBead(tempId: id, title: title, description: "A need.", labels: need.labels, need: need))
    }

    /// `needs` is how many of the three exist: a later round adds the next.
    static func changeSet(needs count: Int = 3) -> ChangeSet {
        let needs: [(ChangeOp, [String])] = [
            (need("stripe", "Stripe sandbox API key", Need(kind: .credential, source: .declared, probe: .env("STRIPE_SANDBOX_KEY"))),
             ["api", "deploy"]),
            (need("dns", "Staging DNS record for the webhook host",
                  Need(kind: .infra, source: .inferred,
                       evidence: "The receiver is deployed behind hooks.staging.example.com, which has no record.",
                       probe: .command("dig +short hooks.staging.example.com | grep -q .", timeoutSeconds: 10))),
             ["deploy"]),
            (need("legal", "Legal sign-off on the invoice wording",
                  Need(kind: .signoff, source: .blocked, evidence: "BLOCKED: need signoff: legal has not approved the footer text.")),
             []),
        ]
        var ops = [task("api"), task("deploy")]
        for (op, blocks) in needs.prefix(count) {
            ops.append(op)
            guard case .createBead(let bead) = op else { continue }
            ops += blocks.map { .addEdge(from: .new($0), to: .new(bead.tempId), kind: .blocks) }
        }
        return ChangeSet(graphObservedAt: observedAt, ops: ops)
    }
}
