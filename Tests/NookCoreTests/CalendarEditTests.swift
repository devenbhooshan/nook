import Foundation
import Testing
@testable import NookCore

/// The MCP's calendar writes: your own events with no guests change right away; anything that would email a guest
/// opens in Nook to confirm; someone else's events aren't touched.
@Suite("Calendar edits")
struct CalendarEditTests {
    static let me = "deven@warmdogo.ai"
    static let id = "\(me)/\(me)/evt1"

    /// Records what it was asked to do, and answers with `current`.
    final class FakeWriter: CalendarWriter, @unchecked Sendable {
        private let lock = NSLock()
        var current: CalendarEvent?
        var failInsert: CalendarWriteError?
        private(set) var inserted: [EventInvite] = []
        private(set) var updates: [(String, EventChange, Bool)] = []
        private(set) var deletes: [(String, Bool)] = []

        init(_ current: CalendarEvent? = nil) { self.current = current }

        var wrote: Bool { lock.withLock { !inserted.isEmpty || !updates.isEmpty || !deletes.isEmpty } }

        func insert(_ invite: EventInvite) async throws -> CreatedEvent {
            if let failInsert { throw failInsert }
            lock.withLock { inserted.append(invite) }
            return CreatedEvent(id: "\(me)/\(me)/new1", link: "https://www.google.com/calendar/event?eid=new1", meetLink: nil)
        }

        func event(_ id: String) async throws -> CalendarEvent {
            guard let current else { throw CalendarWriteError.notFound }
            return current
        }

        func update(_ id: String, _ change: EventChange, notifyGuests: Bool) async throws -> CalendarEvent {
            lock.withLock { updates.append((id, change, notifyGuests)) }
            var event = current!
            if let title = change.title { event.title = title }
            if let start = change.start { event.start = start }
            if let end = change.end { event.end = end }
            return event
        }

        func delete(_ id: String, notifyGuests: Bool) async throws {
            guard current != nil else { throw CalendarWriteError.notFound }
            lock.withLock { deletes.append((id, notifyGuests)) }
        }
    }

    static func event(guests: [String] = [], organizer: String = me) -> CalendarEvent {
        let start = ISO8601DateFormatter().date(from: "2026-11-18T13:30:00Z")!
        let people = guests.isEmpty ? [] : [CalendarEvent.Person(email: me, isOrganizer: organizer == me, isYou: true)]
            + guests.map { CalendarEvent.Person(email: $0, isOrganizer: $0 == organizer) }
        return CalendarEvent(
            id: id, account: me, title: "Gym", start: start, end: start.addingTimeInterval(3600),
            link: URL(string: "https://www.google.com/calendar/event?eid=evt1"),
            organizer: CalendarEvent.Person(email: organizer, isOrganizer: true, isYou: organizer == me), guests: people
        )
    }

    func server(_ writer: FakeWriter, opened: URLLog, scopes: [String]? = nil) throws -> MCPServer {
        let repo = try makeRepository()
        try repo.addAccount(email: Self.me, name: "Deven")
        let server = MCPServer(
            repo: repo, version: "test", isEnabled: { true }, openURL: { opened.append($0) }, makeGmail: { _ in FakeGmail() },
            attachmentCache: { AttachmentCache(root: FileManager.default.temporaryDirectory) },
            createdDrafts: CreatedDrafts(defaults: UserDefaults(suiteName: "nook-tests-\(UUID().uuidString)")!)
        )
        server.makeCalendarWriter = { _ in writer }
        server.grantedScopes = { _ in scopes }
        return server
    }

    /// Calls a tool the way a client does, returning its result and whether it was an error.
    func call(_ server: MCPServer, _ tool: String, _ arguments: [String: Any]) throws -> (result: [String: Any], text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let response = try #require(server.handle(line: line))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        let result = try #require(object["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (result["structuredContent"] as? [String: Any] ?? [:], text, result["isError"] as? Bool == true)
    }

    // MARK: create_event

    @Test func createWithNoGuestsGoesStraightOnTheCalendar() throws {
        let writer = FakeWriter(), opened = URLLog()
        let (result, text, isError) = try call(try server(writer, opened: opened), "create_event", [
            "account": Self.me, "title": "Call the bank", "start": "2026-11-18T10:00", "end": "2026-11-18T10:15", "time_zone": "Asia/Kolkata",
        ])
        #expect(!isError, "\(text)")
        #expect(result["outcome"] as? String == "created")
        #expect(result["event_id"] as? String == "\(Self.me)/\(Self.me)/new1")
        #expect((result["link"] as? String)?.contains("authuser=") == true, "opens as the right account")
        #expect(opened.urls.isEmpty, "nothing to review")
        let invite = try #require(writer.inserted.first)
        #expect(invite.guestEmails.isEmpty)
        #expect(!invite.addMeet, "no Meet link for an event with no one to meet")
    }

    @Test func createWithNoGuestsAddsMeetWhenAsked() throws {
        let writer = FakeWriter()
        _ = try call(try server(writer, opened: URLLog()), "create_event", [
            "account": Self.me, "title": "Focus", "start": "2026-11-18T10:00", "end": "2026-11-18T11:00", "add_meet": true,
        ])
        #expect(writer.inserted.first?.addMeet == true)
    }

    @Test func createWithGuestsNeverWrites() throws {
        let writer = FakeWriter(), opened = URLLog()
        let (result, _, _) = try call(try server(writer, opened: opened), "create_event", [
            "account": Self.me, "title": "Walkthrough", "start": "2026-11-18T10:00", "end": "2026-11-18T10:30", "attendees": ["greg@esri.example"],
        ])
        #expect(result["outcome"] as? String == "opened_for_review")
        #expect(result["reason"] as? String == "has_guests")
        #expect(result["google_meet"] as? Bool == true, "Meet stays on by default with guests")
        #expect(!writer.wrote)
        #expect(opened.urls.count == 1)
    }

    @Test func createWithoutPermissionOpensForReview() throws {
        let writer = FakeWriter(), opened = URLLog()
        let (result, _, _) = try call(try server(writer, opened: opened, scopes: ["https://www.googleapis.com/auth/calendar.readonly"]), "create_event", [
            "account": Self.me, "title": "Gym", "start": "2026-11-18T07:00", "end": "2026-11-18T08:00",
        ])
        #expect(result["outcome"] as? String == "opened_for_review")
        #expect(result["reason"] as? String == "needs_sign_in")
        #expect(!writer.wrote)
        #expect(opened.urls.count == 1)
    }

    @Test func aFailedCreateOpensForReviewAndSaysWhy() throws {
        let writer = FakeWriter(), opened = URLLog()
        writer.failInsert = .failed("Google Calendar said: Backend Error")
        let (result, _, isError) = try call(try server(writer, opened: opened), "create_event", [
            "account": Self.me, "title": "Gym", "start": "2026-11-18T07:00", "end": "2026-11-18T08:00",
        ])
        #expect(!isError)
        #expect(result["outcome"] as? String == "opened_for_review")
        #expect(result["reason"] as? String == "create_failed")
        #expect((result["error"] as? String)?.contains("Backend Error") == true)
        #expect(opened.urls.count == 1, "not lost: it can be added from Nook")
    }

    @Test func insertingWithNoGuestsEmailsNoOne() async throws {
        let transport = StubTransport([.init(200, #"{"id": "abc", "htmlLink": "https://calendar.google.com/event?eid=1"}"#)])
        let invite = EventInvite(
            account: Self.me, title: "Gym", start: .now, end: .now.addingTimeInterval(3600), timeZone: "Asia/Kolkata", attendees: "", addMeet: false
        )
        let made = try await GoogleCalendar(account: Self.me, transport: transport, tokens: StaticTokens()).insert(invite)
        #expect(made.id == "\(Self.me)/\(Self.me)/abc", "the same id list_events gives")
        let url = try #require(transport.recorded.first?.url?.absoluteString)
        #expect(url.contains("sendUpdates=none") && url.contains("conferenceDataVersion=0"))
        let body = try #require(try JSONSerialization.jsonObject(with: transport.recorded[0].httpBody!) as? [String: Any])
        #expect((body["attendees"] as? [Any])?.isEmpty == true)
    }

    // MARK: update_event

    @Test func updatingASoloEventGoesStraightThrough() throws {
        let writer = FakeWriter(Self.event()), opened = URLLog()
        let (result, text, isError) = try call(try server(writer, opened: opened), "update_event", [
            "account": Self.me, "event_id": Self.id, "title": "Gym (legs)", "start": "2026-11-18T20:00", "time_zone": "Asia/Kolkata",
        ])
        #expect(!isError, "\(text)")
        #expect(result["outcome"] as? String == "updated")
        #expect(result["changes"] as? [String] == ["title", "start", "end"])
        #expect(result["title"] as? String == "Gym (legs)")
        let (id, change, notify) = try #require(writer.updates.first)
        #expect(id == Self.id && !notify)
        #expect(change.notes == nil && change.attendees == nil, "only what was asked")
        #expect(change.end!.timeIntervalSince(change.start!) == 3600, "a new start alone keeps the length")
        #expect(opened.urls.isEmpty)
    }

    @Test func updatingAnEventWithGuestsOpensForReview() throws {
        let writer = FakeWriter(Self.event(guests: ["greg@esri.example"])), opened = URLLog()
        let (result, _, _) = try call(try server(writer, opened: opened), "update_event", [
            "account": Self.me, "event_id": Self.id, "title": "Walkthrough v2",
        ])
        #expect(result["outcome"] as? String == "opened_for_review")
        #expect(result["reason"] as? String == "has_guests")
        #expect(result["guests"] as? [String] == ["greg@esri.example"])
        #expect(!writer.wrote)
        let link = try #require(opened.urls.first.flatMap(NookURL.init))
        guard case let .editEvent(id, change) = link else { Issue.record("not an edit link: \(link)"); return }
        #expect(id == Self.id && change.title == "Walkthrough v2" && change.start == nil)
    }

    @Test func addingTheFirstGuestOpensForReview() throws {
        let writer = FakeWriter(Self.event()), opened = URLLog()
        let (result, _, _) = try call(try server(writer, opened: opened), "update_event", [
            "account": Self.me, "event_id": Self.id, "attendees": ["greg@esri.example"],
        ])
        #expect(result["outcome"] as? String == "opened_for_review")
        #expect(!writer.wrote)
    }

    @Test func someoneElsesEventIsRefused() throws {
        let writer = FakeWriter(Self.event(guests: ["priya@acme.dev"], organizer: "priya@acme.dev")), opened = URLLog()
        let srv = try server(writer, opened: opened)
        for (tool, extra) in [("update_event", ["title": "Mine now"]), ("delete_event", [:])] {
            let (_, text, isError) = try call(srv, tool, ["account": Self.me, "event_id": Self.id].merging(extra) { a, _ in a })
            #expect(isError, "\(tool)")
            #expect(text.contains("priya@acme.dev") && text.contains("decline"), "\(text)")
        }
        #expect(!writer.wrote)
        #expect(opened.urls.isEmpty)
    }

    @Test func anEditLinkCarriesEverythingAcross() {
        let change = EventChange(
            title: "A & B + C", start: .init(timeIntervalSince1970: 1_800_000_000), end: .init(timeIntervalSince1970: 1_800_003_600),
            timeZone: "Asia/Kolkata", notes: "", attendees: []
        )
        #expect(NookURL(NookURL.editEvent(id: Self.id, change: change).url) == .editEvent(id: Self.id, change: change))
        #expect(NookURL(NookURL.deleteEvent(id: Self.id).url) == .deleteEvent(id: Self.id))
    }

    @Test func patchingSendsOnlyTheChangeAndKeepsGuestAnswers() async throws {
        let current = #"{"id": "evt1", "attendees": [{"email": "deven@warmdogo.ai", "self": true, "responseStatus": "accepted"}, {"email": "greg@esri.example", "responseStatus": "accepted"}, {"email": "old@x.example"}, {"email": "room@resource.calendar.google.com", "resource": true}]}"#
        let patched = #"{"id": "evt1", "summary": "New", "start": {"dateTime": "2026-11-18T19:00:00+05:30"}, "end": {"dateTime": "2026-11-18T20:00:00+05:30"}, "organizer": {"email": "deven@warmdogo.ai", "self": true}}"#
        let transport = StubTransport([.init(200, current), .init(200, patched)])
        let calendar = GoogleCalendar(account: Self.me, transport: transport, tokens: StaticTokens())
        let event = try await calendar.update(Self.id, EventChange(title: "New", attendees: ["Greg@esri.example", "sam@esri.example"]), notifyGuests: true)
        #expect(event.title == "New" && event.id == Self.id)

        let patch = transport.recorded[1]
        #expect(patch.httpMethod == "PATCH")
        #expect(patch.url?.absoluteString.contains("calendars/\(Self.me)/events/evt1?sendUpdates=all") == true, "\(patch.url!)")
        let body = try #require(try JSONSerialization.jsonObject(with: patch.httpBody!) as? [String: Any])
        #expect(Set(body.keys) == ["summary", "attendees"])
        let attendees = try #require(body["attendees"] as? [[String: Any]])
        #expect(attendees.compactMap { $0["email"] as? String } == ["deven@warmdogo.ai", "greg@esri.example", "room@resource.calendar.google.com", "sam@esri.example"])
        #expect(attendees[1]["responseStatus"] as? String == "accepted", "Greg's answer stays")
    }

    // MARK: delete_event

    @Test func deletingASoloEventGoesStraightThrough() throws {
        let writer = FakeWriter(Self.event()), opened = URLLog()
        let (result, _, isError) = try call(try server(writer, opened: opened), "delete_event", ["account": Self.me, "event_id": Self.id])
        #expect(!isError)
        #expect(result["outcome"] as? String == "deleted")
        #expect(result["title"] as? String == "Gym")
        #expect(writer.deletes.first?.0 == Self.id && writer.deletes.first?.1 == false)
        #expect(opened.urls.isEmpty)
    }

    @Test func deletingAnEventWithGuestsOpensForReview() throws {
        let writer = FakeWriter(Self.event(guests: ["greg@esri.example"])), opened = URLLog()
        let (result, _, _) = try call(try server(writer, opened: opened), "delete_event", ["account": Self.me, "event_id": Self.id])
        #expect(result["outcome"] as? String == "opened_for_review")
        #expect(!writer.wrote)
        #expect(opened.urls.first.flatMap(NookURL.init) == .deleteEvent(id: Self.id))
    }

    @Test func deletingAGoneEventSaysSo() throws {
        let writer = FakeWriter(nil)
        let (result, _, isError) = try call(try server(writer, opened: URLLog()), "delete_event", ["account": Self.me, "event_id": Self.id])
        #expect(!isError)
        #expect(result["outcome"] as? String == "already_deleted")
    }

    @Test func googleSaysGoneAsNotFound() async {
        let transport = StubTransport([.init(410, #"{"error": {"code": 410, "message": "Resource has been deleted"}}"#)])
        let calendar = GoogleCalendar(account: Self.me, transport: transport, tokens: StaticTokens())
        await #expect(throws: CalendarWriteError.notFound) { try await calendar.delete(Self.id, notifyGuests: false) }
        #expect(transport.recorded.first?.httpMethod == "DELETE")
        #expect(transport.recorded.first?.url?.absoluteString.contains("sendUpdates=none") == true)
    }

    @Test func eventIdsMustBelongToTheAccount() throws {
        let (_, text, isError) = try call(try server(FakeWriter(Self.event()), opened: URLLog()), "delete_event", [
            "account": Self.me, "event_id": "someone@else.example/primary/evt1",
        ])
        #expect(isError && text.contains("event_id"))
        #expect(EventRef("a@b.c/en.indian#holiday@group.v.calendar.google.com/x1")?.calendarId == "en.indian#holiday@group.v.calendar.google.com")
    }
}
