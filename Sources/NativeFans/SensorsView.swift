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
        VStack(spacing: 0) {
            HStack {
                Text("Thermal Sensors")
                    .font(.headline)
                Text("\(model.sensors.count) active")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Theme.subtleSurface, in: Capsule())
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Filter sensors…", text: $searchText)
                        .textFieldStyle(.plain)
                        .frame(width: 180)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Theme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                if groupedSensors.isEmpty {
                    Text(searchText.isEmpty ? "No temperature sensors detected." : "No sensors match \"\(searchText)\".")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(groupedSensors, id: \.0) { group, items in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label(group.rawValue, systemImage: groupIcon(group))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(items.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }

                                VStack(spacing: 0) {
                                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, sensor in
                                        sensorRow(sensor)
                                        if idx < items.count - 1 {
                                            Divider().padding(.leading, 14)
                                        }
                                    }
                                }
                                .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Theme.border, lineWidth: 1)
                                )
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .background(Theme.canvasBackground)
    }

    private func sensorRow(_ sensor: ThermalSensorReading) -> some View {
        let color = Theme.temperatureColor(sensor.celsius)
        let barFraction = min(max((sensor.celsius - 20.0) / 80.0, 0.04), 1.0)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(sensor.name)
                        .font(.subheadline.weight(sensor.isComputed ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if sensor.isComputed {
                        Text("AVG")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.14), in: Capsule())
                    }
                }
                Text(sensor.isComputed ? sensor.rawName : "\(sensor.source.rawValue.uppercased()) • \(sensor.rawName)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 12)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.14))
                    Capsule()
                        .fill(color)
                        .frame(width: geo.size.width * barFraction)
                }
            }
            .frame(width: 84, height: 5)

            Text(String(format: "%.1f °C", sensor.celsius))
                .font(.subheadline.weight(.medium).monospacedDigit())
                .frame(width: 66, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .help("\(sensor.name) (\(sensor.rawName)) — \(String(format: "%.1f °C", sensor.celsius))")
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
