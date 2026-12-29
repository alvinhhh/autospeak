import AppKit
import Darwin
import Foundation
import Security

@main @MainActor
private struct PackageSupport {
    static let files = FileManager.default
    static let identifier = "com.alvin.autospeak"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    static func main() {
        do {
            let args = CommandLine.arguments
            switch (args.count, args[1...].first) {
            case (3, "icon"): try icon(at: URL(fileURLWithPath: args[2]))
            case (4, "publish"): try publish(staged: URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]))
            case (5, "publish") where args[4] == "--replace-signing-identity":
                try publish(staged: URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]),
                            replaceSigningIdentity: true)
            case (4, "check-replacement"):
                try checkReplacement(installed: URL(fileURLWithPath: args[2]), staged: URL(fileURLWithPath: args[3]))
            default:
                throw Failure("Expected icon DIRECTORY, publish STAGED_APP DESTINATION_APP [--replace-signing-identity], or check-replacement INSTALLED_APP STAGED_APP.")
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func icon(at directory: URL) throws {
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let size = CGFloat(points * scale)
                // Building a disk image should work without a Metal display.
                guard let tile = AutospeakIcon.artwork(pixels: Int(size)),
                      let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let canvas = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw Failure("Could not create the app icon canvas.")
                }
                canvas.interpolationQuality = .high
                canvas.setShadow(offset: CGSize(width: 0, height: -size * 0.022), blur: size * 0.025,
                                 color: CGColor(gray: 0, alpha: 0.22))
                canvas.draw(tile, in: CGRect(x: size * 0.09, y: size * 0.09, width: size * 0.82, height: size * 0.82))
                guard let cg = canvas.makeImage(),
                      let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                    throw Failure("Could not render the app icon.")
                }
                let filename = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
                try data.write(to: directory.appendingPathComponent(filename), options: .withoutOverwriting)
            }
        }
    }

    static func run(_ binary: String, _ arguments: [String]) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: binary)
        tool.arguments = arguments
        try tool.run()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw Failure("Failed to run \(binary).") }
    }

    static func verifyDirectory(_ url: URL) throws {
        let props = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard url.lastPathComponent == "Autospeak.app", props.isSymbolicLink == false, props.isDirectory == true else {
            throw Failure("Expected an Autospeak app directory.")
        }
    }

    static func verify(_ url: URL) throws {
        try verifyDirectory(url)
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures",
                                    "-R=identifier \"\(identifier)\"", url.path])
    }

    static let validationFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode |
                                             kSecCSStrictValidate).union(.noNetworkAccess)

    static func verifiedCode(at url: URL) throws -> SecStaticCode {
        try verifyDirectory(url)
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("identifier \"\(identifier)\"" as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, validationFlags, requirement) == errSecSuccess else {
            throw Failure("Could not validate the Autospeak signature at \(url.path).")
        }
        return code
    }

    static func checkReplacement(installed: URL, staged: URL, replaceSigningIdentity: Bool = false) throws {
        let installedCode = try verifiedCode(at: installed)
        let stagedCode = try verifiedCode(at: staged)
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(installedCode, [], &information) == errSecSuccess,
              let information = information as? [String: Any],
              let flags = information[kSecCodeInfoFlags as String] as? NSNumber else {
            throw Failure("Could not inspect the installed app's signing identity.")
        }
        // Ad hoc installs have no certificate identity to preserve.
        if flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue != 0 { return }

        var installedRequirement: SecRequirement?
        var stagedRequirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(installedCode, [], &installedRequirement) == errSecSuccess,
              let installedRequirement,
              SecCodeCopyDesignatedRequirement(stagedCode, [], &stagedRequirement) == errSecSuccess,
              let stagedRequirement else {
            throw Failure("Could not inspect the apps' designated signing requirements.")
        }
        // TN3127: each app must satisfy the other's designated requirement.
        let stagedStatus = SecStaticCodeCheckValidity(stagedCode, validationFlags, installedRequirement)
        let installedStatus = SecStaticCodeCheckValidity(installedCode, validationFlags, stagedRequirement)
        guard [stagedStatus, installedStatus].allSatisfy({ $0 == errSecSuccess || $0 == errSecCSReqFailed }) else {
            throw Failure("Could not verify signing identity compatibility. The installed app was kept.")
        }
        guard stagedStatus != errSecSuccess || installedStatus != errSecSuccess else { return }
        guard replaceSigningIdentity else {
            throw Failure("The installed app's signing identity is incompatible with this build. To replace it deliberately, rerun with --install --replace-signing-identity. macOS permissions may require reapproval.")
        }
        FileHandle.standardError.write(Data("Replacing the app's signing identity. macOS permissions may require reapproval.\n".utf8))
    }

    static func swap(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("Could not exchange the app bundles. The previous copy was kept.")
        }
    }

    /// Both paths are on the destination volume. Keep the old app in the
    /// staging folder until the replacement is verified and registered.
    static func publish(staged: URL, to destination: URL, replaceSigningIdentity: Bool = false) throws {
        let install = destination.path == "/Applications/Autospeak.app"
        guard !replaceSigningIdentity || install else {
            throw Failure("--replace-signing-identity requires --install.")
        }
        guard destination.lastPathComponent == "Autospeak.app",
              staged.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL ==
              destination.deletingLastPathComponent().standardizedFileURL,
              staged.deletingLastPathComponent().lastPathComponent.hasPrefix(".autospeak-") else {
            throw Failure("Expected a staging directory beside the destination.")
        }
        try verify(staged)
        if install && !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty {
            throw Failure("Quit Autospeak before installing it.")
        }
        var st = stat()
        let replacing = lstat(destination.path, &st) == 0
        if replacing {
            try verify(destination)
            if install {
                try checkReplacement(installed: destination, staged: staged,
                                     replaceSigningIdentity: replaceSigningIdentity)
            }
            try swap(staged, destination)
        } else {
            guard errno == ENOENT else { throw Failure("Could not inspect the existing app.") }
            try files.moveItem(at: staged, to: destination)
        }
        do {
            try verify(destination)
            if install {
                try run("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
                        ["-f", destination.path])
            }
        } catch {
            if replacing { try swap(staged, destination) }
            else { try files.moveItem(at: destination, to: staged) }
            throw error
        }
    }
}
