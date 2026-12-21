import Foundation

/// Every network failure the app can show, with a bilingual message.
enum APIError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL
    case offline
    case timedOut
    case cannotConnect(String)
    /// iOS refused the request before it left the device because App Transport
    /// Security would not allow plain HTTP. Distinct from every other failure:
    /// nothing was ever sent, so the Pi is not at fault.
    case blockedByATS
    case unauthorized
    case notFound(String)
    case server(status: Int, message: String)
    case decoding(String)
    case moonraker(String)
    case unsafeOperation([String])
    /// A command left the phone and no answer came back. It may be running
    /// right now, so this is neither a success nor a failure - and it must
    /// never be "retried", because that would move the printer twice.
    case outcomeUnknown
    /// Moonraker answered; Klipper's process is not attached to it.
    case klippyDisconnected
    /// A refusal the Pi names by key, so it reads in the app's own language.
    /// `detail` is Klipper's or Moonraker's exact wording, when there is any.
    case keyed(key: String, detail: String, values: [String: String])
    case cancelled
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return L.t("error.not_configured")
        case .invalidURL:
            return L.t("error.invalid_url")
        case .offline:
            return L.t("error.offline")
        case .timedOut:
            return L.t("error.timeout")
        case .cannotConnect(let host):
            return L.t("error.cannot_connect") + " (\(host))"
        case .blockedByATS:
            return L.t("error.ats_blocked")
        case .unauthorized:
            return L.t("error.unauthorized")
        case .notFound(let what):
            return L.t("error.not_found") + (what.isEmpty ? "" : ": \(what)")
        case .server(let status, let message):
            return message.isEmpty ? "\(L.t("error.server")) (HTTP \(status))" : message
        case .decoding(let detail):
            return L.t("error.decoding") + (detail.isEmpty ? "" : ": \(detail)")
        case .moonraker(let message):
            return message.isEmpty ? L.t("error.moonraker") : message
        case .unsafeOperation(let blockers):
            return blockers.joined(separator: "\n")
        case .outcomeUnknown:
            return L.t("conn.outcome_unknown")
        case .klippyDisconnected:
            return L.t("conn.klippy_disconnected")
        case .keyed(let key, let detail, let values):
            return Self.message(key: key, detail: detail, values: values)
        case .cancelled:
            return L.t("error.cancelled")
        case .unknown(let message):
            return message.isEmpty ? L.t("error.unknown") : message
        }
    }

    /// The sentence for a keyed refusal, with `{name}` placeholders filled in.
    ///
    /// A key this build has never heard of falls back to what the Pi said
    /// rather than showing the raw key: an older app talking to a newer Pi
    /// must still be able to tell the user why something was refused.
    static func message(key: String, detail: String, values: [String: String]) -> String {
        let template = L.t(key)
        guard template != key else {
            return detail.isEmpty ? L.t("error.unknown") : detail
        }
        var text = template
        for (name, value) in values {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    /// Klipper's own words, for the "technical details" line under a message
    /// that is already in the user's language.
    var technicalDetail: String? {
        if case .keyed(let key, let detail, _) = self, !detail.isEmpty, L.t(key) != key { return detail }
        return nil
    }

    /// The key behind a keyed refusal, for callers that react to one.
    var refusalKey: String? {
        if case .keyed(let key, _, _) = self { return key }
        return nil
    }

    /// A short "what to check next" pointer, for the failures the user can
    /// actually act on. A timeout and a refused connection look identical in the
    /// UI otherwise, even though they mean very different things: nothing
    /// answered at all, versus the machine answered and turned us away.
    var troubleshootingKey: String? {
        switch self {
        case .timedOut:
            return "error.hint.timeout"
        case .cannotConnect:
            return "error.hint.cannot_connect"
        case .blockedByATS:
            return "error.hint.ats_blocked"
        case .offline:
            return "error.hint.offline"
        case .unauthorized:
            return "error.hint.unauthorized"
        case .notConfigured, .invalidURL:
            return "error.hint.not_configured"
        case .notFound, .server, .decoding, .moonraker, .unsafeOperation, .outcomeUnknown,
             .klippyDisconnected, .keyed, .cancelled, .unknown:
            return nil
        }
    }

    /// `true` when the request never reached the server, so trying a different
    /// endpoint is worthwhile. An HTTP status - even 401 or 404 - means we found
    /// the server and should keep talking to it.
    var isTransportFailure: Bool {
        switch self {
        case .offline, .timedOut, .cannotConnect, .blockedByATS, .invalidURL, .notConfigured:
            return true
        case .unauthorized, .notFound, .server, .decoding, .moonraker,
             .unsafeOperation, .outcomeUnknown, .klippyDisconnected, .keyed,
             .cancelled, .unknown:
            return false
        }
    }

    /// Whether offering a "Retry" button makes sense.
    var isRetryable: Bool {
        switch self {
        case .offline, .timedOut, .cannotConnect, .server, .moonraker, .unknown:
            return true
        // Retrying an ATS refusal just fails again: the app binary has to change.
        case .blockedByATS, .notConfigured, .invalidURL, .unauthorized, .notFound,
             .decoding, .unsafeOperation, .klippyDisconnected, .keyed, .cancelled:
            return false
        // Never. The command may still be running.
        case .outcomeUnknown:
            return false
        }
    }

    /// The same failure for something that moves, heats or restarts a machine.
    ///
    /// Refused connections and a phone with no network prove nothing was sent.
    /// Everything else - a timeout, a connection cut half way - leaves the
    /// command possibly running, and saying "failed" would invite a second tap.
    static func fromCommand(_ error: Error, host: String = "") -> APIError {
        if let apiError = error as? APIError {
            if case .server(let status, _) = apiError, status == 504 { return .outcomeUnknown }
            if case .timedOut = apiError { return .outcomeUnknown }
            return apiError
        }
        let code = (error as NSError).domain == NSURLErrorDomain ? (error as NSError).code : 0
        if code == NSURLErrorTimedOut || code == NSURLErrorNetworkConnectionLost { return .outcomeUnknown }
        return from(error, host: host)
    }

    static func from(_ error: Error, host: String = "") -> APIError {
        if let apiError = error as? APIError { return apiError }
        if error is CancellationError { return .cancelled }

        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return .unknown(error.localizedDescription)
        }
        switch nsError.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
             NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return .offline
        case NSURLErrorTimedOut:
            return .timedOut
        case NSURLErrorCancelled:
            return .cancelled
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
             NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed:
            return .cannotConnect(host)
        case NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return .blockedByATS
        default:
            return .unknown(nsError.localizedDescription)
        }
    }
}
