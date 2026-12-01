import Foundation
import Testing
@testable import Relay

@MainActor
struct OnboardingPrimaryReadinessTests {
    @Test func installedPackageAloneDoesNotMarkAnyProviderChecked() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let package = try writePackage(in: directory, name: "catalog.litertlm")
        let readiness = OnboardingPrimaryReadiness(configuration: package, checked: false, catalogPackages: [package])

        #expect(readiness.activeProvider == nil)
        #expect(!readiness.isCheckedPackage(package))
        for provider in OnboardingProviderChoice.allCases {
            #expect(readiness.accessibilityValue(for: provider) == "Not active for workspace actions")
        }
    }

    @Test func checkedCatalogPackageMarksOnlyOnThisMac() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let package = try writePackage(in: directory, name: "catalog.litertlm")
        let readiness = OnboardingPrimaryReadiness(configuration: package, checked: true, catalogPackages: [package])

        #expect(readiness.activeProvider == .onDeviceGemma)
        #expect(readiness.isCheckedPackage(package))
        #expect(readiness.accessibilityValue(for: .onDeviceGemma) == "Checked and active for workspace actions")
        #expect(readiness.accessibilityValue(for: .customLiteRT) == "Not active for workspace actions")
    }

    @Test func sameFilenameAndDisplayNameDoNotTurnCustomImportIntoCatalogPackage() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try writePackage(in: directory.appending(path: "catalog"), name: "gemma.litertlm")
        let imported = try writePackage(in: directory.appending(path: "import"), name: "gemma.litertlm")
        #expect(catalog.model == imported.model)
        let readiness = OnboardingPrimaryReadiness(configuration: imported, checked: true, catalogPackages: [catalog])

        #expect(readiness.activeProvider == .customLiteRT)
        #expect(readiness.isCheckedPackage(imported))
        #expect(!readiness.isCheckedPackage(catalog))
    }

    @Test func catalogAliasesRetainActualPackageIdentity() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try writePackage(in: directory, name: "catalog.litertlm")
        let source = URL(fileURLWithPath: catalog.modelPath)
        let symbolic = directory.appending(path: "renamed-symbolic.litertlm")
        let hard = directory.appending(path: "renamed-hard.litertlm")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: source)
        try FileManager.default.linkItem(at: source, to: hard)

        for alias in [symbolic, hard] {
            let configuration = ModelConfiguration(modelPath: alias.path, computeBackend: "gpu", model: "Different display name")
            let readiness = OnboardingPrimaryReadiness(configuration: configuration, checked: true, catalogPackages: [catalog])
            #expect(readiness.activeProvider == .onDeviceGemma)
            #expect(readiness.isCheckedPackage(catalog))
            #expect(readiness.accessibilityValue(for: .customLiteRT) == "Not active for workspace actions")
        }
    }

    @Test func checkedWorkspaceProviderWinsOverDormantLocalPackage() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let package = try writePackage(in: directory, name: "catalog.litertlm")
        let server = ModelConfiguration(backend: .lmStudio, modelPath: package.modelPath,
            lmStudio: try .init(endpoint: LMStudioEndpoint(port: 1234), modelID: "synthetic-primary"))
        let openRouter = ModelConfiguration(backend: .openRouter, modelPath: package.modelPath,
            openRouter: try .init(modelID: "synthetic/primary", uploadsApproved: true))
        let providers: [(ModelConfiguration, OnboardingProviderChoice)] = [
            (server, .lmStudio), (openRouter, .openRouter),
            (.init(backend: .codexCLI), .chatGPTCodex), (.init(backend: .claudeCLI), .claudeCLI)
        ]
        for (configuration, expected) in providers {
            let readiness = OnboardingPrimaryReadiness(configuration: configuration, checked: true, catalogPackages: [package])
            #expect(readiness.activeProvider == expected)
            #expect(!readiness.isCheckedPackage(package))
            #expect(readiness.accessibilityValue(for: .onDeviceGemma) == "Not active for workspace actions")
        }
    }

    @Test func incompleteOrUnrepresentedProviderDoesNotMarkADifferentTabChecked() throws {
        let incomplete = OnboardingPrimaryReadiness(configuration: .init(backend: .lmStudio), checked: true, catalogPackages: [])
        #expect(incomplete.activeProvider == nil)
        let responses = ModelConfiguration(backend: .customResponses,
            customResponses: try .init(baseURL: "http://127.0.0.1:1234/v1", modelID: "synthetic-primary"))
        let readiness = OnboardingPrimaryReadiness(configuration: responses, checked: true, catalogPackages: [])
        #expect(responses.hasConfiguredInferenceModel)
        #expect(readiness.activeProvider == nil)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "relay-primary-readiness-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writePackage(in directory: URL, name: String) throws -> ModelConfiguration {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: name)
        try Data([1]).write(to: url)
        return .init(modelPath: url.path, model: "Same display name")
    }
}
