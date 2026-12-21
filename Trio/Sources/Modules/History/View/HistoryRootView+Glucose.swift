import CoreData
import SwiftUI

extension History.RootView {
    var glucoseList: some View {
        List {
            HStack {
                Text("Values")
                Spacer()
                Text("Time")
            }.foregroundStyle(.secondary)

            if !glucoseStored.isEmpty {
                ForEach(glucoseStored) { glucose in
                    let manualOrTrend = glucose.isManual
                        ? String(localized: "manual entry", comment: "Accessibility: manually entered glucose")
                        : (glucose.directionEnum?.symbol ?? "--")
                    let smoothing = state.settingsManager.settings.smoothGlucose
                    let isSmoothed = glucose.primaryGlucoseKind(smoothing: smoothing) == .smoothed
                    HStack {
                        /// the primary value, smoothed when smoothing is on
                        if isSmoothed {
                            Text(Image(systemName: "sparkles")) + Text(verbatim: " ")
                                + Text(Decimal(glucose.primaryGlucose(smoothing: smoothing)).formatted(for: state.units))
                        } else {
                            Text(Decimal(glucose.glucose).formatted(for: state.units))
                        }

                        /// check for manual glucose
                        if glucose.isManual {
                            Image(systemName: "drop.fill").symbolRenderingMode(.monochrome).foregroundStyle(.red)
                        } else {
                            Text("\(glucose.directionEnum?.symbol ?? "--")")
                        }

                        /// and the CGM's raw value behind it
                        if isSmoothed {
                            (
                                Text(verbatim: "(") +
                                    Text("raw", comment: "The CGM's unsmoothed value, shown after the smoothed one") +
                                    Text(verbatim: " ") +
                                    Text(Decimal(glucose.glucose).formatted(for: state.units)) +
                                    Text(verbatim: ")")
                            ).foregroundStyle(.secondary)
                                .padding(.leading, 10)
                        }

                        Spacer()

                        Text(glucose.date ?? Date(), format: .timeOfDay)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(
                        Decimal(glucose.primaryGlucose(smoothing: smoothing)).formatted(for: state.units)
                            + ", " + manualOrTrend
                            + ", " + (glucose.date ?? Date()).formatted(.timeOfDay)
                    ))
                    .contextMenu {
                        Button(
                            "Delete",
                            systemImage: "trash.fill",
                            role: .destructive,
                            action: { requestDelete(.glucose(glucose)) }
                        ).tint(.red)
                    }
                    .swipeActions {
                        Button(
                            "Delete",
                            systemImage: "trash.fill",
                            role: .none,
                            action: { requestDelete(.glucose(glucose)) }
                        ).tint(.red)
                    }
                }
            } else {
                ContentUnavailableView(
                    String(localized: "No data."),
                    systemImage: "drop.fill"
                )
            }
        }.listRowBackground(Color.chart)
    }
}
