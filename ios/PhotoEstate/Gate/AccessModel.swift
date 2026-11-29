import Foundation

/// What the server said when it refused a request with 403 (`GET /api/request-access`, photo_app.py):
/// not a member yet (can ask to be let in), waiting for approval, turned off, or no Tailscale login arrived.
struct AccessInfo: Equatable {
    enum Status: String, Equatable { case unknown, pending, revoked }

    var status: Status
    var login: String
    var name: String
    var sysadmin: String
    /// False only when GET /api/request-access returned 404 (an older server that still accepts POST /api/request-access).
    var serverKnown: Bool = true

    /// Whether the app should offer the "Ask to be let in" name form.
    var canAsk: Bool { status == .unknown && (!serverKnown || !login.isEmpty) }
    var askWhom: String { sysadmin.isEmpty ? "whoever looks after this library" : sysadmin }
    private var askSentence: String { sysadmin.isEmpty ? "Whoever looks after this library" : sysadmin }

    var title: String {
        switch status {
        case .pending: "\(askSentence) will let you in"
        case .revoked: "You are not let in"
        case .unknown:
            if !canAsk { "Who is asking?" }
            else if sysadmin.isEmpty { "Ask to be let in" }
            else { "Ask \(sysadmin) to let you in" }
        }
    }

    var explanation: String {
        switch status {
        case .pending:
            let who = login.isEmpty ? "You have asked." : "You have asked, as \(login)."
            let told = sysadmin.isEmpty ? "" : " \(sysadmin) has been told: it is in their inbox."
            return "\(who)\(told) Once \(askWhom) has said yes, the library opens here."
        case .revoked:
            let whose = login.isEmpty ? "your" : "\(login)’s"
            return "\(askSentence) has turned off \(whose) way in to this library."
        case .unknown:
            if !canAsk {
                return "This library is reached through Tailscale, which says who is asking. Nothing came with this request to say who you are."
            }
            if login.isEmpty {
                return "This is a family’s photo library. You are not one of its members yet. Asking tells \(askWhom) your login and the name you give; nothing else."
            }
            return "This is a family’s photo library. You are signed in to the tailnet as \(login), who is not one of its members yet. Asking tells \(askWhom) your login and the name you give; nothing else."
        }
    }

    /// Parse `GET /api/request-access`. Returns nil when the server says the caller is already active
    /// (approved between `/api/sync` and `/api/request-access`).
    static func parse(_ json: [String: Any]) -> AccessInfo? {
        let raw = json["status"] as? String
        if raw == "active" { return nil }
        let status: Status = switch raw {
        case "pending": .pending
        case "revoked": .revoked
        default: .unknown
        }
        return AccessInfo(
            status: status,
            login: json["login"] as? String ?? "",
            name: json["name"] as? String ?? "",
            sysadmin: json["sysadmin"] as? String ?? "",
            serverKnown: true
        )
    }

    /// Fallback when an older server returns 404 to `GET /api/request-access` (`POST /api/request-access` still works).
    static let olderServer = AccessInfo(status: .unknown, login: "", name: "", sysadmin: "", serverKnown: false)

    /// Apply the status returned by `POST /api/request-access` (`{"status": "pending" | "active" | "revoked"}`).
    /// Returns nil when active (let in), or the updated AccessInfo otherwise.
    func afterRequest(status raw: String?, submittedName: String) -> AccessInfo? {
        if raw == "active" { return nil }
        var next = self
        next.status = raw == "revoked" ? .revoked : .pending
        let trimmed = submittedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { next.name = trimmed }
        return next
    }
}
