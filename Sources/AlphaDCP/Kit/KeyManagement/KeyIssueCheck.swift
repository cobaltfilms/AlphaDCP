import Foundation

// MARK: - Will this KDM work at the booth?
//
// Three dates bound a KDM, and only one of them is the one the operator types:
//
//   * the window itself (ContentKeysNotValidBefore/After);
//   * the recipient certificate's own validity — a media block will not
//     honour keys addressed to a certificate that has lapsed, so a window
//     running past the certificate's end is a run that stops mid-booking;
//   * when the keys came from a DKDM, that DKDM's window — the distributor
//     authorised re-issue for that period, and nothing outside it.
//
// The generator signs whatever it is given. These checks are what stands
// between a typo in a date picker and a dark screen on a Friday night.

public enum KeyIssueCheck {

    public struct Finding: Equatable, Sendable {
        public enum Severity: Equatable, Sendable {
            /// The KDM would be refused, or would issue keys the source does
            /// not authorise. Generation is blocked for this recipient.
            case blocking
            /// It will work, but not for the whole window.
            case warning
        }
        public enum Reason: Equatable, Sendable {
            case windowEmpty
            case certificateExpired(on: Date)
            case certificateNotYetValid(until: Date)
            case certificateEndsDuringWindow(on: Date)
            case certificateIsAuthority
            case startsBeforeSource(sourceStart: Date)
            case endsAfterSource(sourceEnd: Date)
        }
        public var severity: Severity
        public var reason: Reason

        public init(_ severity: Severity, _ reason: Reason) {
            self.severity = severity
            self.reason = reason
        }
    }

    /// Findings about the window alone and its key source — independent of
    /// who receives it.
    public static func window(notBefore: Date, notAfter: Date,
                              sourceWindow: ClosedRange<Date>? = nil) -> [Finding] {
        var out: [Finding] = []
        if notAfter <= notBefore { out.append(Finding(.blocking, .windowEmpty)) }
        if let source = sourceWindow {
            if notBefore < source.lowerBound {
                out.append(Finding(.blocking, .startsBeforeSource(sourceStart: source.lowerBound)))
            }
            if notAfter > source.upperBound {
                out.append(Finding(.blocking, .endsAfterSource(sourceEnd: source.upperBound)))
            }
        }
        return out
    }

    /// Findings about one recipient certificate against the window.
    public static func recipient(_ certificate: CertificateInfo,
                                 notBefore: Date, notAfter: Date) -> [Finding] {
        var out: [Finding] = []
        if certificate.isCertificateAuthority {
            out.append(Finding(.blocking, .certificateIsAuthority))
        }
        if let end = certificate.notAfter {
            if end <= notBefore {
                out.append(Finding(.blocking, .certificateExpired(on: end)))
            } else if end < notAfter {
                out.append(Finding(.warning, .certificateEndsDuringWindow(on: end)))
            }
        }
        if let start = certificate.notBefore, start >= notAfter {
            out.append(Finding(.blocking, .certificateNotYetValid(until: start)))
        }
        return out
    }

    public static func isBlocking(_ findings: [Finding]) -> Bool {
        findings.contains { $0.severity == .blocking }
    }

    /// The window clamped into a DKDM's: what "fit to the DKDM" does.
    public static func clamp(notBefore: Date, notAfter: Date,
                             into source: ClosedRange<Date>) -> (Date, Date) {
        (max(notBefore, source.lowerBound), min(notAfter, source.upperBound))
    }
}
