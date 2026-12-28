import AppKit
import Darwin
import Foundation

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
            default: throw Failure("Expected icon DIRECTORY or publish STAGED_APP DESTINATION_APP.")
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

    static func verify(_ url: URL) throws {
        let props = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard url.lastPathComponent == "Autospeak.app", props.isSymbolicLink == false, props.isDirectory == true else {
            throw Failure("Expected an Autospeak app directory.")
        }
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures",
                                    "-R=identifier \"\(identifier)\"", url.path])
    }

    static func swap(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("Could not exchange the app bundles. The previous copy was kept.")
        }
    }

    /// Both paths are on the destination volume. Keep the old app in the
    /// staging folder until the replacement is verified and registered.
    static func publish(staged: URL, to destination: URL) throws {
        let install = destination.path == "/Applications/Autospeak.app"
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
