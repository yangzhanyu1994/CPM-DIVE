import SwiftUI
import CPMDiveCore
import CPMDiveRuntime

struct ConfirmationSettingsModel {
    let store: any ConfirmationPreferencesStore
    private(set) var preferences = ConfirmationPreferences.default

    mutating func load() {
        preferences = store.load()
    }

    mutating func set(_ enabled: Bool, for category: ConfirmationCategory) {
        if enabled {
            preferences.asksBefore.insert(category)
        } else {
            preferences.asksBefore.remove(category)
        }
        store.save(preferences)
    }

    mutating func setConfirmOnlyDeleteAndPayment(_ enabled: Bool) {
        preferences.confirmOnlyDeleteAndPayment = enabled
        if enabled {
            preferences.asksBefore = [.payOrBuy, .deletePermanently, .deleteRecoverably]
        }
        store.save(preferences)
    }

    mutating func restore() {
        preferences = .default
        store.save(preferences)
    }
}

struct ConfirmationSettingsView: View {
    private typealias Strings = ConfirmationPreferencesStrings
    let locale: OnboardingLocale
    @State private var model: ConfirmationSettingsModel
    @Environment(\.colorSchemeContrast) private var contrast

    init(locale: OnboardingLocale, store: any ConfirmationPreferencesStore = UserDefaultsConfirmationPreferencesStore()) {
        self.locale = locale
        _model = State(initialValue: ConfirmationSettingsModel(store: store))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(Strings.sectionTitle(locale: locale)).font(.headline)
                    Spacer()
                    Button(Strings.restore(locale: locale)) { model.restore() }
                        .buttonStyle(SetupButtonStyle())
                        .disabled(model.preferences == .default)
                }
                onlyDeleteAndPaymentRow()
                ForEach(ConfirmationCategory.allCases, id: \.self) { category in
                    row(category)
                        .opacity(model.preferences.confirmOnlyDeleteAndPayment ? 0.55 : 1)
                }
                Text(Strings.sectionFooter(locale: locale)).font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Label(Strings.blockedTitle(locale: locale), systemImage: "lock.fill").font(.headline)
                Text(Strings.blockedDetails(locale: locale)).font(.callout)
                Text(Strings.blockedFooter(locale: locale)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { model.load() }
    }

    private func onlyDeleteAndPaymentRow() -> some View {
        let title = Strings.onlyDeleteAndPaymentTitle(locale: locale)
        let detail = Strings.onlyDeleteAndPaymentDetail(locale: locale)
        let selected = model.preferences.confirmOnlyDeleteAndPayment
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
            Spacer(minLength: 10)
            Toggle(title, isOn: Binding(
                get: { model.preferences.confirmOnlyDeleteAndPayment },
                set: { model.setConfirmOnlyDeleteAndPayment($0) }
            ))
            .toggleStyle(SetupSwitch())
            .fixedSize()
            .accessibilityLabel(title)
            .accessibilityHint(Text(detail))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.primary.opacity(selected ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12).strokeBorder(
                selected ? Color.setupAccent : .primary.opacity(contrast == .increased ? 0.5 : 0.09),
                lineWidth: selected ? 2 : 1
            )
        )
    }

    private func row(_ category: ConfirmationCategory) -> some View {
        let title = Strings.title(category, locale: locale)
        let example = Strings.example(category, locale: locale)
        let selected = model.preferences.asks(before: category)
        let ask = Strings.ask(locale: locale)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(example).font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
            Spacer(minLength: 10)
            Toggle(ask, isOn: Binding(
                get: { model.preferences.asks(before: category) },
                set: { model.set($0, for: category) }
            ))
            .toggleStyle(SetupSwitch())
            .fixedSize()
            .accessibilityLabel("\(title), \(ask)")
            .accessibilityHint(Text(example))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.primary.opacity(selected ? 0.075 : 0.04), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12).strokeBorder(
                selected ? Color.setupAccent : .primary.opacity(contrast == .increased ? 0.5 : 0.09),
                lineWidth: selected ? 2 : 1
            )
        )
    }
}
