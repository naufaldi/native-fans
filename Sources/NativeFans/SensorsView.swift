import SwiftUI
import ThermalSensors
import FanCore

struct SensorsView: View {
    @Bindable var model: NativeFansModel
    @State private var searchText = ""

    private var groupedSensors: [(SensorGroup, [ThermalSensorReading])] {
        let filtered = searchText.isEmpty
            ? model.sensors
            : model.sensors.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
                    || $0.rawName.localizedCaseInsensitiveContains(searchText)
                    || $0.group.rawValue.localizedCaseInsensitiveContains(searchText)
            }
        let dict = Dictionary(grouping: filtered, by: \.group)
        return SensorGroup.allCases.compactMap { group in
            guard let items = dict[group], !items.isEmpty else { return nil }
            return (group, items)
        }
    }

    var body: some View {
        Group {
            if groupedSensors.isEmpty {
                if searchText.isEmpty {
                    ContentUnavailableView(
                        "No Temperature Sensors",
                        systemImage: "thermometer.medium",
                        description: Text("No temperature sensors were detected on this Mac.")
                    )
                } else {
                    ContentUnavailableView.search(text: searchText)
                }
            } else {
                List {
                    ForEach(groupedSensors, id: \.0) { group, items in
                        Section {
                            ForEach(items) { sensor in
                                sensorRow(sensor)
                            }
                        } header: {
                            HStack(alignment: .firstTextBaseline) {
                                Label(group.rawValue, systemImage: groupIcon(group))
                                Spacer()
                                Text("\(items.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "Filter sensors")
    }

    private func sensorRow(_ sensor: ThermalSensorReading) -> some View {
        let color = Theme.temperatureColor(sensor.celsius)
        let barFraction = min(max((sensor.celsius - 20.0) / 80.0, 0.04), 1.0)

        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(sensor.name)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if sensor.isComputed {
                    Text("Avg")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 12)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(color)
                        .frame(width: geo.size.width * barFraction)
                }
            }
            .frame(width: 76, height: 4)

            Text(String(format: "%.1f °C", sensor.celsius))
                .font(.body.monospacedDigit())
                .foregroundStyle(Theme.temperatureTextColor(sensor.celsius))
                .frame(width: 64, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .help("\(sensor.name) (\(sensor.source.rawValue.uppercased()): \(sensor.rawName)) — \(String(format: "%.1f °C", sensor.celsius))")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(sensor.name)
        .accessibilityValue(String(format: "%.1f degrees Celsius, %@", sensor.celsius, Theme.temperatureLevelLabel(sensor.celsius)))
    }

    private func groupIcon(_ group: SensorGroup) -> String {
        switch group {
        case .cpu: "cpu"
        case .gpu: "rectangle.3.group"
        case .soc: "memorychip"
        case .power: "bolt.fill"
        case .battery: "battery.100"
        case .storage: "internaldrive"
        case .other: "thermometer.medium"
        }
    }
}
