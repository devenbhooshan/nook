import Foundation

/// What an edit changes on an event. A field left nil stays as it is.
public struct EventChange: Equatable, Sendable {
    public var title: String?
    public var start: Date?
    public var end: Date?
    /// An IANA name: the zone the new times are given to Google in.
    public var timeZone: String?
    public var notes: String?
    /// The whole new guest list, when it changes.
    public var attendees: [String]?

    public init(
        title: String? = nil, start: Date? = nil, end: Date? = nil, timeZone: String? = nil, notes: String? = nil, attendees: [String]? = nil
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.timeZone = timeZone
        self.notes = notes
        self.attendees = attendees
    }

    public var isEmpty: Bool { self == EventChange(timeZone: timeZone) }

    /// The names of the fields it changes, as the MCP tools call them.
    public var fieldNames: [String] {
        [("title", title != nil), ("start", start != nil), ("end", end != nil), ("description", notes != nil), ("attendees", attendees != nil)]
            .filter(\.1).map(\.0)
    }

    /// The guests the event has once this is applied: everyone but you.
    public func guests(after event: CalendarEvent) -> [String] {
        if let attendees { return attendees.filter { $0.lowercased() != event.account.lowercased() } }
        return event.guests.filter { !$0.isYou }.map(\.email)
    }
}

/// An event's id, as list_events gives it: `account/calendar/event`. Calendar ids can hold "/", event ids can't.
public struct EventRef: Equatable, Sendable {
    public var account: String
    public var calendarId: String
    public var eventId: String

    public init?(_ id: String) {
        guard let first = id.firstIndex(of: "/"), let last = id.lastIndex(of: "/"), first < last else { return nil }
        account = String(id[..<first])
        calendarId = String(id[id.index(after: first)..<last])
        eventId = String(id[id.index(after: last)...])
        guard !account.isEmpty, !calendarId.isEmpty, !eventId.isEmpty else { return nil }
    }

    /// `calendars/<calendar>/events/<event>`, each part encoded as one path segment.
    var path: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~@"))
        func encode(_ part: String) -> String { part.addingPercentEncoding(withAllowedCharacters: allowed) ?? part }
        return "calendars/\(encode(calendarId))/events/\(encode(eventId))"
    }
}

extension CalendarEvent {
    /// Guests other than you. Google emails these when the event changes.
    public var otherGuests: [Person] { guests.filter { !$0.isYou } }

    /// Whether the account organizes it, and so may change or delete it for everyone.
    public var isYours: Bool { organizer.map(\.isYou) ?? true }
}

extension GoogleCalendar {
    public func event(_ id: String) async throws -> CalendarEvent {
        guard let ref = EventRef(id) else { throw CalendarWriteError.notFound }
        let data = try await calendarCall("GET", ref.path, query: [], body: nil)
        let raw = try JSONDecoder().decode(Event.self, from: data)
        guard let event = Self.event(from: raw, calendar: CalendarList.Entry(id: ref.calendarId), account: ref.account) else {
            throw CalendarWriteError.notFound
        }
        return event
    }

    /// Changes only the fields `change` names. A new guest list keeps the answers of guests who stay, and you, and any rooms.
    public func update(_ id: String, _ change: EventChange, notifyGuests: Bool) async throws -> CalendarEvent {
        guard let ref = EventRef(id) else { throw CalendarWriteError.notFound }
        var body: [String: Any] = [:]
        if let title = change.title { body["summary"] = title }
        if let notes = change.notes { body["description"] = notes }
        let zone = change.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        if let start = change.start { body["start"] = ["dateTime": EventInvite.string(start, in: zone), "timeZone": zone.identifier] }
        if let end = change.end { body["end"] = ["dateTime": EventInvite.string(end, in: zone), "timeZone": zone.identifier] }
        if let attendees = change.attendees {
            let current = try await calendarCall("GET", ref.path, query: [], body: nil)
            let existing = ((try JSONSerialization.jsonObject(with: current) as? [String: Any])?["attendees"] as? [[String: Any]]) ?? []
            body["attendees"] = Self.guestList(existing: existing, wanted: attendees)
        }
        let data = try await calendarCall(
            "PATCH", ref.path, query: [URLQueryItem(name: "sendUpdates", value: notifyGuests ? "all" : "none")],
            body: try JSONSerialization.data(withJSONObject: body)
        )
        let raw = try JSONDecoder().decode(Event.self, from: data)
        guard let event = Self.event(from: raw, calendar: CalendarList.Entry(id: ref.calendarId), account: ref.account) else {
            throw CalendarWriteError.notFound
        }
        return event
    }

    public func delete(_ id: String, notifyGuests: Bool) async throws {
        guard let ref = EventRef(id) else { throw CalendarWriteError.notFound }
        _ = try await calendarCall("DELETE", ref.path, query: [URLQueryItem(name: "sendUpdates", value: notifyGuests ? "all" : "none")], body: nil)
    }

    static func guestList(existing: [[String: Any]], wanted: [String]) -> [[String: Any]] {
        let wantedSet = Set(wanted.map { $0.lowercased() })
        var kept = existing.filter { entry in
            entry["self"] as? Bool == true || entry["resource"] as? Bool == true
                || (entry["email"] as? String).map { wantedSet.contains($0.lowercased()) } == true
        }
        let have = Set(kept.compactMap { ($0["email"] as? String)?.lowercased() })
        var added = Set<String>()
        for email in wanted where !have.contains(email.lowercased()) && added.insert(email.lowercased()).inserted {
            kept.append(["email": email])
        }
        return kept
    }

    /// `send`, with Google's errors read as what an edit can do about them.
    private func calendarCall(_ method: String, _ path: String, query: [URLQueryItem], body: Data?) async throws -> Data {
        do {
            return try await send(method, path, query: query, body: body)
        } catch PeopleError.needsPermission {
            throw CalendarWriteError.needsPermission
        } catch let PeopleError.http(status, message) {
            throw status == 404 || status == 410 ? CalendarWriteError.notFound : CalendarWriteError.failed("Google Calendar said: \(message)")
        } catch PeopleError.apiDisabled {
            throw CalendarWriteError.failed("The Google Calendar API is turned off for Nook's Google client.")
        }
    }
}

// MARK: - MCP: update_event and delete_event

extension MCPServer {
    /// Reads the event, then changes it right away when it's yours with no guests, or opens it in Nook to confirm
    /// when guests would be emailed. Someone else's event is refused.
    func updateEvent(_ arguments: [String: Any]) throws -> [String: Any] {
        let (account, id) = try eventArguments(arguments)
        let zoneName = arguments["time_zone"] as? String ?? TimeZone.current.identifier
        guard let zone = TimeZone(identifier: zoneName) else {
            throw RPCError.invalidParams("Unknown time_zone \(zoneName). Use an IANA name such as Asia/Kolkata or America/Los_Angeles.")
        }
        func time(_ key: String) throws -> Date? {
            guard let text = arguments[key] as? String else { return nil }
            guard let date = EventInvite.date(text, in: zone) else { throw RPCError.invalidParams("`\(key)` must look like 2026-11-18T19:00 (in time_zone).") }
            return date
        }
        var change = EventChange(
            title: arguments["title"] as? String, start: try time("start"), end: try time("end"), timeZone: zone.identifier,
            notes: arguments["description"] as? String
        )
        if let title = change.title, title.trimmingCharacters(in: .whitespaces).isEmpty { throw RPCError.invalidParams("`title` can't be empty.") }
        if let list = arguments["attendees"] as? [String] {
            change.attendees = list.flatMap { Addresses.parseList($0).map(\.email) }.filter { !$0.isEmpty }
            guard change.attendees!.count >= list.filter({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }).count else {
                throw RPCError.invalidParams("Couldn't read every address in `attendees`.")
            }
        }
        guard !change.isEmpty else { throw RPCError.invalidParams("Nothing to change: give title, start, end, description or attendees.") }
        if let refused = missingEventPermission(account) { return refused }

        let writer = try makeCalendarWriter(account)
        guard let event = try readEvent(id, with: writer) else { throw Self.goneError(account) }
        // A new start alone moves the event, keeping its length.
        if let start = change.start, change.end == nil { change.end = start.addingTimeInterval(event.end.timeIntervalSince(event.start)) }
        guard (change.end ?? event.end) > (change.start ?? event.start) else { throw RPCError.invalidParams("`end` must be after `start`.") }
        try refuseUnlessYours(event)

        let guestsBefore = event.otherGuests.map(\.email)
        let guestsAfter = change.guests(after: event)
        if !guestsBefore.isEmpty || !guestsAfter.isEmpty {
            openURL(NookURL.editEvent(id: id, change: change).url)
            let emailed = Array(Set(guestsBefore + guestsAfter)).sorted()
            return [
                "outcome": "opened_for_review",
                "reason": "has_guests",
                "status": "The change is open in Nook for the user to confirm. Nothing has changed yet: the event is updated, and \(emailed.count == 1 ? "its guest" : "its \(emailed.count) guests") emailed, only when the user presses Send Update.",
                "event_id": id,
                "account": account,
                "changes": change.fieldNames,
                "guests": emailed,
            ]
        }
        do {
            let updated = try wait { try await writer.update(id, change, notifyGuests: false) }
            return [
                "outcome": "updated",
                "status": "Updated on \(account)'s calendar. No one was emailed: the event has no guests.",
                "changes": change.fieldNames,
            ].merging(Self.eventSummary(updated, zone: zone)) { a, _ in a }
        } catch CalendarWriteError.notFound {
            throw Self.goneError(account)
        }
    }

    func deleteEvent(_ arguments: [String: Any]) throws -> [String: Any] {
        let (account, id) = try eventArguments(arguments)
        if let refused = missingEventPermission(account) { return refused }
        let writer = try makeCalendarWriter(account)
        guard let event = try readEvent(id, with: writer) else {
            return ["outcome": "already_deleted", "status": "That event isn't on \(account)'s calendar: it was already deleted. Nothing was changed.", "event_id": id]
        }
        try refuseUnlessYours(event)
        let zone = TimeZone.current
        let guests = event.otherGuests.map(\.email)
        if !guests.isEmpty {
            openURL(NookURL.deleteEvent(id: id).url)
            return [
                "outcome": "opened_for_review",
                "reason": "has_guests",
                "status": "The deletion is open in Nook for the user to confirm. Nothing has changed yet: the event is deleted, and its guests told, only when the user presses Delete and Notify Guests.",
                "guests": guests,
            ].merging(Self.eventSummary(event, zone: zone)) { a, _ in a }
        }
        do {
            try wait { try await writer.delete(id, notifyGuests: false) }
        } catch CalendarWriteError.notFound {
            return ["outcome": "already_deleted", "status": "That event was already deleted. Nothing was changed.", "event_id": id]
        }
        var result = Self.eventSummary(event, zone: zone)
        result["link"] = nil
        return result.merging([
            "outcome": "deleted",
            "status": "Deleted from \(account)'s calendar. No one was emailed: the event had no guests. It stays in Google Calendar's trash for 30 days.",
        ]) { _, b in b }
    }

    private func eventArguments(_ arguments: [String: Any]) throws -> (String, String) {
        guard let account = arguments["account"] as? String, repo.accounts().contains(where: { $0.email == account }) else {
            throw RPCError.invalidParams("`account` must be one of Nook's accounts: \(repo.accounts().map(\.email).joined(separator: ", ")).")
        }
        guard let id = arguments["event_id"] as? String, let ref = EventRef(id), ref.account == account else {
            throw RPCError.invalidParams("`event_id` must be an id from list_events for \(account), like \(account)/primary/abc123.")
        }
        return (account, id)
    }

    /// A result saying the account must sign in again, when Nook knows it can't change events yet.
    private func missingEventPermission(_ account: String) -> [String: Any]? {
        guard let scopes = grantedScopes(account), !scopes.contains(GoogleOAuth.calendarEventsScope) else { return nil }
        return [
            "outcome": "needs_sign_in",
            "needs_sign_in": true,
            "account": account,
            "status": "Nothing was changed: \(account) hasn't allowed Nook to change calendar events. Tell the user: in Nook → Settings → Accounts, click Sign in again, choose \(account) and tick the Calendar boxes on Google's screen.",
        ]
    }

    /// The event as Google has it now, or nil when it's gone.
    private func readEvent(_ id: String, with writer: CalendarWriter) throws -> CalendarEvent? {
        do {
            return try wait { try await writer.event(id) }
        } catch CalendarWriteError.notFound {
            return nil
        }
    }

    private static func goneError(_ account: String) -> RPCError {
        .invalidParams("That event isn't on \(account)'s calendar anymore. Get a current event_id from list_events.")
    }

    private func refuseUnlessYours(_ event: CalendarEvent) throws {
        guard event.isYours else {
            let organizer = event.organizer.map { $0.name.map { "\($0) (\(event.organizer!.email))" } ?? $0.email } ?? "someone else"
            throw RPCError.invalidParams("Not changed: \(organizer) organizes \"\(event.title)\", so only they can change or delete it. The user can decline it in Google Calendar instead.")
        }
    }

    static func eventSummary(_ event: CalendarEvent, zone: TimeZone) -> [String: Any] {
        [
            "event_id": event.id,
            "account": event.account,
            "title": event.title,
            "start": EventInvite.string(event.start, in: zone),
            "end": EventInvite.string(event.end, in: zone),
            "time_zone": zone.identifier,
            "guests": event.otherGuests.map(\.email),
            "link": event.googleCalendarURL?.absoluteString ?? NSNull(),
        ]
    }

    static let updateEventTool: [String: Any] = [
        "name": "update_event",
        "title": "Change a calendar event",
        "description": """
        Changes an event the user organizes: title, times, description or guests. Only the fields given change. With no \
        guests before or after, the change is made right away and nothing is emailed. With guests, it opens in Nook and \
        nothing changes until the user presses Send Update, since Google emails the guests. Events someone else organizes \
        can't be changed. For a repeating event, event_id is one occurrence and only that one changes. The result's \
        `outcome` says what happened: updated, opened_for_review or needs_sign_in.
        """,
        "inputSchema": [
            "type": "object",
            "properties": [
                "account": ["type": "string"],
                "event_id": ["type": "string", "description": "From list_events or create_event."],
                "title": ["type": "string"],
                "start": ["type": "string", "description": "Like 2026-11-18T19:00, in time_zone. Alone, it moves the event and keeps its length."],
                "end": ["type": "string", "description": "Like 2026-11-18T19:30, in time_zone."],
                "time_zone": ["type": "string", "description": "IANA name for start and end. Defaults to this Mac's."],
                "description": ["type": "string", "description": "Replaces the notes on the event."],
                "attendees": ["type": "array", "items": ["type": "string"], "description": "The whole new guest list. Guests who stay keep their answers."],
            ],
            "required": ["account", "event_id"],
        ],
        "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": true],
    ]

    static let deleteEventTool: [String: Any] = [
        "name": "delete_event",
        "title": "Delete a calendar event",
        "description": """
        Deletes an event the user organizes. With no guests, it's deleted right away and nothing is emailed (it stays in \
        Google Calendar's trash for 30 days). With guests, it opens in Nook and nothing changes until the user presses \
        Delete and Notify Guests. Events someone else organizes can't be deleted; the user can decline them in Google \
        Calendar. For a repeating event, only the occurrence named by event_id goes. The result's `outcome` says what \
        happened: deleted, already_deleted, opened_for_review or needs_sign_in.
        """,
        "inputSchema": [
            "type": "object",
            "properties": [
                "account": ["type": "string"],
                "event_id": ["type": "string", "description": "From list_events or create_event."],
            ],
            "required": ["account", "event_id"],
        ],
        "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": true],
    ]
}
