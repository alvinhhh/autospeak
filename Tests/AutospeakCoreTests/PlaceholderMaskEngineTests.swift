import XCTest
import CoreText
@testable import AutospeakCore

final class PlaceholderMaskEngineTests: XCTestCase {
    let engine = PlaceholderMaskEngine()

    private func compactPlan(_ app: SupportedChatApp, width: CGFloat = 400, height: CGFloat = 56,
                             scale: CGFloat = 2, focus: Bool = true, draft: String? = nil,
                             image: CGImage? = nil, tabHintEnabled: Bool = true,
                             reference: GhostOverlayRenderPlan? = nil, caretHeight: CGFloat = 15) throws -> GhostOverlayRenderPlan {
        let box = CGRect(x: 80, y: 450, width: width, height: height)
        let screen = DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1360, height: 900),
                                       scaleFactor: scale, isPrimary: true)
        let x = draft != nil ? 72 : (app == .messages ? 5 : 0)
        let s = FocusedComposerSnapshot(
            bundleIdentifier: "", appName: "", windowTitle: "", windowFrameAX: screen.appKitFrame,
            inputFrameAX: box, caretFrameAX: CGRect(x: box.minX + CGFloat(x), y: box.midY - caretHeight / 2,
                                                   width: 0, height: caretHeight),
            axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false,
            isEmpty: draft == nil, hasKeyboardFocus: focus, draft: draft)
        return try engine.buildRenderPlan(snapshot: s, app: app, displays: [screen],
                                          composerPatchImage: image, tabHintEnabled: tabHintEnabled,
                                          reusingPlaceholder: reference)
    }

    func testTabHintIsOnlyInSpareSpaceAfterCompleteFocusedText() throws {
        let text = "what time works?"
        func render(_ plan: GhostOverlayRenderPlan, _ value: String = "what time works?") throws -> RenderedGhostOverlay {
            try engine.renderOverlayImageDetailed(plan: plan, ghostText: value)
        }
        for (app, height) in [(SupportedChatApp.discord, 56), (.messages, 31), (.instagram, 15)] {
            for scale: CGFloat in [1, 2] {
                for draft in [nil, "maybe"] {
                    let plan = try compactPlan(app, height: CGFloat(height), scale: scale, draft: draft)
                    let result = try render(plan, text)
                    let frame = try XCTUnwrap(result.tabHintFrame)
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                        .init(kCTFontAttributeName as String): ComposerTypography.font(for: plan)
                    ]))
                    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                    XCTAssertFalse(result.wasTruncated)
                    XCTAssertGreaterThanOrEqual(frame.minX, plan.textRectLocal.minX + width + 8)
                    XCTAssertTrue(plan.textRectLocal.contains(frame))
                    let disabled = try render(compactPlan(app, height: CGFloat(height), scale: scale,
                                                          draft: draft, tabHintEnabled: false))
                    XCTAssertNil(disabled.tabHintFrame)
                    let withKey = try XCTUnwrap(result.image.dataProvider?.data) as Data
                    let without = try XCTUnwrap(disabled.image.dataProvider?.data) as Data
                    XCTAssertNotEqual(withKey, without)
                    for row in 0..<result.image.height {
                        let start = row * result.image.bytesPerRow
                        let keyStart = start + Int(frame.minX * scale) * 4
                        let keyEnd = start + Int(frame.maxX * scale) * 4
                        XCTAssertEqual(withKey[start..<keyStart], without[start..<keyStart])
                        XCTAssertEqual(withKey[keyEnd..<start + result.image.bytesPerRow],
                                       without[keyEnd..<start + result.image.bytesPerRow])
                    }
                    let truncated = try render(plan, String(repeating: text, count: 12))
                    XCTAssertTrue(truncated.wasTruncated)
                    XCTAssertNil(truncated.tabHintFrame)
                    XCTAssertNil(try render(plan, "").tabHintFrame)
                }
            }
        }
        XCTAssertNil(try render(compactPlan(.discord, focus: false)).tabHintFrame)
    }

    func testNarrowEditorDropsTheLabelThenTheHintBeforeTruncatingText() throws {
        let plan = try compactPlan(.discord)
        let text = "could we go later?"
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .init(kCTFontAttributeName as String): ComposerTypography.font(for: plan)
        ]))
        let width = ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 3
        for spare: CGFloat in [0, 15, 30, 55] {
            let p = try compactPlan(.discord, width: width + spare)
            let result = try engine.renderOverlayImageDetailed(plan: p, ghostText: text)
            XCTAssertTrue(result.didDrawText)
            XCTAssertFalse(result.wasTruncated)
            XCTAssertEqual(result.tabHintFrame?.width, spare < 25 ? nil : (spare < 54 ? 20 : 46))
        }
    }

    func testShortFieldAtFractionalScaleKeepsWholeKeyAndProtectsAdjacentPixels() throws {
        // Fourteen points is 21 or 18 backing rows. The independently
        // rounded width must not shrink the key below the minimum height.
        let cases: [(CGFloat, CGFloat, CGFloat?)] = [(1.5, 40, nil), (1.5, 52, 20), (1.5, 100, 40), (1.25, 100, 40)]
        for draft in [nil, "maybe"] {
            for (scale, space, keyWidth) in cases {
                let width = (draft == nil ? 1 : 73) + space + 0.25
                let plan = try compactPlan(.instagram, width: width, height: 14, scale: scale, draft: draft)
                let result = try engine.renderOverlayImageDetailed(plan: plan, ghostText: "you")
                XCTAssertFalse(result.wasTruncated)
                XCTAssertTrue(result.didDrawText)
                XCTAssertEqual(result.tabHintFrame?.width, keyWidth)
                if let frame = result.tabHintFrame {
                    XCTAssertEqual(frame.height, 14)
                    XCTAssertTrue(plan.textRectLocal.contains(frame))
                }
                let image = result.image
                let sx = CGFloat(image.width) / width
                let first = Int(ceil((draft == nil ? 1 : 73) * sx))
                let last = Int(floor((width - 2) * sx))
                let data = try XCTUnwrap(image.dataProvider?.data) as Data
                for y in 0..<image.height {
                    let row = y * image.bytesPerRow
                    XCTAssertTrue(data[row..<(row + first * 4)].allSatisfy { $0 == 0 })
                    XCTAssertTrue(data[(row + last * 4)..<(row + image.width * 4)].allSatisfy { $0 == 0 })
                }
            }
        }
    }

    func testTruncatedLineMatchesWholeLogicalPrefixWithEmojiAndMixedScripts() throws {
        let font = ComposerTypography.font(for: try compactPlan(.discord))
        for prefix in ["go 👩🏽‍💻", "明日👍🏾", "ok שלום"] {
            let expected = prefix + "…"
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: expected, attributes: [
                .init(kCTFontAttributeName as String): font
            ]))
            // Leave a few points, too little for the next family emoji.
            let width = CGFloat(ceil(CTLineGetTypographicBounds(line, nil, nil, nil))) + 7
            for scale: CGFloat in [1, 1.5, 2] {
                let plan = try compactPlan(.discord, width: width, scale: scale)
                let exact = try engine.renderOverlayImageDetailed(plan: plan, ghostText: expected)
                let clipped = try engine.renderOverlayImageDetailed(plan: plan, ghostText: prefix + "👨‍👩‍👧‍👦 later")
                XCTAssertFalse(exact.wasTruncated)
                XCTAssertTrue(clipped.wasTruncated)
                XCTAssertTrue(clipped.didDrawText)
                XCTAssertNil(clipped.tabHintFrame)
                XCTAssertEqual(try XCTUnwrap(clipped.image.dataProvider?.data) as Data,
                               try XCTUnwrap(exact.image.dataProvider?.data) as Data)
            }
        }
    }

    func testCharacterLimitRendersLogicalPrefixAndEllipsisInWideField() throws {
        let cases = [
            ("I cannot agree", "I can"),
            ("go 👩🏽‍💻 tomorrow", "go 👩🏽‍💻"),
            ("明日👍🏾 later", "明日👍🏾"),
            ("ok שלום tomorrow", "ok שלום"),
            ("e\u{301}🇺🇸👨‍👩‍👧‍👦 later", "e\u{301}🇺🇸👨‍👩‍👧‍👦")
        ]
        for scale: CGFloat in [1, 1.5, 2] {
            for draft in [nil, "maybe"] {
                let plan = try compactPlan(.discord, width: 1000, scale: scale, draft: draft)
                let input = try engine.prepareOverlay(plan: plan, composerPatchImage: nil)
                let expectedPlan = try compactPlan(.discord, width: 1000, scale: scale, draft: draft,
                                                   tabHintEnabled: false)
                for (text, prefix) in cases {
                    let full = try engine.renderOverlayImageDetailed(plan: plan, ghostText: text)
                    XCTAssertFalse(full.wasTruncated)
                    XCTAssertNotNil(full.tabHintFrame)
                    let expected = try engine.renderOverlayImageDetailed(plan: expectedPlan, ghostText: prefix + "…")
                    XCTAssertFalse(expected.wasTruncated)
                    let limited = try engine.renderOverlayImageDetailed(plan: plan, ghostText: text,
                                                                         maxCharacters: prefix.count)
                    let prepared = try engine.renderOverlayImageDetailed(input, ghostText: text,
                                                                          maxCharacters: prefix.count)
                    let expectedPixels = try XCTUnwrap(expected.image.dataProvider?.data) as Data
                    for result in [limited, prepared] {
                        XCTAssertTrue(result.wasTruncated)
                        XCTAssertTrue(result.didDrawText)
                        XCTAssertNil(result.tabHintFrame)
                        XCTAssertEqual(result.image.width, full.image.width)
                        XCTAssertEqual(result.image.height, full.image.height)
                        XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data, expectedPixels)
                    }
                }
            }
        }
    }

    func testExactAndExtremeCharacterLimitsPreserveCompleteCleanTextAndHint() throws {
        let text = "go 👩🏽‍💻e\u{301}🇺🇸"
        let plan = try compactPlan(.discord, width: 1000)
        let expected = try engine.renderOverlayImageDetailed(plan: plan, ghostText: text)
        XCTAssertFalse(expected.wasTruncated)
        XCTAssertNotNil(expected.tabHintFrame)
        let expectedPixels = try XCTUnwrap(expected.image.dataProvider?.data) as Data
        for limit in [text.count, text.count + 1, Int.max - 1, Int.max] {
            let result = try engine.renderOverlayImageDetailed(plan: plan, ghostText: "  " + text + "  ",
                                                               maxCharacters: limit)
            XCTAssertFalse(result.wasTruncated)
            XCTAssertTrue(result.didDrawText)
            XCTAssertEqual(result.tabHintFrame, expected.tabHintFrame)
            XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data, expectedPixels)
        }
    }

    func testNonpositiveCharacterLimitsDrawNoGhostOrHint() throws {
        for draft in [nil, "maybe"] {
            let plan = try compactPlan(.discord, draft: draft)
            let expected = try engine.renderOverlayImageDetailed(plan: plan, ghostText: "")
            let expectedPixels = try XCTUnwrap(expected.image.dataProvider?.data) as Data
            for limit in [0, -1, Int.min] {
                for (text, truncated) in [("I cannot agree", true), ("", false), (" \n\t ", false)] {
                    let result = try engine.renderOverlayImageDetailed(plan: plan, ghostText: text,
                                                                       maxCharacters: limit)
                    XCTAssertEqual(result.wasTruncated, truncated)
                    XCTAssertFalse(result.didDrawText)
                    XCTAssertNil(result.tabHintFrame)
                    XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data, expectedPixels)
                }
            }
        }
    }

    func testCharacterLimitStillFitsPrefixAndEllipsisToNarrowField() throws {
        let prefix = "go 👩🏽‍💻"
        let font = ComposerTypography.font(for: try compactPlan(.discord))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: prefix + "…", attributes: [
            .init(kCTFontAttributeName as String): font
        ]))
        let width = CGFloat(ceil(CTLineGetTypographicBounds(line, nil, nil, nil))) + 7
        for scale: CGFloat in [1, 1.5, 2] {
            let plan = try compactPlan(.discord, width: width, scale: scale)
            let expected = try engine.renderOverlayImageDetailed(plan: plan, ghostText: prefix + "…")
            XCTAssertFalse(expected.wasTruncated)
            let result = try engine.renderOverlayImageDetailed(plan: plan, ghostText: prefix + "👨‍👩‍👧‍👦 later",
                                                               maxCharacters: prefix.count + 2)
            XCTAssertTrue(result.wasTruncated)
            XCTAssertTrue(result.didDrawText)
            XCTAssertNil(result.tabHintFrame)
            XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data,
                           try XCTUnwrap(expected.image.dataProvider?.data) as Data)
        }
        let tiny = try plan(.discord, width: 70)
        let expected = try engine.renderOverlayImageDetailed(plan: tiny, ghostText: "")
        let result = try engine.renderOverlayImageDetailed(plan: tiny, ghostText: "I cannot agree", maxCharacters: 5)
        XCTAssertTrue(result.wasTruncated)
        XCTAssertFalse(result.didDrawText)
        XCTAssertNil(result.tabHintFrame)
        XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data,
                       try XCTUnwrap(expected.image.dataProvider?.data) as Data)
    }

    func testDiscordStyleStaysFixedAcrossTallChannelNamesAndTyping() throws {
        var plans: [GhostOverlayRenderPlan] = []
        for height in [20, 30, 38] {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 800, height: 112, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(RGBA8Color(r: 34, g: 35, b: 39).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 112))
            ctx.setFillColor(RGBA8Color(r: 108, g: 109, b: 118).cgColor)
            ctx.fill(CGRect(x: 3, y: 42, width: 104, height: 30))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 120, y: 56 - height / 2, width: 140, height: height))
            let p = try compactPlan(.discord, image: XCTUnwrap(ctx.makeImage()))
            XCTAssertEqual(p.textRectLocal.minX, 1)
            XCTAssertEqual(p.ghostTextColor, RGBA8Color(r: 108, g: 109, b: 118))
            XCTAssertEqual(p.ghostTextColor.cgColor.colorSpace?.name as String?, CGColorSpace.sRGB as String)
            XCTAssertTrue(p.maskRectLocal.contains(CGRect(x: 60, y: 28 - CGFloat(height) / 4,
                                                           width: 70, height: CGFloat(height) / 2)))
            plans.append(p)
        }
        plans.append(try compactPlan(.discord, draft: "a different direction"))
        for p in plans {
            XCTAssertEqual(p.fontSize, 16)
            XCTAssertEqual(p.baseline, 22.5)
        }
        XCTAssertEqual(try compactPlan(.discord, height: 70).fontSize, 20)
        let first = try XCTUnwrap(plans.first)
        let wrapped = try compactPlan(.discord, height: 78, draft: "a wrapped line", reference: first)
        XCTAssertEqual(wrapped.fontSize, first.fontSize)
        XCTAssertEqual(wrapped.ghostTextColor, first.ghostTextColor)
        XCTAssertEqual(wrapped.sampledBackgroundColor, first.sampledBackgroundColor)
        XCTAssertTrue(wrapped.maskRectLocal.isEmpty)
        XCTAssertEqual(wrapped.textRectLocal.minX, 73)
        XCTAssertEqual(wrapped.baseline, 33.5)
        let zoomed = try compactPlan(.discord, height: 78, draft: "zoomed", reference: first, caretHeight: 31)
        XCTAssertEqual(zoomed.fontSize, try compactPlan(.discord, height: 78).fontSize)
        XCTAssertGreaterThan(zoomed.fontSize, wrapped.fontSize)
        let plain = try compactPlan(.discord, height: 70, draft: "new appearance")
        for other in [try compactPlan(.messages, height: 31), try compactPlan(.discord, scale: 1), wrapped] {
            XCTAssertEqual(try compactPlan(.discord, height: 70, draft: "new appearance", reference: other), plain)
        }
    }

    func testDiscordCenteredCaretKeepsFractionalZoomAcrossManyLines() throws {
        for zoom: CGFloat in [0.90, 1.10, 1.25, 1.50, 2.00] {
            let empty = try compactPlan(.discord, height: 56 * zoom)
            for lines: CGFloat in [2, 5, 9] {
                let height = (56 + (lines - 1) * 22) * zoom
                let draft = try compactPlan(.discord, height: height, draft: "a long draft",
                                            reference: empty, caretHeight: 22 * zoom)
                XCTAssertEqual(draft.fontSize, empty.fontSize)
                XCTAssertEqual(draft.textRectLocal.midY, height / 2, accuracy: 0.001)
            }
        }
    }

    func testOpeningAWrappedDiscordDraftUsesTheLastLineAtTheCurrentZoom() throws {
        let screen = DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1280, height: 1024),
                                       scaleFactor: 2, isPrimary: true)
        for zoom: CGFloat in [0.75, 1, 1.25, 1.50, 1.75, 2.00] {
            for lines in [1, 2, 4] {
                let height = (56 + 22 * CGFloat(lines - 1)) * zoom
                let box = CGRect(x: 80, y: 870 - height, width: 350, height: height)
                let caret = CGRect(x: box.minX + 48, y: box.maxY - 39 * zoom, width: 0, height: 22 * zoom)
                let snapshot = FocusedComposerSnapshot(
                    bundleIdentifier: "com.hnc.Discord", appName: "Discord", windowTitle: "",
                    windowFrameAX: screen.appKitFrame, inputFrameAX: box, caretFrameAX: caret,
                    axRole: "AXTextArea", isSecureField: false, isEmpty: false, draft: "might be able to")
                let plan = try engine.buildRenderPlan(snapshot: snapshot, app: .discord, displays: [screen])
                XCTAssertEqual(plan.fontSize, 16 * zoom)
                XCTAssertEqual(plan.baseline ?? 0, 22.5 * zoom, accuracy: 0.25)
                XCTAssertEqual(plan.textRectLocal.midY, box.maxY - caret.midY)
                XCTAssertEqual(plan.textRectLocal.minX, 49)
                XCTAssertTrue(plan.maskRectLocal.isEmpty)
            }
        }
    }

    func testChangingZoomDoesNotKeepThePreviousPlaceholderFont() throws {
        for scale: CGFloat in [1, 2] {
            for (app, from, to) in [(SupportedChatApp.discord, 56.0, 70.0), (.instagram, 19, 24),
                                    (.messages, 31, 38)] {
                for (original, resized) in [(from, to), (to, from)] {
                    let reference = try compactPlan(app, height: original, scale: scale)
                    let draft = try compactPlan(app, height: resized, scale: scale, draft: "maybe", reference: reference)
                    let fresh = try compactPlan(app, height: resized, scale: scale, draft: "maybe")
                    XCTAssertNotEqual(reference.fontSize, fresh.fontSize)
                    XCTAssertEqual(draft.fontSize, fresh.fontSize, "\(app) at \(resized) pt")
                    XCTAssertEqual(draft.baseline, fresh.baseline)
                    XCTAssertTrue(draft.maskRectLocal.isEmpty)
                }
            }
        }
    }

    func testLargeBrowserZoomKeepsTextAndHintAlignedWhenTyping() throws {
        for scale: CGFloat in [1, 1.25, 2] {
            for (app, box, caret, font) in [(SupportedChatApp.discord, 56.0, 22.0, 16.0), (.instagram, 19, 17, 15)] {
                let initial = try compactPlan(app, height: box, scale: scale, caretHeight: caret)
                for zoom: CGFloat in [1.5, 1.75, 2] {
                    let empty = try compactPlan(app, height: box * zoom, scale: scale, caretHeight: caret * zoom)
                    let draft = try compactPlan(app, height: box * zoom, scale: scale, draft: "maybe",
                                                reference: initial, caretHeight: caret * zoom)
                    XCTAssertEqual(empty.fontSize, font * zoom)
                    XCTAssertEqual(draft.fontSize, empty.fontSize)
                    XCTAssertEqual(draft.baseline, empty.baseline)
                    XCTAssertTrue(draft.maskRectLocal.isEmpty)
                    for plan in [empty, draft] {
                        let shown = try engine.renderOverlayImageDetailed(plan: plan, ghostText: "tomorrow")
                        XCTAssertTrue(shown.didDrawText)
                        XCTAssertFalse(shown.wasTruncated)
                        let hint = try XCTUnwrap(shown.tabHintFrame)
                        XCTAssertTrue(plan.textRectLocal.contains(hint))
                        XCTAssertEqual(hint.midY, plan.textRectLocal.midY, accuracy: 0.51)
                    }
                }
            }
        }
    }

    func testLargeInstagramLineDoesNotLeaveTallPlaceholderPixels() throws {
        for scale in [1, 2] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 400 * scale, height: 38 * scale,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let background = RGBA8Color(r: 12, g: 16, b: 21)
            let placeholder = RGBA8Color(r: 177, g: 179, b: 184)
            context.setFillColor(background.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            context.setFillColor(placeholder.cgColor)
            context.fill(CGRect(x: 3 * scale, y: 2 * scale, width: 194 * scale, height: 34 * scale))
            let patch = try XCTUnwrap(context.makeImage())
            let plan = try compactPlan(.instagram, height: 38, scale: CGFloat(scale), image: patch, caretHeight: 34)
            XCTAssertEqual(plan.ghostTextColor, placeholder)
            XCTAssertTrue(plan.maskRectLocal.contains(CGRect(x: 3, y: 2, width: 194, height: 34)))
            let overlay = try engine.renderOverlayImage(plan: plan, ghostText: "ok", composerPatchImage: patch)
            let merged = try engine.compositeOverlay(overlay, onto: patch, at: .zero)
            let bytes = try XCTUnwrap(merged.dataProvider?.data) as Data
            for y in 0..<merged.height {
                XCTAssertEqual(bytes[y * merged.bytesPerRow + 180 * scale * 4], background.r)
            }
        }
    }

    func testWrappedDraftUsesTheFinalLineWithOrWithoutAnEarlierPlaceholder() throws {
        for scale: CGFloat in [1, 2] {
            let screen = DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1280, height: 1024),
                                           scaleFactor: scale, isPrimary: true)
            for (app, single, line, caretHeight) in [(SupportedChatApp.messages, 31.0, 22.0, 15.0),
                                                     (.discord, 70, 27.5, 27.5), (.instagram, 19, 19, 17),
                                                     (.instagram, 28.5, 28.5, 25.5), (.instagram, 38, 38, 34)] {
                let empty = try compactPlan(app, height: single, scale: scale)
                let previous = try compactPlan(app, height: single * 0.8, scale: scale)
                let moved = try compactPlan(app, height: single, scale: scale == 1 ? 2 : 1)
                for lines: CGFloat in [2, 4] {
                    let height = single + (lines - 1) * line
                    let box = CGRect(x: 80, y: 870 - height, width: 350, height: height)
                    let caret = CGRect(x: box.minX + 50, y: box.maxY - (single + caretHeight) / 2,
                                       width: 0, height: caretHeight)
                    let field = FocusedComposerSnapshot(bundleIdentifier: "", appName: "", windowTitle: "",
                        windowFrameAX: screen.appKitFrame, inputFrameAX: box, caretFrameAX: caret,
                        axRole: app == .messages ? "AXTextField" : "AXTextArea",
                        isSecureField: false, isEmpty: false, draft: "we could try")
                    for reference in [nil, empty, previous, moved] {
                        let plan = try engine.buildRenderPlan(snapshot: field, app: app,
                            displays: [screen], reusingPlaceholder: reference)
                        XCTAssertEqual(plan.fontSize, empty.fontSize, "\(app) at \(scale)×")
                        XCTAssertEqual(plan.baseline, empty.baseline, "\(app) at \(scale)×")
                        let rendered = try engine.renderOverlayImageDetailed(plan: plan, ghostText: " this")
                        XCTAssertTrue(rendered.didDrawText)
                        XCTAssertEqual(rendered.image.height, Int(ceil(height * scale)))
                        XCTAssertTrue(plan.maskRectLocal.isEmpty)
                        XCTAssertGreaterThanOrEqual(plan.textRectLocal.minX, 51)
                    }
                }
            }
        }
    }

    func testDiscordBlinkingCaretNeverChangesMaskOrLosesARetinaPixel() throws {
        var plans: [GhostOverlayRenderPlan] = []
        for cursor in [false, true] {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 800, height: 112, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(RGBA8Color(r: 34, g: 35, b: 39).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 112))
            ctx.setFillColor(RGBA8Color(r: 108, g: 109, b: 118).cgColor)
            ctx.fill(CGRect(x: 3, y: 42, width: 116, height: 30))
            if cursor {
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 34, width: 2, height: 43))
            }
            let plan = try compactPlan(.discord, image: XCTUnwrap(ctx.makeImage()))
            plans.append(plan)
            for text in ["yeah", "Message", "j", "👋"] {
                let image = try engine.renderOverlayImageDetailed(plan: plan, ghostText: text).image
                let data = try XCTUnwrap(image.dataProvider?.data) as Data
                for y in 0..<image.height {
                    let offset = y * image.bytesPerRow
                    XCTAssertTrue(data[offset..<(offset + 8)].allSatisfy { $0 == 0 })
                }
            }
        }
        XCTAssertEqual(plans[0], plans[1])
    }

    func testDiscordCoversLongGroupNamesToTheEndOfTheEditableArea() throws {
        for scale in [1, 2] {
            for light in [false, true] {
                let width = 785 * scale, height = 56 * scale
                let background = light ? RGBA8Color(r: 245, g: 246, b: 249) : RGBA8Color(r: 34, g: 35, b: 39)
                let ink = light ? RGBA8Color(r: 118, g: 117, b: 124) : RGBA8Color(r: 108, g: 109, b: 118)
                let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.setFillColor(background.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                ctx.setFillColor(ink.cgColor)
                ctx.fill(CGRect(x: 0, y: 16 * scale, width: scale, height: 24 * scale))
                ctx.fill(CGRect(x: 2 * scale, y: 21 * scale, width: 110 * scale, height: 14 * scale))
                // Dense text across the sample, a tall accent above the
                // usual label band and a faint edge in the final column.
                ctx.fill(CGRect(x: 503 * scale, y: 21 * scale, width: 195 * scale, height: 14 * scale))
                ctx.fill(CGRect(x: 612 * scale, y: 40 * scale, width: 4 * scale, height: 2 * scale))
                ctx.setFillColor(RGBA8Color(r: background.r + 2, g: background.g, b: background.b).cgColor)
                ctx.fill(CGRect(x: width - scale, y: 23 * scale, width: scale, height: 2 * scale))
                let patch = try XCTUnwrap(ctx.makeImage())
                let plan = try compactPlan(.discord, width: 785, scale: CGFloat(scale), image: patch)
                XCTAssertEqual(plan.maskRectLocal.maxX, 785)
                XCTAssertEqual(plan.sampledBackgroundColor, background)
                let result = try engine.renderOverlayImageDetailed(plan: plan, ghostText: "sounds good",
                                                                  composerPatchImage: patch)
                let merged = try engine.compositeOverlay(result.image, onto: patch, at: .zero)
                let bytes = try XCTUnwrap(merged.dataProvider?.data) as Data
                XCTAssertEqual(bytes[(28 * scale * width) * 4], ink.r)
                for y in 13 * scale ..< 36 * scale {
                    let row = y * merged.bytesPerRow
                    let tail = stride(from: row + 500 * scale * 4, to: row + width * 4, by: 4)
                    XCTAssertTrue(tail.allSatisfy { bytes[$0] == background.r })
                }
            }
        }
    }

    func testDiscordToolbarFrameErasesBeyondProfileWidthWithoutPaintingControls() throws {
        let clean = try scene(.discord, placeholder: false)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 960, height: 80, bitsPerComponent: 8,
            bytesPerRow: 3840, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.draw(clean, in: CGRect(x: 0, y: 0, width: 960, height: 80))
        ctx.setFillColor(RGBA8Color(r: 108, g: 109, b: 118).cgColor)
        ctx.fill(CGRect(x: 44, y: 26, width: 676, height: 28))
        let patch = try XCTUnwrap(ctx.makeImage())
        let p = try plan(.discord, patch)
        XCTAssertEqual(p.maskRectLocal.maxX, 360)
        XCTAssertEqual(p.baseline, 14.5)
        let overlay = try engine.renderOverlayImage(plan: p, ghostText: "ok", composerPatchImage: patch)
        let merged = try engine.compositeOverlay(overlay, onto: patch, at: .zero)
        let original = try XCTUnwrap(clean.dataProvider?.data) as Data
        let actual = try XCTUnwrap(merged.dataProvider?.data) as Data
        for y in 0..<80 {
            let row = y * merged.bytesPerRow
            XCTAssertEqual(actual[row..<(row + 22 * 4)], original[row..<(row + 22 * 4)])
            let tail = (row + 280 * 4)..<(row + 960 * 4)
            XCTAssertEqual(actual[tail], original[tail])
        }
    }

    func testInstagramCaretBlinkKeepsTheSameFontBaselineAndPixelsAtBrowserZoom() throws {
        for height in [15, 19, 24] {
            for scale in [1, 2] {
                var previous: Data?
                for cursor in [false, true] {
                    let ctx = try XCTUnwrap(CGContext(data: nil, width: 400 * scale, height: height * scale,
                        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    ctx.setFillColor(RGBA8Color(r: 12, g: 16, b: 21).cgColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
                    let color = RGBA8Color(r: 177, g: 179, b: 184)
                    ctx.setFillColor(color.cgColor)
                    ctx.fill(CGRect(x: 2 * scale, y: 2 * scale, width: 55 * scale, height: (height - 4) * scale))
                    if cursor { ctx.fill(CGRect(x: 0, y: scale, width: scale, height: ctx.height - scale)) }
                    let patch = try XCTUnwrap(ctx.makeImage())
                    let p = try compactPlan(.instagram, height: CGFloat(height), scale: CGFloat(scale), image: patch)
                    let typed = try compactPlan(.instagram, height: CGFloat(height), scale: CGFloat(scale), draft: "maybe")
                    XCTAssertEqual(p.fontSize, typed.fontSize)
                    XCTAssertEqual(p.baseline, typed.baseline)
                    XCTAssertEqual(p.ghostTextColor, color)
                    if height == 15 {
                        XCTAssertEqual(p.fontSize, 12, accuracy: 0.3)
                        XCTAssertEqual(p.baseline, 4)
                    }
                    let result = try engine.renderOverlayImageDetailed(plan: p, ghostText: "sounds good",
                                                                      composerPatchImage: patch)
                    let data = try XCTUnwrap(result.image.dataProvider?.data) as Data
                    if let previous { XCTAssertEqual(data, previous) }
                    previous = data
                    for y in 0..<result.image.height {
                        let row = y * result.image.bytesPerRow
                        XCTAssertTrue(data[row ..< row + scale * 4].allSatisfy { $0 == 0 })
                    }
                }
            }
        }
    }

    func testDiscordPlaceholderWeightAtRetinaScale() throws {
        // Use the measured type metrics for the stock "Message" label. No
        // screenshot or downloaded Discord font is needed by this test.
        let bounds = CGRect(x: 0, y: 0, width: 220, height: 56)
        let background = RGBA8Color(r: 34, g: 35, b: 39)
        let plan = GhostOverlayRenderPlan(
            overlayFrameAppKit: bounds, textRectLocal: CGRect(x: 1, y: 5, width: 215, height: 46),
            maskRectLocal: bounds, scaleFactor: 2, strategy: .flatSolidColor,
            sampledBackgroundColor: background, ghostTextColor: RGBA8Color(r: 108, g: 109, b: 118),
            fontSize: 16, featherWidth: 0, baseline: 22.5, app: .discord)
        let face = ComposerTypography.font(for: plan)
        let image = try engine.renderOverlayImageDetailed(plan: plan, ghostText: "Message").image
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        var sum = 0
        var peak = 0
        for y in 0..<image.height {
            for x in 0..<116 {
                let i = y * image.bytesPerRow + x * 4
                let red = Int(data[i])
                sum += red - Int(background.r)
                peak = max(peak, red)
            }
        }
        XCTAssertEqual(peak, 108, accuracy: 1)
        if CTFontCopyPostScriptName(face) as String == "AdelleSansDevanagari-Regular" {
            let ink = Double(sum) / Double(Int(plan.ghostTextColor.r) - Int(background.r))
            // Integrated coverage in the first 58 pt. Allow variation across
            // macOS versions while catching double smoothing or RGB conversion.
            XCTAssertEqual(ink, 894, accuracy: 100)
        }
    }

    func testGlassEdgesCannotLiftTheMessagesBaselineOrHideItsCaret() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 800, height: 62, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.22, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 62))
        ctx.setFillColor(CGColor(gray: 0.48, alpha: 1))
        ctx.fill(CGRect(x: 13, y: 17, width: 103, height: 24))
        ctx.setFillColor(CGColor(gray: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 58, width: 175, height: 3))
        ctx.fill(CGRect(x: 0, y: 1, width: 175, height: 3))
        let plan = try compactPlan(.messages, height: 31, image: XCTUnwrap(ctx.makeImage()))
        XCTAssertEqual(plan.baseline, 11)
        XCTAssertEqual(plan.maskRectLocal.minX, 6.5)
        XCTAssertEqual(plan.textRectLocal.minX, 7)
        XCTAssertGreaterThan(plan.maskRectLocal.minY, 4)
        XCTAssertLessThan(plan.maskRectLocal.maxY, 27)
        XCTAssertLessThan(plan.maskRectLocal.maxX, 64)
    }

    func plan(_ app: SupportedChatApp, _ patch: CGImage? = nil, width: CGFloat = 480) throws -> GhostOverlayRenderPlan {
        let frame = CGRect(x: 0, y: 0, width: width, height: 40)
        let snapshot = FocusedComposerSnapshot(bundleIdentifier: "", appName: "", windowTitle: "", windowFrameAX: frame,
            inputFrameAX: frame, caretFrameAX: CGRect(x: 8, y: 10, width: 1, height: 18), axRole: "AXTextField", isSecureField: false, isEmpty: true)
        return try engine.buildRenderPlan(snapshot: snapshot, app: app, displays: [
            DisplayDescriptor(id: 1, appKitFrame: frame, scaleFactor: 2, isPrimary: true)
        ], composerPatchImage: patch)
    }

    func scene(_ app: SupportedChatApp, placeholder: Bool, light: Bool = false) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 960, height: 80, bitsPerComponent: 8, bytesPerRow: 3840,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        for y in 0..<80 {
            var rgb = app == .instagram ? [11,13,17] : [34,35,39]
            if app == .messages {
                let r = y < 40 ? 60 - y / 4 : 50 + (y - 40) * 24 / 39
                rgb = [r,r+2,r+6]
            }
            if light { rgb = [241,242,243] }
            ctx.setFillColor(CGColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: 960, height: 1))
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 16, y: 22, width: 2, height: 36))
        ctx.fillEllipse(in: CGRect(x: 910, y: 24, width: 26, height: 26))
        if placeholder {
            ctx.textPosition = CGPoint(x: 44, y: 30)
            let value = app == .discord ? "Message #general" : app == .messages ? "iMessage" : "Message..."
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 26, nil),
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.65, alpha: 1)
            ])), ctx)
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    func testSingleLineWebComposerPreservesTextHeight() throws {
        let box = CGRect(x: 430, y: 974, width: 1162, height: 15)
        let snapshot = composerFixture("com.google.Chrome", inputFrameAX: box)
        let plan = try engine.buildRenderPlan(snapshot: snapshot, app: .instagram, displays: [
            DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1710, height: 1112), scaleFactor: 2, isPrimary: true)
        ])
        XCTAssertEqual(plan.textRectLocal.height, 15)
    }

    func testCompactFieldsMatchTheNativeTextAndPreserveDraftPixels() throws {
        for (app, height, font, x) in [(SupportedChatApp.messages, 31, 13, 5),
                                      (.discord, 56, 16, 1), (.instagram, 15, 12, 1)] {
            for scale in [1, 2] {
                let box = CGRect(x: 120, y: 730, width: 560, height: height)
                let screen = DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1360, height: 900),
                                               scaleFactor: CGFloat(scale), isPrimary: true)
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 560 * scale, height: height * scale, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.setFillColor(CGColor(gray: 0.13, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
                ctx.textPosition = CGPoint(x: x * scale, y: Int((Double(height) * 0.5 - Double(font) * 0.35) * Double(scale)))
                let label = app == .messages ? "iMessage" : "Message…"
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: [
                    .init(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, CGFloat(font * scale), nil)!,
                    .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.55, alpha: 1)
                ])), ctx)
                let patch = try XCTUnwrap(ctx.makeImage())
                func renderPlan(draft: String?) throws -> GhostOverlayRenderPlan {
                    let caret = draft == nil ? nil : CGRect(x: 196.5, y: box.midY - 7, width: 0, height: 14)
                    let snapshot = FocusedComposerSnapshot(bundleIdentifier: "", appName: "", windowTitle: "",
                        windowFrameAX: screen.appKitFrame, inputFrameAX: box, caretFrameAX: caret,
                        axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false,
                        isEmpty: draft == nil, draft: draft)
                    return try engine.buildRenderPlan(snapshot: snapshot, app: app, displays: [screen], composerPatchImage: patch)
                }
                let empty = try renderPlan(draft: nil)
                XCTAssertLessThanOrEqual(empty.maskRectLocal.minX, CGFloat(x))
                XCTAssertLessThan(abs(CGFloat(font) - empty.fontSize), 2.1)
                XCTAssertNotNil(empty.baseline)
                XCTAssertLessThan(empty.maskRectLocal.maxX, 125)
                let typing = try renderPlan(draft: "maybe")
                XCTAssertTrue(typing.maskRectLocal.isEmpty)
                XCTAssertGreaterThan(typing.textRectLocal.minX, 76.5)
                let result = try engine.renderOverlayImageDetailed(plan: typing, ghostText: " tomorrow?", composerPatchImage: patch)
                XCTAssertTrue(result.didDrawText)
                XCTAssertFalse(result.wasTruncated)
                let data = try XCTUnwrap(result.image.dataProvider?.data) as Data
                for y in 0..<result.image.height {
                    let start = y * result.image.bytesPerRow
                    XCTAssertTrue(data[start..<(start + 77 * scale * 4)].allSatisfy { $0 == 0 })
                }
            }
        }
    }

    func testErasureAndGhost() throws {
        for app in [SupportedChatApp.discord, .instagram, .messages] {
            let dirty = try scene(app, placeholder: true), clean = try scene(app, placeholder: false)
            let p = try plan(app, dirty)
            XCTAssertEqual(p.strategy, app == .messages ? .verticalGradientClone : .flatSolidColor)
            if app != .messages {
                XCTAssertEqual(p.sampledBackgroundColor, app == .discord ? RGBA8Color(r:34,g:35,b:39) : RGBA8Color(r:11,g:13,b:17))
            }
            func composite(_ text: String) throws -> Data {
                let overlay = try engine.renderOverlayImage(plan: p, ghostText: text, composerPatchImage: dirty)
                let image = try engine.compositeOverlay(overlay, onto: dirty, at: .zero)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let erased = try composite("")
            let reference = try XCTUnwrap(clean.dataProvider?.data) as Data
            var sum = 0.0
            for i in erased.indices {
                let delta = Double(erased[i]) - Double(reference[i])
                sum += delta * delta
            }
            XCTAssertLessThan(sqrt(sum / Double(erased.count)), 0.4)
            let ghost = try composite(String(repeating: "Hello\nthere ", count: 30))
            XCTAssertNotEqual(ghost, erased)
            for y in 0..<80 {
                let row = y * 3840
                let right = row + Int(p.textRectLocal.maxX * 2) * 4
                XCTAssertEqual(ghost[right..<row+3840], reference[right..<row+3840])
                XCTAssertEqual(ghost[row..<row+80], reference[row..<row+80])
            }
        }
    }

    func testGeometryAndContrast() throws {
        let narrow = try plan(.discord, width: 70)
        XCTAssertEqual(narrow.maskRectLocal.minX, 11)
        XCTAssertLessThanOrEqual(narrow.textRectLocal.maxX, 70)
        XCTAssertThrowsError(try plan(.messages, width: 39))
        XCTAssertLessThan(try plan(.instagram, scene(.instagram, placeholder: false, light: true)).ghostTextColor.r,
                          try plan(.instagram).ghostTextColor.r)
        let shortRender = try engine.renderOverlayImageDetailed(plan: try plan(.discord), ghostText: "hey")
        XCTAssertFalse(shortRender.wasTruncated)
        XCTAssertTrue(shortRender.didDrawText)
        // Too narrow even for an ellipsis (6.5pt) -> Core Text returns nil line so didDrawText MUST be false!
        let tinyRender = try engine.renderOverlayImageDetailed(plan: narrow, ghostText: "This is a much longer reply with a hidden suffix that does not fit")
        XCTAssertTrue(tinyRender.wasTruncated)
        XCTAssertFalse(tinyRender.didDrawText)
        // Normal width with long text -> truncates with ellipsis AND draws text!
        let longRender = try engine.renderOverlayImageDetailed(plan: try plan(.discord, width: 220), ghostText: "This is a much longer reply with a hidden suffix that does not fit")
        XCTAssertTrue(longRender.wasTruncated)
        XCTAssertTrue(longRender.didDrawText)

        // Subpixel exact-width Core Text truncation check: width slightly smaller than measured line MUST set wasTruncated == true!
        let sampleText = "Rooms to open today?"
        let attrs: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, 15, nil)!
        ]
        let measuredWidth = CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(NSAttributedString(string: sampleText, attributes: attrs)),
            nil, nil, nil
        )
        let tightPlan = GhostOverlayRenderPlan(
            overlayFrameAppKit: CGRect(x: 0, y: 0, width: CGFloat(measuredWidth) + 20, height: 40),
            textRectLocal: CGRect(x: 10, y: 5, width: CGFloat(measuredWidth) - 0.25, height: 30),
            maskRectLocal: CGRect(x: 10, y: 5, width: CGFloat(measuredWidth) - 0.25, height: 30),
            scaleFactor: 2,
            strategy: .flatSolidColor,
            sampledBackgroundColor: RGBA8Color(r: 34, g: 35, b: 39),
            ghostTextColor: RGBA8Color(r: 200, g: 200, b: 200, a: 120),
            fontSize: 15,
            featherWidth: 2
        )
        XCTAssertTrue(try engine.renderOverlayImageDetailed(plan: tightPlan, ghostText: sampleText).wasTruncated)

        // Malicious / arbitrary public GhostOverlayRenderPlan bounds must throw invalidGeometry, never trap!
        let nanPlan = GhostOverlayRenderPlan(
            overlayFrameAppKit: CGRect(x: 0, y: 0, width: 200, height: 40),
            textRectLocal: CGRect(x: CGFloat.nan, y: 5, width: 100, height: 30),
            maskRectLocal: CGRect(x: 300, y: 5, width: 100, height: 30),
            scaleFactor: 2,
            strategy: .verticalGradientClone,
            sampledBackgroundColor: RGBA8Color(r: 34, g: 35, b: 39),
            ghostTextColor: RGBA8Color(r: 200, g: 200, b: 200, a: 120),
            fontSize: 15,
            featherWidth: 2
        )
        XCTAssertThrowsError(try engine.renderOverlayImageDetailed(plan: nanPlan, ghostText: "hi"))
    }
}
