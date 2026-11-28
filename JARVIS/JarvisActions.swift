import EventKit
import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class JarvisActions {
    struct ScheduleEvent: Identifiable {
        let id: UUID = UUID()
        let title: String
        let start: Date
        let end: Date
        let allDay: Bool

        var timeDescription: String {
            if allDay {
                return "\(start.formatted(date: .abbreviated, time: .omitted)) · All day"
            }
            return "\(start.formatted(date: .abbreviated, time: .shortened)) to \(end.formatted(date: .abbreviated, time: .shortened))"
        }
    }

    struct ReminderDraft {
        let title: String
        let date: Date?
        let listName: String
        fileprivate let listIdentifier: String
    }

    struct Activity: Identifiable {
        let id = UUID()
        let label: String
        let date = Date()
    }

    private let eventStore = EKEventStore()
    private(set) var canReadCalendar = false
    private(set) var canSaveReminders = false
    private(set) var scheduleLoaded = false
    private(set) var schedule: [ScheduleEvent] = []
    private(set) var activity: [Activity] = []
    private(set) var requestingAccess = false
    private(set) var message: String?

    func refreshAccess() {
        canReadCalendar = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        canSaveReminders = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        if !canReadCalendar {
            schedule = []
            scheduleLoaded = false
        }
    }

    func loadSchedule() async {
        guard !requestingAccess else { return }
        message = nil
        requestingAccess = true
        defer { requestingAccess = false }
        do {
            if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
                _ = try await eventStore.requestFullAccessToEvents()
            }
            refreshAccess()
            guard canReadCalendar else {
                message = "Allow Calendar access in Settings to read your schedule."
                return
            }
            schedule = upcomingEvents(limit: 20)
            scheduleLoaded = true
            log("Read upcoming schedule")
        } catch {
            refreshAccess()
            message = "Calendar access failed. Check access in Settings and try again."
        }
    }

    func scheduleContext() -> String {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return "" }
        let events = upcomingEvents(limit: 8)
        log("Prepared schedule for conversation")
        if events.isEmpty { return "No events found in the next seven days in Apple Calendar." }
        let heading = "Upcoming Apple Calendar events in \(TimeZone.current.identifier), up to eight events for the next seven days."
        let summaries = events.map { "- \($0.timeDescription) · \($0.title)" }
        return ([heading] + summaries).joined(separator: "\n")
    }

    func allowReminders() async {
        guard !requestingAccess else { return }
        message = nil
        requestingAccess = true
        defer { requestingAccess = false }
        do {
            if EKEventStore.authorizationStatus(for: .reminder) != .fullAccess {
                _ = try await eventStore.requestFullAccessToReminders()
            }
            refreshAccess()
            if !canSaveReminders {
                message = "Allow Reminders access in Settings to save a reminder."
            }
        } catch {
            refreshAccess()
            message = "Reminders access failed. Check access in Settings and try again."
        }
    }

    func reviewReminder(title: String, date: Date?) -> ReminderDraft? {
        message = nil
        refreshAccess()
        guard canSaveReminders else {
            message = "Allow Reminders access before reviewing a reminder."
            return nil
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(cleanTitle.count) else {
            message = "Enter a reminder title of up to 200 characters."
            return nil
        }
        let dueDate = date.map { Calendar.current.dateInterval(of: .minute, for: $0)?.start ?? $0 }
        if let dueDate, dueDate <= .now {
            message = "Choose a reminder time in the future."
            return nil
        }
        guard let list = eventStore.defaultCalendarForNewReminders(), list.allowsContentModifications else {
            message = "Set a writable default list in Apple Reminders."
            return nil
        }
        return ReminderDraft(title: cleanTitle, date: dueDate, listName: list.title, listIdentifier: list.calendarIdentifier)
    }

    func saveReminder(_ draft: ReminderDraft) -> Bool {
        refreshAccess()
        guard canSaveReminders, let list = eventStore.calendar(withIdentifier: draft.listIdentifier),
              list.allowedEntityTypes.contains(.reminder), list.allowsContentModifications else {
            message = "The reviewed list is unavailable. Review the reminder again before saving."
            return false
        }
        if let date = draft.date, date <= .now {
            message = "The reviewed time has passed. Choose a new time and review again."
            return false
        }

        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = draft.title
        reminder.calendar = list
        if let date = draft.date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let components = calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: date)
            reminder.startDateComponents = components
            reminder.dueDateComponents = components
            reminder.addAlarm(EKAlarm(absoluteDate: date))
        }
        do {
            try eventStore.save(reminder, commit: true)
            message = "Reminder saved to \(list.title)."
            log("Saved a confirmed reminder")
            return true
        } catch {
            message = "The reminder could not be saved to \(list.title)."
            log("Reminder save failed")
            return false
        }
    }

    private func upcomingEvents(limit: Int) -> [ScheduleEvent] {
        let start = Date.now
        let end = Calendar.current.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(604_800)
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = eventStore.events(matching: predicate).compactMap { event -> ScheduleEvent? in
            guard let eventStart = event.startDate, let eventEnd = event.endDate, eventEnd > start else { return nil }
            let title = (event.title ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return ScheduleEvent(
                title: title.isEmpty ? "Untitled event" : String(title.prefix(160)),
                start: eventStart,
                end: eventEnd,
                allDay: event.isAllDay
            )
        }
        return Array(events.sorted { $0.start < $1.start }.prefix(limit))
    }

    private func log(_ label: String) {
        activity = [Activity(label: label)] + Array(activity.prefix(19))
    }
}

struct JarvisActionsView: View {
    let actions: JarvisActions
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var title = ""
    @State private var hasDate = false
    @State private var reminderDate = Date.now.addingTimeInterval(3600)
    @State private var pendingReminder: JarvisActions.ReminderDraft?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(actions.canReadCalendar ? "Load next seven days" : "Allow Calendar access") {
                        Task { await actions.loadSchedule() }
                    }
                    .disabled(actions.requestingAccess)
                    if actions.scheduleLoaded && actions.schedule.isEmpty {
                        Text("No upcoming events in the next seven days.").foregroundStyle(.secondary)
                    }
                    ForEach(actions.schedule) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.title)
                            Text(event.timeDescription).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Schedule")
                } footer: {
                    Text("Shows accounts synced to Apple Calendar, including iCloud and Google Calendar when enabled.")
                }

                Section("Integrations") {
                    NavigationLink("Public GitHub issues") { JarvisGitHubView() }
                }

                Section("New reminder") {
                    if actions.canSaveReminders {
                        TextField("Reminder title", text: $title)
                        Toggle("Set date and time", isOn: $hasDate)
                        if hasDate {
                            DatePicker("Due", selection: $reminderDate, in: Date.now...)
                        }
                        Button("Review reminder") {
                            pendingReminder = actions.reviewReminder(title: title, date: hasDate ? reminderDate : nil)
                        }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("Allow Reminders access") {
                            Task { await actions.allowReminders() }
                        }
                        .disabled(actions.requestingAccess)
                    }
                }

                if let message = actions.message {
                    Section {
                        Text(message).foregroundStyle(.secondary)
                        if !actions.canReadCalendar || !actions.canSaveReminders,
                           let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { openURL(settingsURL) }
                        }
                    }
                }

                Section("Recent activity") {
                    if actions.activity.isEmpty {
                        Text("No activity in this session").foregroundStyle(.secondary)
                    }
                    ForEach(actions.activity) { entry in
                        LabeledContent(entry.label) {
                            Text(entry.date, style: .time).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Actions")
            .onAppear { actions.refreshAccess() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { actions.refreshAccess() }
            }
            .alert("Save reminder?", isPresented: Binding(
                get: { pendingReminder != nil },
                set: { if !$0 { pendingReminder = nil } }
            ), presenting: pendingReminder) { draft in
                Button("Save reminder") {
                    if actions.saveReminder(draft) {
                        title = ""
                        hasDate = false
                        reminderDate = .now.addingTimeInterval(3600)
                    }
                    pendingReminder = nil
                }
                Button("Cancel", role: .cancel) { pendingReminder = nil }
            } message: { draft in
                if let date = draft.date {
                    Text("\(draft.title)\n\(draft.listName)\n\(date.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("\(draft.title)\n\(draft.listName)")
                }
            }
        }
    }
}
