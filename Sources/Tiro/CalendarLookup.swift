import Foundation
import EventKit

/// Laufender Kalendertermin → Titel + Teilnehmernamen (Vorschläge für Meeting-Name und
/// Sprecher). Nur lokal über EventKit: alles, was im macOS-Kalender sichtbar ist
/// (z. B. Exchange/Office 365 oder Google über Systemeinstellungen → Internetaccounts).
final class CalendarLookup: @unchecked Sendable {
    struct Match {
        let title: String
        let attendees: [String]
    }

    private let store = EKEventStore()
    /// So früh vor Terminbeginn darf man sich einwählen und bekommt trotzdem den Titel.
    private static let earlyJoin: TimeInterval = 2 * 60

    static var isAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    static var isDenied: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        return s == .denied || s == .restricted
    }

    /// Fragt beim ersten Mal die Kalender-Berechtigung an und sucht dann den Termin, in dessen
    /// Zeitraum das Meeting beginnt (Einwahl bis zu 2 min vor Beginn zählt mit). Ein Anruf
    /// kurz vor oder nach einem Termin bekommt so nicht dessen Titel. Bei überlappenden Terminen
    /// gewinnt der mit Link zur Meeting-App, dann der mit dem nächstgelegenen Beginn.
    func currentMeeting(app: MeetingApp?, at date: Date = .now) async -> Match? {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            break
        case .notDetermined:
            let granted = (try? await store.requestFullAccessToEvents()) ?? false
            Log.info(.calendar, "Kalender-Berechtigung: \(granted ? "erteilt" : "abgelehnt")")
            guard granted else { return nil }
        default:
            return nil
        }

        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-24 * 3600),
                                                 end: date.addingTimeInterval(Self.earlyJoin), calendars: nil)
        let candidates = store.events(matching: predicate).filter {
            !$0.isAllDay
                && $0.startDate <= date.addingTimeInterval(Self.earlyJoin)
                && $0.endDate > date
                && $0.status != .canceled
        }
        guard let event = candidates.max(by: { score($0, app: app, date: date) < score($1, app: app, date: date) })
        else { return nil }
        let title = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Match(title: title, attendees: Self.attendeeNames(event))
    }

    private func score(_ event: EKEvent, app: MeetingApp?, date: Date) -> Double {
        let text = [event.url?.absoluteString, event.location, event.notes]
            .compactMap { $0 }.joined(separator: " ").lowercased()
        let links = ["webex": "webex.com", "teams": "teams.microsoft", "zoom": "zoom.us"]
        var s = 0.0
        if let app, let link = links[app.id], text.contains(link) {
            s += 3
        } else if links.values.contains(where: text.contains) {
            s += 2
        }
        if event.hasAttendees { s += 1 }
        // Nähere Startzeit bevorzugen (bei überlappenden Terminen).
        s -= abs(event.startDate.timeIntervalSince(date)) / 3600
        return s
    }

    /// Namen ohne einen selbst; "Nachname, Vorname" → "Vorname Nachname"; ohne Namen aus der
    /// E-Mail ("vorname.nachname@…" → "Vorname Nachname").
    private static func attendeeNames(_ event: EKEvent) -> [String] {
        var people = event.attendees ?? []
        if let organizer = event.organizer { people.insert(organizer, at: 0) }
        var seen = Set<String>()
        var names: [String] = []
        for p in people where !p.isCurrentUser && p.participantType != .room && p.participantType != .resource {
            guard let name = displayName(p), seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        return names
    }

    private static func displayName(_ p: EKParticipant) -> String? {
        if var name = p.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, !name.contains("@") {
            let parts = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty { name = "\(parts[1]) \(parts[0])" }
            return name
        }
        let address = p.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
        guard let local = address.split(separator: "@").first, !local.isEmpty else { return nil }
        let words = local.split(whereSeparator: { ".-_".contains($0) }).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}
