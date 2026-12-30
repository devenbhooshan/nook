import NookCore
import SwiftUI

/// A change or deletion an assistant asked for on an event with guests. Nothing changes, and no guest is emailed,
/// until you press Send Update or Delete and Notify Guests.
struct EventReviewView: View {
    @EnvironmentObject private var store: AppStore
    let review: EventReview

    private var event: CalendarEvent { review.event }
    private var isDelete: Bool { review.change == nil }
    private var zone: TimeZone { review.change?.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(isDelete ? "Delete event" : "Change event", systemImage: isDelete ? "calendar.badge.minus" : "calendar.badge.clock")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                HStack(spacing: 6) {
                    if let account = store.accounts.first(where: { $0.email == event.account }) {
                        AccountDot(colorIndex: account.colorIndex)
                    }
                    Text(event.account)
                }
                .font(.system(size: 12.5))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(.primary.opacity(0.05), in: Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Form {
                if let change = review.change {
                    row("Title", event.title, change.title)
                    row("Starts", time(event.start), change.start.map(time))
                    row("Ends", time(event.end), change.end.map(time))
                    row("Guests", guestList(event.otherGuests.map(\.email)), change.attendees.map { _ in guestList(change.guests(after: event)) })
                    if let notes = change.notes {
                        row("Notes", event.notes ?? "None", notes.isEmpty ? "None" : notes)
                    }
                } else {
                    LabeledContent("Title", value: event.title)
                    LabeledContent("When", value: "\(time(event.start)) – \(event.end.formatted(.dateTime.hour().minute()))")
                    LabeledContent("Guests", value: guestList(event.otherGuests.map(\.email)))
                }
            }
            .formStyle(.grouped)

            HStack(spacing: 10) {
                Text(footnote)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel") { store.eventReview = nil }
                    .keyboardShortcut(.cancelAction)
                Button(role: isDelete ? .destructive : nil) {
                    store.confirmEventReview(review)
                } label: {
                    HStack(spacing: 6) {
                        Text(isDelete ? "Delete and Notify Guests" : "Send Update")
                        Text("⌘↵").font(.system(size: 11)).opacity(0.7)
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .tint(isDelete ? .red : nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .overlay(alignment: .top) { Divider().opacity(0.5) }
        }
        .frame(width: 560)
    }

    private var footnote: String {
        if isDelete { return "Google tells the guests it’s cancelled" }
        return "Google emails the guests the change when you send"
    }

    /// A field as it is, and what it becomes when it changes.
    @ViewBuilder
    private func row(_ label: String, _ now: String, _ new: String?) -> some View {
        LabeledContent(label) {
            if let new, new != now {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(now).strikethrough().foregroundStyle(.secondary)
                    Text(new).fontWeight(.medium)
                }
                .multilineTextAlignment(.trailing)
            } else {
                Text(now).foregroundStyle(.secondary)
            }
        }
    }

    private func time(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()
        style.timeZone = zone
        return date.formatted(style)
    }

    private func guestList(_ emails: [String]) -> String {
        emails.isEmpty ? "None" : emails.joined(separator: ", ")
    }
}
