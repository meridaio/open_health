import SwiftUI
import HealthKit

private struct EditableProfile {
    var sex: String
    var age: Double
    var heightCm: Double
    var weightKg: Double
    var ringSize: Double

    init(_ profile: Profile?) {
        sex = profile?.sex ?? "M"
        age = profile?.age ?? 30
        heightCm = (profile?.height_m ?? 1.78) * 100
        weightKg = profile?.weight_kg ?? 75
        ringSize = profile?.ring_size ?? 10
    }
}

private enum ProfileStore {
    static var url: URL { DB.url.deletingLastPathComponent().appendingPathComponent("profile.json") }

    static func save(_ p: EditableProfile) throws {
        let object: [String: Any] = [
            "sex": p.sex, "age": p.age, "height_m": p.heightCm / 100,
            "weight_kg": p.weightKg, "ring_size": p.ringSize,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

private struct HealthProfile {
    var sex: String?
    var age: Double?
    var heightCm: Double?
    var weightKg: Double?
}

private enum HealthProfileImporter {
    static func load(completion: @escaping (Result<HealthProfile, Error>) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else {
            completion(.failure(NSError(domain: "open_oura", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "Apple Health is unavailable on this device."])))
            return
        }
        let store = HKHealthStore()
        let dob = HKObjectType.characteristicType(forIdentifier: .dateOfBirth)!
        let biologicalSex = HKObjectType.characteristicType(forIdentifier: .biologicalSex)!
        let height = HKObjectType.quantityType(forIdentifier: .height)!
        let mass = HKObjectType.quantityType(forIdentifier: .bodyMass)!
        let read: Set<HKObjectType> = [dob, biologicalSex, height, mass]
        store.requestAuthorization(toShare: [], read: read) { granted, error in
            if let error { DispatchQueue.main.async { completion(.failure(error)) }; return }
            guard granted else {
                let e = NSError(domain: "open_oura", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "Apple Health access was not granted."])
                DispatchQueue.main.async { completion(.failure(e)) }
                return
            }

            var result = HealthProfile()
            if let birth = try? store.dateOfBirthComponents().date {
                result.age = Double(Calendar.current.dateComponents([.year], from: birth, to: Date()).year ?? 0)
            }
            if let value = try? store.biologicalSex().biologicalSex {
                switch value {
                case .female: result.sex = "F"
                case .male: result.sex = "M"
                case .other: result.sex = "O"
                default: break
                }
            }

            let group = DispatchGroup()
            func latest(_ type: HKQuantityType, unit: HKUnit, assign: @escaping (Double) -> Void) {
                group.enter()
                let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
                let query = HKSampleQuery(sampleType: type, predicate: nil, limit: 1,
                                          sortDescriptors: [sort]) { _, samples, _ in
                    if let sample = samples?.first as? HKQuantitySample {
                        assign(sample.quantity.doubleValue(for: unit))
                    }
                    group.leave()
                }
                store.execute(query)
            }
            latest(height, unit: .meterUnit(with: .centi)) { result.heightCm = $0 }
            latest(mass, unit: .gramUnit(with: .kilo)) { result.weightKg = $0 }
            group.notify(queue: .main) { completion(.success(result)) }
        }
    }
}

struct ProfileSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var profile: EditableProfile
    @State private var importing = false
    @State private var message: String?
    @ObservedObject private var health = HealthExport.shared
    @ObservedObject private var notifications = NotificationManager.shared
    /// Display-only, so it applies immediately (like the Apple Health toggle) rather
    /// than on Save: no profile write or model refresh for a units change.
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault
    let onSaved: () -> Void

    init(profile: Profile?, onSaved: @escaping () -> Void) {
        _profile = State(initialValue: EditableProfile(profile))
        self.onSaved = onSaved
    }

    private enum WindDownMode: String, CaseIterable, Identifiable {
        case before30 = "30 min before"
        case before60 = "60 min before"
        case custom = "Custom"
        var id: String { rawValue }
    }

    private var windDownMode: Binding<WindDownMode> {
        Binding(
            get: {
                if notifications.windDownUseCustomTime { return .custom }
                return notifications.windDownOffsetMinutes == 60 ? .before60 : .before30
            },
            set: { mode in
                let cached = SummaryCache.load()
                switch mode {
                case .before30: notifications.setWindDownOffsetMinutes(30, summary: cached)
                case .before60: notifications.setWindDownOffsetMinutes(60, summary: cached)
                case .custom: notifications.setWindDownUseCustomTime(true, summary: cached)
                }
            }
        )
    }

    private var windDownCustomDate: Binding<Date> {
        Binding(
            get: {
                let start = Calendar.current.startOfDay(for: Date())
                return Calendar.current.date(byAdding: .minute, value: notifications.windDownCustomMinutes, to: start) ?? start
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                let minutes = (comps.hour ?? 22) * 60 + (comps.minute ?? 0)
                notifications.setWindDownCustomMinutes(minutes, summary: SummaryCache.load())
            }
        )
    }

    // Height/weight stay stored in cm/kg; the bindings below present them in the
    // chosen system.

    /// Total height in inches, rounded to the 0.1 in the field shows, so the ft/in
    /// split never displays "5 ft 12 in".
    private var totalInches: Double { (profile.heightCm / UnitSystem.cmPerInch * 10).rounded() / 10 }
    private var heightFeet: Binding<Double> {
        Binding(
            get: { (totalInches / 12).rounded(.down) },
            set: { ft in
                let rest = totalInches - (totalInches / 12).rounded(.down) * 12
                profile.heightCm = (max(0, ft) * 12 + rest) * UnitSystem.cmPerInch
            })
    }
    private var heightInches: Binding<Double> {
        Binding(
            get: { totalInches - (totalInches / 12).rounded(.down) * 12 },
            set: { inch in
                let feet = (totalInches / 12).rounded(.down)
                profile.heightCm = (feet * 12 + max(0, inch)) * UnitSystem.cmPerInch
            })
    }
    private var weightPounds: Binding<Double> {
        Binding(
            get: { profile.weightKg / UnitSystem.kgPerPound },
            set: { profile.weightKg = $0 * UnitSystem.kgPerPound })
    }

    /// A labeled numeric row, so the unit is visible now that it can change.
    private func unitField(_ title: String, _ value: Binding<Double>, unit: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Spacer()
            TextField(title, value: value, format: .number.precision(.fractionLength(0...1)))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 90)
            if let unit { Text(unit).foregroundStyle(Obs.ink2) }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Units", selection: $units) {
                        ForEach(UnitSystem.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Units")
                } footer: {
                    Text("Used for distance, pace, elevation, temperature, height and weight throughout the app.")
                }

                Section {
                    Picker("Biological sex", selection: $profile.sex) {
                        Text("Female").tag("F")
                        Text("Male").tag("M")
                        Text("Other").tag("O")
                    }
                    unitField("Age", $profile.age)
                    if units.isMetric {
                        unitField("Height", $profile.heightCm, unit: "cm")
                        unitField("Weight", $profile.weightKg, unit: "kg")
                    } else {
                        HStack(spacing: 6) {
                            Text("Height")
                            Spacer()
                            TextField("ft", value: heightFeet, format: .number.precision(.fractionLength(0)))
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 44)
                            Text("ft").foregroundStyle(Obs.ink2)
                            TextField("in", value: heightInches, format: .number.precision(.fractionLength(0...1)))
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 52)
                            Text("in").foregroundStyle(Obs.ink2)
                        }
                        unitField("Weight", weightPounds, unit: "lb")
                    }
                    unitField("Ring size", $profile.ringSize)
                } header: {
                    Text("Your data")
                } footer: {
                    Text("Stored only on this iPhone and used by the fitness and calorie calculations.")
                }

                Section {
                    Button {
                        importing = true; message = nil
                        HealthProfileImporter.load { result in
                            importing = false
                            switch result {
                            case .success(let health):
                                if let v = health.sex { profile.sex = v }
                                if let v = health.age, v > 0 { profile.age = v }
                                if let v = health.heightCm { profile.heightCm = v }
                                if let v = health.weightKg { profile.weightKg = v }
                                message = "Imported available values from Apple Health."
                            case .failure(let error): message = error.localizedDescription
                            }
                        }
                    } label: {
                        HStack {
                            Label("Import from Apple Health", systemImage: "heart.text.square")
                            Spacer()
                            if importing { ProgressView() }
                        }
                    }
                    .disabled(importing)
                    if let message { Text(message).font(.footnote).foregroundStyle(Obs.ink2) }
                }

                Section {
                    Toggle("Write ring data to Apple Health", isOn: Binding(
                        get: { health.enabled },
                        set: { health.setEnabled($0, summary: SummaryCache.load()) }
                    ))
                    if !health.status.isEmpty {
                        Text(health.status).font(.footnote).foregroundStyle(Obs.ink2)
                    }
                    if health.enabled {
                        Button("Remove Tracen samples from Health") {
                            health.removeExportedSamples()
                        }
                        .foregroundStyle(Obs.bad)
                    }
                } header: {
                    Text("Apple Health")
                } footer: {
                    Text("Exports sleep stages, heart rate, HRV, resting HR, steps, active calories, and distance. Data stays on this iPhone.")
                }

                Section {
                    Toggle("Pre-bedtime battery alert", isOn: Binding(
                        get: { notifications.lowBatteryEnabled },
                        set: { notifications.setLowBatteryEnabled($0, summary: SummaryCache.load()) }
                    ))
                    if notifications.lowBatteryEnabled {
                        Picker("Low battery threshold", selection: Binding(
                            get: { notifications.lowBatteryThreshold },
                            set: { notifications.setLowBatteryThreshold($0, summary: SummaryCache.load()) }
                        )) {
                            ForEach(NotificationPreferences.batteryThresholdChoices, id: \.self) { pct in
                                Text("\(pct)%").tag(pct)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Toggle("Bedtime wind-down reminder", isOn: Binding(
                        get: { notifications.windDownEnabled },
                        set: { notifications.setWindDownEnabled($0, summary: SummaryCache.load()) }
                    ))
                    if notifications.windDownEnabled {
                        Picker("Wind-down timing", selection: windDownMode) {
                            ForEach(WindDownMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        if notifications.windDownUseCustomTime {
                            DatePicker("Reminder time", selection: windDownCustomDate, displayedComponents: .hourAndMinute)
                        }
                    }

                    Toggle("Symptom Radar alert", isOn: Binding(
                        get: { notifications.symptomAlertEnabled },
                        set: { notifications.setSymptomAlertEnabled($0, summary: SummaryCache.load()) }
                    ))

                    if !notifications.status.isEmpty {
                        Text(notifications.status).font(.footnote).foregroundStyle(Obs.ink2)
                    }
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("All alerts are local and off by default. Battery alerts fire 90 minutes before your typical bedtime (or 21:00) and cancel automatically once your ring charges above the threshold.")
                }
            }
            .onChange(of: units) { _, newUnits in
                if let cached = SummaryCache.load() {
                    WidgetSync.refresh(summary: cached, units: newUnits)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Obs.canvas.ignoresSafeArea())
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try ProfileStore.save(profile)
                            onSaved()
                            dismiss()
                        } catch { message = "Could not save: \(error.localizedDescription)" }
                    }
                }
            }
        }
    }
}
