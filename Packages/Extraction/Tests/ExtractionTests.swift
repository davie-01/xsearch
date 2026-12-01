import AppKit
import Foundation
import Testing
@testable import Extraction

final class BundleLocator {}

/// `xs-extract` is built next to the test bundle.
var workerURL: URL {
    Bundle(for: BundleLocator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("xs-extract")
}

/// One test's own directory under the system temporary directory. Tests remove it with
/// `defer { scratch.remove() }`; deinit is only a fallback (Swift may release a local early).
final class Scratch {
    let dir: URL

    init() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("xs-extract-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { dir.appendingPathComponent(name).path }
    func remove() { try? FileManager.default.removeItem(at: dir) }
    deinit { remove() }
}

/// Three pages: text, blank (no text layer), text.
func makePDF(_ path: String) {
    let out = NSMutableData()
    var media = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(consumer: CGDataConsumer(data: out)!, mediaBox: &media, nil)!
    for line in ["第一页 合同 数据共享 ABC", nil, "第三页 预算 2026"] as [String?] {
        ctx.beginPDFPage(nil)
        if let line {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (line as NSString).draw(at: NSPoint(x: 40, y: 740), withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
            NSGraphicsContext.restoreGraphicsState()
        }
        ctx.endPDFPage()
    }
    ctx.closePDF()
    try! (out as Data).write(to: URL(fileURLWithPath: path))
}

struct AnchorJSON: Decodable { var start: Int; var kind: String; var page: Int? }
struct PageJSON: Decodable { var page: Int; var state: String }

@Test func pdfPagesAnchorsAndStates() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let path = scratch.path("three.pdf")
    makePDF(path)
    let r = try Extractor.extract(path: path, limits: ExtractionLimits())
    #expect(r.method == "pdfkit")
    #expect(r.text.contains("数据共享") && r.text.contains("预算 2026"))
    let anchors = try JSONDecoder().decode([AnchorJSON].self, from: Data(r.anchorsJSON.utf8))
    #expect(anchors.map(\.page) == [1, 2, 3])
    // Anchor offsets are Unicode scalar offsets into the text.
    let scalars = Array(r.text.unicodeScalars)
    let third = String(String.UnicodeScalarView(scalars[anchors[2].start...]))
    #expect(third.hasPrefix("第三页"))
    let pages = try JSONDecoder().decode([PageJSON].self, from: Data(r.pagesJSON.utf8))
    #expect(pages.map(\.state) == ["complete", "waiting_ocr", "complete"])
    #expect(r.state == "partial")
    #expect(r.warnings.contains { $0.contains("1 页") })
}

@Test func docFallsBackToAttributedString() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let path = scratch.path("legacy.doc")
    let source = NSAttributedString(string: "旧版 Word 文档\n\n第二段 合同金额 100 万元\n")
    let data = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.docFormat])
    try data.write(to: URL(fileURLWithPath: path))
    let r = try Extractor.extract(path: path, limits: ExtractionLimits())
    // AppKit writes a MiniFAT our OLE reader refuses: the Word 97 reader fails, AppKit reads it.
    #expect(r.method == "nsattributedstring")
    #expect(r.extractorVersion == Extractor.docVersion)
    #expect(r.text.contains("第二段 合同金额 100 万元"))
    let anchors = try JSONDecoder().decode([AnchorJSON].self, from: Data(r.anchorsJSON.utf8))
    #expect(anchors.map(\.kind) == ["paragraph", "paragraph"])
}

@Test func textDocxAndRefusals() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let txt = scratch.path("notes.md")
    try "# 会议纪要\n数据共享方案".write(toFile: txt, atomically: true, encoding: .utf8)
    let r = try Extractor.extract(path: txt, limits: ExtractionLimits())
    #expect(r.method == "text/utf-8" && r.state == "complete")
    let docx = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Tests/Fixtures/m0/structure.docx").standardized.path
    let d = try Extractor.extract(path: docx, limits: ExtractionLimits())
    #expect(d.method == "docx" && !d.text.isEmpty && d.anchorsJSON.contains("paragraph"))
    #expect(throws: ExtractionError.unsupported("png")) { try Extractor.extract(path: scratch.path("a.png"), limits: ExtractionLimits()) }
    let pdf = scratch.path("big.pdf")
    makePDF(pdf)
    #expect(throws: ExtractionError.tooLarge(10)) { try Extractor.extract(path: pdf, limits: ExtractionLimits(maxFileBytes: 10)) }
}

@Test func workerExtractsAndSurvivesHangsAndCrashes() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    #expect(FileManager.default.isExecutableFile(atPath: workerURL.path), "\(workerURL.path)")
    let worker = ExtractionWorker(executable: workerURL, environment: ["XS_EXTRACT_FAULTS": "1"])
    defer { worker.stop() }
    let txt = scratch.path("w.txt")
    try "工作进程 提取 测试".write(toFile: txt, atomically: true, encoding: .utf8)
    guard case .extracted(let r) = worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10) else { Issue.record("no result"); return }
    #expect(r.text == "工作进程 提取 测试")
    let firstPid = worker.pid

    // Hung parser: killed at the timeout, not later.
    let start = Date()
    #expect(worker.extract(path: txt, limits: ExtractionLimits(), timeout: 0.5, fault: "hang") == .timedOut)
    #expect(Date().timeIntervalSince(start) < 3)
    if let firstPid { #expect(kill(firstPid, 0) != 0, "hung worker is gone") }

    // Crashing parser.
    #expect(worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10, fault: "crash") == .crashed)

    // Errors for a single file don't kill the worker; next requests restart it as needed.
    #expect(worker.extract(path: scratch.path("missing.pdf"), limits: ExtractionLimits(), timeout: 10) != .crashed)
    guard case .extracted = worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10) else { Issue.record("not restarted"); return }
    #expect(worker.restarts == 2)

    // Let go while idle: the next request starts a process again, not counted as a restart.
    let pid = worker.pid
    worker.stop(idle: true)
    #expect(worker.pid == nil)
    if let pid { #expect(kill(pid, 0) != 0, "idle worker is gone") }
    guard case .extracted = worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10) else { Issue.record("not started again"); return }
    #expect(worker.pid != nil && worker.restarts == 2)
}

@Test func slidesDispatchThroughRust() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let dir = scratch.path("deck")
    try FileManager.default.createDirectory(atPath: dir + "/ppt/slides", withIntermediateDirectories: true)
    let slide = #"<p:sld xmlns:p="p" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:p><a:r><a:t>季度汇报 预算</a:t></a:r></a:p></p:sld>"#
    try slide.write(toFile: dir + "/ppt/slides/slide1.xml", atomically: true, encoding: .utf8)
    let pptx = scratch.path("deck.pptx")
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = URL(fileURLWithPath: dir)
    zip.arguments = ["-qr", pptx, "ppt"]
    try zip.run()
    zip.waitUntilExit()
    #expect(ExtractionKind.of(name: "deck.PPTX") == .slide && ExtractionKind.of(name: "a.xls") == .sheet && ExtractionKind.of(name: "a.ofd") == .ofd)
    let r = try Extractor.extract(path: pptx, limits: ExtractionLimits())
    #expect(r.method == "pptx" && r.text.contains("季度汇报 预算"))
    #expect(r.anchorsJSON.contains(#""kind":"slide""#) && r.anchorsJSON.contains(#""slide":1"#))
}

@Test func rtfAndHtmlDispatch() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let rtf = scratch.path("memo.rtf")
    let source = NSAttributedString(string: "备忘录\n\n合同金额 100 万元\n")
    let data = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    try data.write(to: URL(fileURLWithPath: rtf))
    let r = try Extractor.extract(path: rtf, limits: ExtractionLimits())
    #expect(r.method == "rtf" && r.text.contains("合同金额 100 万元") && r.anchorsJSON.contains("paragraph"))
    let html = scratch.path("page.HTML")
    try "<html><script>var a=1</script><body><h1>标题</h1><p>正文 &amp; 附件</p></body></html>".write(toFile: html, atomically: true, encoding: .utf8)
    let h = try Extractor.extract(path: html, limits: ExtractionLimits())
    #expect(h.method == "html/utf-8" && h.text == "标题\n正文 & 附件\n")
    #expect(ExtractionKind.of(name: "a.css") == .text && ExtractionKind.of(name: "b.epub") == .ebook)
}

@Test func archiveMembersGoThroughTheirExtractors() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let dir = scratch.path("pack")
    try FileManager.default.createDirectory(atPath: dir + "/资料", withIntermediateDirectories: true)
    let docx = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Tests/Fixtures/m0/structure.docx").standardized.path
    try FileManager.default.copyItem(atPath: docx, toPath: dir + "/资料/结构.docx")
    try "包内文本 合同编号 HT-01\n".write(toFile: dir + "/说明.txt", atomically: true, encoding: .utf8)
    try "ignored".write(toFile: dir + "/图.png", atomically: true, encoding: .utf8)
    let zipPath = scratch.path("pack.zip")
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = URL(fileURLWithPath: dir)
    zip.arguments = ["-qr", zipPath, "资料", "说明.txt", "图.png"]
    try zip.run()
    zip.waitUntilExit()
    let r = try Extractor.extract(path: zipPath, limits: ExtractionLimits())
    #expect(r.method == "archive" && r.state == "complete")
    #expect(r.text.contains("合同编号 HT-01"))
    let anchors = ((try JSONSerialization.jsonObject(with: Data(r.anchorsJSON.utf8))) as? [[String: Any]] ?? [])
    let members = anchors.filter { $0["kind"] as? String == "member" }.compactMap { $0["name"] as? String }
    #expect(Set(members) == ["资料/结构.docx", "说明.txt"])
    // The docx member's paragraphs keep their kind, shifted into the joined text.
    #expect(anchors.contains { $0["kind"] as? String == "paragraph" })
}

@Test func archiveWithIncompleteMemberIsPartial() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let dir = scratch.path("incomplete")
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try "完整的文本".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
    makePDF(dir + "/scan.pdf")  // has a page without a text layer
    let zipPath = dir + "/pack.zip"
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = URL(fileURLWithPath: dir)
    zip.arguments = ["-q", zipPath, "a.txt", "scan.pdf"]
    try zip.run()
    zip.waitUntilExit()
    let r = try Extractor.extract(path: zipPath, limits: ExtractionLimits())
    #expect(r.state == "partial")
    #expect(r.warnings.contains { $0.contains("scan.pdf") })
    #expect(r.text.contains("完整的文本"))
}

@Test func cancelThenStopNeverHangs() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let txt = scratch.path("cancel.txt")
    try "x".write(toFile: txt, atomically: true, encoding: .utf8)
    let start = Date()
    for i in 0..<60 {
        let worker = ExtractionWorker(executable: workerURL, environment: ["XS_EXTRACT_FAULTS": "1"])
        #expect(worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10) != .crashed)
        // Vary the gap: the process may end just before, during or after `stop` looks at it.
        worker.cancel()
        if i % 3 == 1 { usleep(200) } else if i % 3 == 2 { usleep(2000) }
        worker.stop()
        #expect(worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10) == .cancelled)
    }
    #expect(Date().timeIntervalSince(start) < 30)
}

@Test func workerOverItsMemoryLimitIsKilled() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let txt = scratch.path("hog.txt")
    try "x".write(toFile: txt, atomically: true, encoding: .utf8)
    let worker = ExtractionWorker(executable: workerURL, environment: ["XS_EXTRACT_FAULTS": "1"])
    defer { worker.stop() }
    worker.memoryLimit = 100 << 20
    #expect(worker.extract(path: txt, limits: ExtractionLimits(), timeout: 20, fault: "hog") == .tooMuchMemory)
    #expect(worker.extract(path: txt, limits: ExtractionLimits(), timeout: 10) != .crashed, "the next file gets a new process")
}

@Test func everyKindRespectsTheTextBudget() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let limits = ExtractionLimits(maxFileBytes: 1 << 20, maxUnpackedBytes: 40)
    // Plain RTF, more text than the budget; 中 is three bytes, so the cut lands inside a character.
    let rtf = scratch.path("budget.rtf")
    let long = NSAttributedString(string: String(repeating: "中文段落内容\n", count: 50))
    try long.rtf(from: NSRange(location: 0, length: long.length))!.write(to: URL(fileURLWithPath: rtf))
    let r = try Extractor.extract(path: rtf, limits: limits)
    #expect(r.text.utf8.count <= 40 && !r.text.isEmpty)
    #expect(r.state == "partial" && r.warnings.contains { $0.contains("超过上限") })
    let anchors = try JSONSerialization.jsonObject(with: Data(r.anchorsJSON.utf8)) as! [[String: Any]]
    #expect(anchors.allSatisfy { ($0["start"] as! Int) < r.text.unicodeScalars.count })
    // PDF: stops between pages.
    let pdf = scratch.path("budget.pdf")
    makePDF(pdf)
    let p = try Extractor.extract(path: pdf, limits: ExtractionLimits(maxFileBytes: 1 << 20, maxUnpackedBytes: 10))
    #expect(p.text.utf8.count <= 10 && p.state == "partial")
    // Enough room: untouched.
    let whole = try Extractor.extract(path: pdf, limits: ExtractionLimits())
    #expect(whole.text.utf8.count > 10 && !whole.warnings.contains { $0.contains("超过上限") })
}

/// Scratch left by a killed worker goes once it is older than any extraction; a fresh one
/// (an extraction running now) stays.
@Test func staleArchiveScratchIsRemoved() throws {
    let tmp = FileManager.default.temporaryDirectory
    let old = tmp.appendingPathComponent(Extractor.scratchPrefix + "test-old-\(UUID().uuidString)")
    let fresh = tmp.appendingPathComponent(Extractor.scratchPrefix + "test-new-\(UUID().uuidString)")
    for d in [old, fresh] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    defer { for d in [old, fresh] { try? FileManager.default.removeItem(at: d) } }
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old.path)
    Extractor.removeStaleArchiveScratch()
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(FileManager.default.fileExists(atPath: fresh.path))
}

/// Opening an archive member unpacks it in the worker process, not in the caller.
@Test func workerUnpacksOneArchiveMember() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let dir = scratch.path("member-zip")
    try FileManager.default.createDirectory(atPath: dir + "/docs", withIntermediateDirectories: true)
    try "成员 内容".write(toFile: dir + "/docs/note.txt", atomically: true, encoding: .utf8)
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = URL(fileURLWithPath: dir)
    zip.arguments = ["-qr", "pack.zip", "docs"]
    try zip.run()
    zip.waitUntilExit()
    let worker = ExtractionWorker(executable: workerURL)
    defer { worker.stop() }
    let dest = dir + "/out"
    try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true)
    guard case .unpacked(let file) = worker.extractMember(path: dir + "/pack.zip", member: "docs/note.txt", dest: dest, maxBytes: 1 << 20, timeout: 10) else {
        Issue.record("not unpacked"); return
    }
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "成员 内容")
    #expect(file.hasPrefix(dest))
    guard case .notUnpacked(.failed) = worker.extractMember(path: dir + "/pack.zip", member: "docs/missing.txt", dest: dest, maxBytes: 1 << 20, timeout: 10) else {
        Issue.record("missing member should fail"); return
    }
}

@Test func openDocumentTextDispatchesToItsParser() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    // AppKit writes real OpenDocument text: what LibreOffice and Pages produce.
    let path = scratch.path("plan.odt")
    let source = NSAttributedString(string: "项目计划\n\n第二段 验收标准 支付条件\n")
    let data = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.openDocument])
    try data.write(to: URL(fileURLWithPath: path))
    let r = try Extractor.extract(path: path, limits: ExtractionLimits())
    #expect(r.method == "odt" && r.state == "complete" && r.extractorVersion == Extractor.separateVersion("odf"))
    #expect(r.text.contains("项目计划") && r.text.contains("第二段 验收标准 支付条件"))
    let anchors = try JSONDecoder().decode([AnchorJSON].self, from: Data(r.anchorsJSON.utf8))
    #expect(anchors.map(\.kind) == ["paragraph", "paragraph"])
}

@Test func emailDispatchesThroughRust() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let path = scratch.path("weekly.eml")
    try "Subject: 周报\r\nFrom: a@example.com\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n本周完成验收。\r\n".write(toFile: path, atomically: true, encoding: .utf8)
    #expect(ExtractionKind.of(path: path) == .email && ExtractionKind.of(path: "x.EMLX") == .email)
    let r = try Extractor.extract(path: path, limits: ExtractionLimits())
    #expect(r.method == "email" && r.state == "complete" && r.extractorVersion == Extractor.version(of: .email))
    #expect(r.text == "主题：周报\n发件人：a@example.com\n本周完成验收。\n")
}

@Test func xmindDispatchesThroughRust() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let dir = scratch.path("xmind")
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try #"[{"id":"s","title":"画布 1","rootTopic":{"id":"r","title":"验收","children":{"attached":[{"id":"a","title":"支付条件"}]}}}]"#
        .write(toFile: dir + "/content.json", atomically: true, encoding: .utf8)
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = URL(fileURLWithPath: dir)
    zip.arguments = ["-q", "plan.xmind", "content.json"]
    try zip.run()
    zip.waitUntilExit()
    #expect(ExtractionKind.of(path: dir + "/plan.xmind") == .mindmap)
    let r = try Extractor.extract(path: dir + "/plan.xmind", limits: ExtractionLimits())
    #expect(r.method == "xmind" && r.state == "complete" && r.extractorVersion == Extractor.version(of: .mindmap))
    #expect(r.text == "画布 1\n验收\n支付条件\n")
}

@Test func fictionBookSharesTheEbookType() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    let path = scratch.path("novel.fb2")
    try #"<?xml version="1.0" encoding="utf-8"?><FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"><body><section><title><p>第一章</p></title><p>出发</p></section></body></FictionBook>"#
        .write(toFile: path, atomically: true, encoding: .utf8)
    #expect(ExtractionKind.of(path: path) == .ebook)
    let r = try Extractor.extract(path: path, limits: ExtractionLimits())
    #expect(r.method == "fb2" && r.state == "complete" && r.extractorVersion == Extractor.separateVersion("fb2"))
    #expect(r.text == "第一章\n出发\n")
}

@Test func contentDecidesOverAMisleadingExtension() throws {
    let scratch = Scratch()
    defer { scratch.remove() }
    func check(_ name: String, _ data: Data, method: String, contains text: String, kind: ExtractionKind) throws {
        let path = scratch.path(name)
        try data.write(to: URL(fileURLWithPath: path))
        let r = try Extractor.extract(path: path, limits: ExtractionLimits())
        #expect(r.method == method, "\(name): \(r.method)")
        #expect(r.text.contains(text), "\(name): \(r.text)")
        #expect(r.extractorVersion == Extractor.version(of: kind), "\(name)")
    }
    // Word 97 saved as .docx (AppKit's own reader takes it: see docFallsBackToAttributedString).
    let source = NSAttributedString(string: "伪装的 Word 97 文档 合同\n")
    let word = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.docFormat])
    try check("old.docx", word, method: "word97:nsattributedstring", contains: "伪装的 Word 97", kind: .docx)
    // RTF saved as .doc.
    let rtf = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    try check("rich.doc", rtf, method: "rtf:rtf", contains: "伪装的", kind: .doc)
    // An OOXML package under an old extension.
    let docx = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Tests/Fixtures/m0/structure.docx").standardized
    try check("package.doc", try Data(contentsOf: docx), method: "docx:docx", contains: "表格单元格", kind: .doc)
    // Excel 2003 XML, an HTML table and an MHTML web page, all named .xls.
    let xml = #"""
        <?xml version="1.0"?>
        <?mso-application progid="Excel.Sheet"?>
        <Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
         <Worksheet ss:Name="名单"><Table><Row><Cell><Data ss:Type="String">人员保险</Data></Cell><Cell><Data ss:Type="Number">12</Data></Cell></Row></Table></Worksheet>
        </Workbook>
        """#
    try check("sheet2003.xls", Data(xml.utf8), method: "excel_xml:excel2003xml", contains: "人员保险\t12", kind: .sheet)
    try check("page.xls", Data("<html><body><table><tr><td>工资表</td></tr></table></body></html>".utf8), method: "html:html/utf-8", contains: "工资表", kind: .sheet)
    let mht = "MIME-Version: 1.0\r\nContent-Type: multipart/related; boundary=\"B\"\r\n\r\n--B\r\nContent-Location: file:///C:/x/sheet001.htm\r\nContent-Type: text/html; charset=\"utf-8\"\r\n\r\n<html><body><table><tr><td>验收清单</td></tr></table></body></html>\r\n--B--\r\n"
    try check("web.xls", Data(mht.utf8), method: "web_archive:mhtml", contains: "验收清单", kind: .sheet)
}
