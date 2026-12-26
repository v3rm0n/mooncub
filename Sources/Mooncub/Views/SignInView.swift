import AppKit
import MooncubCore
import SwiftUI

@MainActor
@Observable
public final class SignInViewModel {
    public var email: String = ""
    public var password: String = ""
    public var countryCode: String = TuyaRegionRouter.defaultCountryCode()
    public var verificationCode: String = ""
    public var rememberInKeychain: Bool = true
    public var isWorking: Bool = false
    public var challenge: TuyaLoginChallenge?
    public var infoMessage: String?
    public var errorMessage: String?

    public let countries: [TuyaRegionRouter.CountryOption] = TuyaRegionRouter.sortedCountries()
    private let apiClient: TuyaAPIClient
    private let onSignedIn: (BridgeConfig, Bool) -> Void

    public init(
        apiClient: TuyaAPIClient,
        onSignedIn: @escaping (BridgeConfig, Bool) -> Void
    ) {
        self.apiClient = apiClient
        self.onSignedIn = onSignedIn
    }

    public var isInMFAStep: Bool {
        challenge != nil
    }

    public var canSubmit: Bool {
        guard !isWorking else { return false }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else { return false }
        if isInMFAStep {
            return verificationCode.count == 6 && verificationCode.allSatisfy(\.isNumber)
        }
        return true
    }

    public func reset() {
        challenge = nil
        verificationCode = ""
        infoMessage = nil
        errorMessage = nil
        isWorking = false
    }

    public func submit() {
        guard !isWorking else { return }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else { return }

        errorMessage = nil
        if let activeChallenge = challenge {
            guard verificationCode.count == 6, verificationCode.allSatisfy(\.isNumber) else {
                errorMessage = "Enter the six-digit code from your email."
                return
            }
            isWorking = true
            infoMessage = "Verifying and finding cameras…"
            let code = verificationCode
            let pwd = password
            let remember = rememberInKeychain
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let config = try await self.apiClient.verify(
                        email: trimmedEmail,
                        password: pwd,
                        code: code,
                        challenge: activeChallenge
                    )
                    self.password = ""
                    self.verificationCode = ""
                    self.challenge = nil
                    self.infoMessage = nil
                    self.isWorking = false
                    self.onSignedIn(config, remember)
                } catch {
                    self.isWorking = false
                    self.infoMessage = nil
                    self.errorMessage = TuyaAPIClient.userFacingErrorMessage(for: error)
                }
            }
        } else {
            isWorking = true
            infoMessage = "Requesting a verification code…"
            let pwd = password
            let country = countryCode
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let result = try await self.apiClient.requestCode(
                        email: trimmedEmail,
                        password: pwd,
                        country: country
                    )
                    self.challenge = result
                    self.isWorking = false
                    self.infoMessage = "Check your email for the six-digit verification code."
                } catch {
                    self.isWorking = false
                    self.infoMessage = nil
                    self.errorMessage = TuyaAPIClient.userFacingErrorMessage(for: error)
                }
            }
        }
    }
}

struct SignInView: View {
    @Bindable var model: SignInViewModel
    @FocusState private var codeFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.top, 22)
                .padding(.bottom, 12)
                .padding(.horizontal, 24)

            Form {
                Section {
                    TextField("Email", text: $model.email, prompt: Text("name@example.com"))
                        .textContentType(.username)
                        .disabled(model.isInMFAStep || model.isWorking)
                        .onSubmit {
                            if !model.isInMFAStep { model.submit() }
                        }

                    SecureField("Password", text: $model.password)
                        .textContentType(.password)
                        .disabled(model.isInMFAStep || model.isWorking)
                        .onSubmit {
                            if !model.isInMFAStep { model.submit() }
                        }

                    Picker("Account Country", selection: $model.countryCode) {
                        ForEach(model.countries) { option in
                            Text(option.displayName).tag(option.isoCode)
                        }
                    }
                    .disabled(model.isInMFAStep || model.isWorking)

                    Toggle("Keep me signed in using Keychain", isOn: $model.rememberInKeychain)
                        .disabled(model.isWorking)
                }

                if model.isInMFAStep {
                    Section("Two-Step Verification") {
                        TextField("Email Code", text: Binding(
                            get: { model.verificationCode },
                            set: { newValue in
                                let digits = newValue.filter(\.isNumber)
                                model.verificationCode = String(digits.prefix(6))
                            }
                        ), prompt: Text("6-digit code"))
                        .textContentType(.oneTimeCode)
                        .font(.body.monospacedDigit())
                        .focused($codeFieldFocused)
                        .disabled(model.isWorking)
                        .onSubmit {
                            model.submit()
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            if let errorMessage = model.errorMessage {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
            } else if let infoMessage = model.infoMessage {
                HStack(spacing: 8) {
                    if model.isWorking {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(infoMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
            }

            Divider()

            HStack {
                if model.isInMFAStep {
                    Button("Start Over") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            model.reset()
                        }
                    }
                    .disabled(model.isWorking)
                }
                Spacer()
                Button {
                    model.submit()
                } label: {
                    HStack(spacing: 6) {
                        if model.isWorking {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(model.isInMFAStep ? "Verify & Open Camera" : "Send Verification Code")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSubmit)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeInOut(duration: 0.2), value: model.isInMFAStep)
        .onChange(of: model.isInMFAStep) { _, isMFA in
            if isMFA {
                codeFieldFocused = true
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 56, height: 56)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Connect Your Monitor")
                    .font(.title2.bold())
                Text("Sign in with your Philips Avent Baby Monitor+ account.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}
