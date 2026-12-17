import SwiftUI

public enum TrackerScheduleRules {
    public static func validationMessage(_ slots: [TrackerScheduleTime]) -> String? {
        guard !slots.isEmpty else { return "Add at least one scheduled session." }
        guard slots.allSatisfy({ (0...23).contains($0.hour) && (0...59).contains($0.minute) }) else {
            return "Choose a valid time for every scheduled session."
        }
        let minutes = slots.map { $0.hour * 60 + $0.minute }.sorted()
        for index in minutes.indices {
            let next = index == minutes.count - 1 ? minutes[0] + 1440 : minutes[index + 1]
            if next - minutes[index] < 300 { return "Scheduled sessions must be at least 5 hours apart, including overnight." }
        }
        return nil
    }

    public static func firstAvailableTime(addingTo slots: [TrackerScheduleTime]) -> TrackerScheduleTime? {
        for minute in stride(from: 0, to: 1440, by: 1) {
            let time = TrackerScheduleTime(hour: minute / 60, minute: minute % 60)
            if validationMessage(slots + [time]) == nil { return time }
        }
        return nil
    }
}

public struct TrackerScheduleEditor: View {
    @Binding private var slots: [TrackerScheduleTime]
    private let accent: Color
    private let allowsDistinctTimes: Bool

    public init(slots: Binding<[TrackerScheduleTime]>, accent: Color, allowsDistinctTimes: Bool = false) {
        _slots = slots
        self.accent = accent
        self.allowsDistinctTimes = allowsDistinctTimes
    }

    private var validationMessage: String? {
        guard allowsDistinctTimes else { return TrackerScheduleRules.validationMessage(slots) }
        guard (1...8).contains(slots.count) else { return "Choose one to eight daily times." }
        let minutes = slots.map { $0.hour * 60 + $0.minute }
        return Set(minutes).count == slots.count ? nil : "Choose a different time on each row."
    }

    private var nextTime: TrackerScheduleTime? {
        guard allowsDistinctTimes else { return TrackerScheduleRules.firstAvailableTime(addingTo: slots) }
        guard slots.count < 8 else { return nil }
        let last = slots.last.map { $0.hour * 60 + $0.minute } ?? 540
        let used = Set(slots.map { $0.hour * 60 + $0.minute })
        for offset in 0..<1440 {
            let minute = (last + 300 + offset) % 1440
            if !used.contains(minute) { return .init(hour: minute / 60, minute: minute % 60) }
        }
        return nil
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TrackerSettingsFieldLabel("Schedule")
            ForEach(slots.indices, id: \.self) { index in
                HStack {
                    DatePicker("Scheduled time", selection: timeBinding(index), displayedComponents: .hourAndMinute)
                        .labelsHidden().datePickerStyle(.stepperField).controlSize(.small)
                        .accessibilityLabel("Scheduled time \(index + 1)")
                    Spacer()
                    Button { slots.remove(at: index) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundColor(.secondary)
                        .disabled(slots.count <= 1).help("Remove time")
                        .accessibilityLabel("Remove scheduled time \(index + 1)")
                }
            }
            Button("Add time") {
                if let nextTime { slots.append(nextTime) }
            }
            .buttonStyle(.plain).foregroundColor(accent)
            .disabled(nextTime == nil)
            if let message = validationMessage {
                Text(message).font(.system(size: 11)).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .help(allowsDistinctTimes ? "Choose up to eight distinct daily times on this Mac." : "Scheduled pings must be at least five hours apart, including overnight.")
    }

    private func timeBinding(_ index: Int) -> Binding<Date> {
        Binding(get: {
            guard slots.indices.contains(index) else { return Date() }
            // Time-only editing must not normalize away a saved time because
            // the current day happens to have a daylight-saving gap.
            return Calendar.current.date(from: DateComponents(year: 2000, month: 1, day: 15,
                hour: slots[index].hour, minute: slots[index].minute)) ?? Date()
        }, set: { date in
            guard slots.indices.contains(index) else { return }
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            slots[index] = TrackerScheduleTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
        })
    }
}
