import AppKit
import ContentEngine
import Foundation
import os
import Testing
@testable import Catalog
import XSearchCore

final class IndexerLocator {}

var extractWorker: URL {
    Bundle(for: IndexerLocator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("xs-extract")
}

/// Name service + indexer over one sandbox; content folder is `docs`.
final class Pipeline {
    let box: Sandbox
    let names: NameService
    var indexer: ContentIndexer

    init(_ label: String, configure: (ContentIndexer) -> Void = { _ in }) throws {
        box = try Sandbox(label)
        names = NameService(directory: box.data, home: "/nonexistent-home")
        indexer = ContentIndexer(directory: box.data, workerExecutable: extractWorker, workers: 2, environment: ["XS_EXTRACT_FAULTS": "1"])
        configure(indexer)
    }

    func start() throws {
        try FileManager.default.createDirectory(atPath: box.p("docs"), withIntermediateDirectories: true)
        names.start(scope: box.scope, content: ContentScope(folders: [box.p("docs")]))
        #expect(names.waitUntilIdle())
        try indexer.start()
    }

    func restartIndexer(configure: (ContentIndexer) -> Void = { _ in }) throws {
        indexer.stop()
        indexer = ContentIndexer(directory: box.data, workerExecutable: extractWorker, workers: 2, environment: ["XS_EXTRACT_FAULTS": "1"])
        configure(indexer)
        try indexer.start()
    }

    /// Catalog applied, every task finished (including back-off retries).
    func settle(timeout: TimeInterval = 30) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            names.waitUntilIdle(timeout: 5)
            indexer.waitUntilIdle(timeout: 5)
            if indexer.status.pending == 0 && names.contentTasks().isEmpty { return true }
            usleep(50_000)
        }
        return false
    }

    /// FSEvents arrive asynchronously: settle repeatedly until the condition holds.
    func until(timeout: TimeInterval = 20, _ condition: () throws -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = settle(timeout: 5)
            if (try? condition()) == true { return true }
            usleep(100_000)
        }
        return false
    }

    func search(_ q: String, dirs: [String] = [], names: [[String]] = []) throws -> Set<String> {
        let index = try ContentIndex.open(path: indexer.indexURL.path)
        let s = try index.search(query: q, mode: .loose, filters: SearchFilters(dirs: dirs, exts: [], scopes: [], names: names))
        var out = Set<String>()
        while true {
            let b = try s.next(budgetMs: 1000, maxHits: 1000)
            out.formUnion(b.hits.map(\.name))
            if b.done { return out }
        }
    }

    func stop() {
        indexer.stop()
        names.shutdown()
    }
}

func writeDoc(_ path: String, _ text: String) throws {
    let s = NSAttributedString(string: text)
    try s.data(from: NSRange(location: 0, length: s.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.docFormat])
        .write(to: URL(fileURLWithPath: path))
}

func writePDF(_ path: String, _ text: String) {
    let out = NSMutableData()
    var media = CGRect(x: 0, y: 0, width: 595, height: 842)
    let ctx = CGContext(consumer: CGDataConsumer(data: out)!, mediaBox: &media, nil)!
    ctx.beginPDFPage(nil)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    (text as NSString).draw(at: NSPoint(x: 40, y: 740), withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
    NSGraphicsContext.restoreGraphicsState()
    ctx.endPDFPage()
    ctx.closePDF()
    try! (out as Data).write(to: URL(fileURLWithPath: path))
}

@Test func endToEndNewFileSearchableAndUpdated() throws {
    let p = try Pipeline("e2e")
    defer { p.stop() }
    try p.box.write("docs/notes.txt", "会议纪要 纪要独有词 alpha")
    try writeDoc(p.box.p("docs/legacy.doc"), "旧版文档 合同金额 beta")
    writePDF(p.box.p("docs/scan.pdf"), "PDF 文字层 预算 gamma")
    try FileManager.default.copyItem(atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Tests/Fixtures/m0/structure.docx").standardized.path,
                                     toPath: p.box.p("docs/structure.docx"))
    try p.box.write("docs/broken.docx", "not a zip")
    try p.box.write("outside.txt", "纪要独有词 outside")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("纪要独有词") == ["notes.txt"])
    #expect(try p.search("合同金额") == ["legacy.doc"])
    #expect(try p.search("预算") == ["scan.pdf"])
    #expect(try !p.search("a").isEmpty)
    #expect(p.indexer.status.failed == 1, "broken.docx is recorded as failed")

    // New file → searchable; edit → old text gone; move → dir filter; delete → gone.
    try p.box.write("docs/new.md", "新建文件 delta")
    try "会议纪要 已修改 epsilon".write(toFile: p.box.p("docs/notes.txt"), atomically: true, encoding: .utf8)
    #expect(p.until { try p.search("delta") == ["new.md"] && p.search("epsilon") == ["notes.txt"] })
    #expect(try p.search("纪要独有词").isEmpty)
    try p.box.mkdir("docs/sub")
    try p.box.mv("docs/new.md", "docs/sub/new.md")
    try p.box.rm("docs/legacy.doc")
    #expect(p.until { try p.search("delta", dirs: [p.box.p("docs/sub")]) == ["new.md"] && p.search("合同金额").isEmpty })
    // Moved out of the content folder → removed from the content index.
    try p.box.mv("docs/sub/new.md", "moved-out.md")
    #expect(p.until { try p.search("delta").isEmpty })
}

@Test(arguments: ContentIndexer.Fault.allCases)
func crashAtEveryCommitStepRecovers(fault: ContentIndexer.Fault) throws {
    var armed = true
    let p = try Pipeline("crash-\(fault.rawValue)") { ix in
        ix.fault = { f in
            guard armed, f == fault else { return false }
            armed = false
            return true
        }
    }
    defer { p.stop() }
    for i in 1...6 { try p.box.write("docs/f\(i).txt", "文件\(i) 版本一 token\(i)a") }
    try p.start()
    // Wait for the simulated crash.
    let deadline = Date().addingTimeInterval(20)
    while p.indexer.status.running && Date() < deadline { usleep(20_000) }
    #expect(!p.indexer.status.running, "indexer crashed at \(fault)")
    // A change while the indexer is down.
    try "文件1 版本二 token1b".write(toFile: p.box.p("docs/f1.txt"), atomically: true, encoding: .utf8)
    try p.restartIndexer()
    #expect(p.until { try p.search("token1b") == ["f1.txt"] })
    #expect(try p.search("token1a").isEmpty, "old version must not survive")
    for i in 2...6 { #expect(try p.search("token\(i)a") == ["f\(i).txt"], "file \(i) after \(fault)") }
}

@Test func nameFilterNarrowsIndexedContent() throws {
    let p = try Pipeline("namefilter")
    defer { p.stop() }
    try p.box.write("docs/验收报告.txt", "支付条件 按里程碑")
    try p.box.write("docs/合同草稿.txt", "支付条件 一次付清")
    try p.box.write("docs/Notes.md", "支付条件 待定")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("支付条件") == ["验收报告.txt", "合同草稿.txt", "Notes.md"])
    let q = ContentQuery.parse("支付条件 name:验收;notes", home: "/")
    #expect(try p.search(q.expression, names: q.names) == ["验收报告.txt", "Notes.md"])
    #expect(try p.search("支付条件", names: [["*.md"]]) == ["Notes.md"])
    #expect(try p.search("支付条件", names: [["合同"], ["验收"]]).isEmpty)
}

@Test func pausedIndexerQueuesAndResumes() throws {
    let p = try Pipeline("pause") { $0.setPaused(true) }
    defer { p.stop() }
    try p.box.write("docs/a.txt", "暂停期间 sigma")
    try p.start()
    // Paused: the task waits, nothing is extracted, and the index stays readable.
    #expect(!p.indexer.waitUntilIdle(timeout: 1.5))
    #expect(p.indexer.status.paused && p.indexer.status.pending == 1)
    #expect(try p.search("sigma").isEmpty)
    // Resumed: what queued meanwhile is extracted.
    p.indexer.setPaused(false)
    #expect(p.settle())
    #expect(!p.indexer.status.paused)
    #expect(try p.search("sigma") == ["a.txt"])
    // Pausing again holds a new change back until the next resume.
    p.indexer.setPaused(true)
    try p.box.write("docs/b.txt", "第二个 tau")
    #expect(p.until { p.indexer.status.pending == 1 })
    #expect(try p.search("tau").isEmpty)
    p.indexer.setPaused(false)
    #expect(p.until { try p.search("tau") == ["b.txt"] })
}

@Test func idleWorkersExitAndStartAgain() throws {
    let p = try Pipeline("idleworkers") { $0.workerIdleTimeout = 0.5 }
    defer { p.stop() }
    try p.box.write("docs/a.txt", "空闲之前 omega")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("omega") == ["a.txt"])
    // Nothing more to extract: the processes exit on their own.
    #expect(p.until(timeout: 10) { p.indexer.runningWorkers == 0 })
    // The next change starts them again.
    try p.box.write("docs/b.txt", "空闲之后 psi")
    #expect(p.until { try p.search("psi") == ["b.txt"] })
}

@Test func clearedContentIndexWaitsWhilePaused() throws {
    let p = try Pipeline("clear")
    defer { p.stop() }
    try p.box.write("docs/a.txt", String(repeating: "清除之前 upsilon ", count: 2000))
    try p.box.write("docs/b.txt", "另一个 upsilon")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("upsilon") == ["a.txt", "b.txt"])
    let before = IndexStorage.measure(in: p.box.data).content
    // Paused, then cleared: the old files are gone at once, everything waits in the queue.
    p.indexer.setPaused(true)
    try p.indexer.clearContentIndex()
    let content = p.box.data.appendingPathComponent("content")
    #expect(try FileManager.default.contentsOfDirectory(atPath: content.path) == [p.indexer.status.instanceId])
    #expect(IndexStorage.measure(in: p.box.data).content < before)
    #expect(p.indexer.status.pending == 2 && p.indexer.status.indexed == 0)
    #expect(try p.search("upsilon").isEmpty)
    p.indexer.setPaused(false)
    #expect(p.settle())
    #expect(try p.search("upsilon") == ["a.txt", "b.txt"])
}

@Test func reindexAndRetryFailedQueueFreshTasks() throws {
    let failing = OSAllocatedUnfairLock(initialState: true)
    let extracted = OSAllocatedUnfairLock(initialState: [String]())
    let p = try Pipeline("retry") { ix in
        // A crash, not a hang: no time limit that a busy machine could also trip for good.txt.
        ix.backoffBase = 0.05
        ix.maxAttempts = 2
        ix.workerFault = { path in path.hasSuffix("bad.txt") && failing.withLock { $0 } ? "crash" : nil }
        ix.afterExtract = { path in extracted.withLock { $0.append((path as NSString).lastPathComponent) } }
    }
    defer { p.stop() }
    try p.box.write("docs/bad.txt", "坏文件 phi")
    try p.box.write("docs/good.txt", "好文件 chi")
    try p.start()
    #expect(p.settle(timeout: 30))
    #expect(p.indexer.status.failed == 1)
    #expect(try p.search("phi").isEmpty)
    // Settings lists it, with its path and the reason.
    let failed = p.names.failedExtractions()
    #expect(failed.map { ($0.path as NSString).lastPathComponent } == ["bad.txt"])
    #expect(failed.first?.reason.contains("崩溃") == true && failed.first?.path == p.box.p("docs/bad.txt"))
    // Retry: the quarantined file gets a fresh task and, the fault gone, is indexed.
    failing.withLock { $0 = false }
    let badId = try #require(failed.first?.id)
    p.indexer.setPaused(true)  // keeps the task queued long enough to see it
    #expect(try p.indexer.retryFailed() == 1)
    #expect(p.names.pendingContent([badId, 999_999]) == [badId])
    p.indexer.setPaused(false)
    #expect(p.settle())
    #expect(p.names.pendingContent([badId]).isEmpty)
    #expect(p.indexer.status.failed == 0)
    #expect(try p.search("phi") == ["bad.txt"])
    #expect(p.names.failedExtractions().isEmpty)
    // Reindex: an unchanged file is extracted again; ids outside the content scope are skipped.
    let before = extracted.withLock { $0.filter { $0 == "good.txt" }.count }
    let id = try #require(contentFileId(p, "good.txt"))
    #expect(try p.indexer.reindex(fileIds: [id, 999_999]) == 1)
    #expect(p.settle())
    #expect(extracted.withLock { $0.filter { $0 == "good.txt" }.count } == before + 1)
    #expect(try p.search("chi") == ["good.txt"])
}

private func contentFileId(_ p: Pipeline, _ name: String) -> Int64? {
    p.names.search(NameQuery.parse(name, home: "/nonexistent-home"), limit: 10).hits.first { $0.name == name }?.fileId
}

@Test func rescanListsTheFolderAgain() throws {
    let p = try Pipeline("rescan")
    defer { p.stop() }
    try p.box.write("docs/one.txt", "x")
    try p.start()
    #expect(p.settle())
    let before = p.names.rescanOps
    p.names.rescan(p.box.p("docs"))
    p.names.rescan()
    #expect(p.names.waitUntilIdle())
    #expect(p.names.rescanOps == before + 2)
    #expect(p.names.status.phase == .ready)
}

@Test func hungParserIsQuarantined() throws {
    let p = try Pipeline("hang") { ix in
        ix.baseTimeout = 0.4
        ix.backoffBase = 0.05
        ix.maxAttempts = 2
        ix.workerFault = { $0.hasSuffix("hang.txt") ? "hang" : nil }
    }
    defer { p.stop() }
    try p.box.write("docs/hang.txt", "永远卡住")
    try p.box.write("docs/fine.txt", "正常文件 omega")
    try p.start()
    #expect(p.settle(timeout: 30))
    #expect(try p.search("omega") == ["fine.txt"])
    #expect(try p.search("卡住").isEmpty)
    #expect(p.indexer.status.failed == 1)
}

@Test func changeDuringExtractionIsRetried() throws {
    var changed = false
    var box: Sandbox?
    let p = try Pipeline("midflight") { ix in
        ix.afterExtract = { path in
            guard !changed, path.hasSuffix("live.txt"), let box else { return }
            changed = true
            try? "第二版 newer".write(toFile: box.p("docs/live.txt"), atomically: false, encoding: .utf8)
        }
    }
    box = p.box
    defer { p.stop() }
    try p.box.write("docs/live.txt", "第一版 older")
    try p.start()
    #expect(p.settle())
    #expect(changed)
    #expect(try p.search("older").isEmpty)
    #expect(try p.search("newer") == ["live.txt"])
}

@Test func diagnosisExplainsEachCase() throws {
    let p = try Pipeline("diag")
    defer { p.stop() }
    try p.box.write("docs/ok.txt", "正常 文件")
    try p.box.write("docs/bad.docx", "not a zip")
    try p.box.write("docs/photo.png", "x")
    try p.box.write("outside.txt", "范围外")
    try p.start()
    #expect(p.settle())
    func verdict(_ rel: String, _ label: String) -> NameService.DiagnosisItem.Level? {
        p.names.diagnose(p.box.p(rel)).first { $0.label == label }?.level
    }
    #expect(verdict("docs/ok.txt", "提取状态") == .ok)
    #expect(verdict("docs/ok.txt", "文件名范围") == .ok)
    #expect(verdict("docs/bad.docx", "提取状态") == .problem)
    #expect(p.names.diagnose(p.box.p("docs/bad.docx")).last { $0.label == "提取状态" }?.detail.contains("提取失败") == true)
    #expect(verdict("docs/photo.png", "内容范围") == .problem)
    #expect(verdict("outside.txt", "内容范围") == .problem)
    #expect(p.names.diagnose(p.box.p("missing.txt")).first?.label == "文件")
}

@Test func identicalContentReusesExtraction() throws {
    let p = try Pipeline("cache")
    defer { p.stop() }
    try p.box.write("docs/a.txt", "缓存复用 独有内容 kappa")
    try p.start()
    #expect(p.settle())
    #expect(p.indexer.cacheHits == 0)
    try FileManager.default.copyItem(atPath: p.box.p("docs/a.txt"), toPath: p.box.p("docs/copy.txt"))
    try p.box.mkdir("docs/sub")
    try p.box.mv("docs/a.txt", "docs/sub/a.txt")
    #expect(p.until { try p.search("kappa") == ["copy.txt", "a.txt"] })
    #expect(p.indexer.cacheHits >= 2, "copy and move served from the cache: \(p.indexer.cacheHits)")
}

@Test func rebuildSwitchesInstanceAfterCatchingUp() throws {
    let p = try Pipeline("rebuild") { $0.oldInstanceGrace = 0 }
    defer { p.stop() }
    for i in 1...5 { try p.box.write("docs/r\(i).txt", "重建 文件\(i) lambda\(i)") }
    try p.start()
    #expect(p.settle())
    let old = p.indexer.indexURL
    // Checked while the rebuild is extracting: right after the call it may already have finished.
    nonisolated(unsafe) var during: Set<String> = []
    p.indexer.afterExtract = { _ in
        if during.isEmpty, let hits = try? p.search("lambda3") { during = hits }
    }
    try p.indexer.rebuildContentIndex()
    #expect(p.until { !p.indexer.isRebuilding })
    p.indexer.afterExtract = nil
    #expect(during == ["r3.txt"], "readers keep the old instance meanwhile")
    #expect(p.indexer.indexURL != old)
    #expect(!FileManager.default.fileExists(atPath: old.path), "old instance removed")
    for i in 1...5 { #expect(try p.search("lambda\(i)") == ["r\(i).txt"]) }
}

@Test func extractorUpgradeReindexesOnlyThatType() throws {
    let p = try Pipeline("upgrade")
    defer { p.stop() }
    try p.box.write("docs/t.txt", "文本 mu")
    writePDF(p.box.p("docs/d.pdf"), "PDF nu")
    try p.start()
    #expect(p.settle())
    p.indexer.stop()
    // Pretend the text extractor was older when these files were indexed.
    let catalog = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    var versions = ContentIndexer.extractorFingerprint()
    versions["text"] = 0
    try catalog.setMeta("content_extractors", String(decoding: try JSONEncoder().encode(versions), as: UTF8.self))
    try p.restartIndexer()
    let tasks = p.names.contentTasks().compactMap { $0.path.map { ($0 as NSString).lastPathComponent } }
    #expect(tasks == ["t.txt"], "\(tasks)")
    #expect(p.settle())
    #expect(try p.search("mu") == ["t.txt"] && p.search("nu") == ["d.pdf"])
}

@Test func betterDetectionRetriesOnlyFailedFiles() throws {
    let p = try Pipeline("sniff")
    defer { p.stop() }
    try p.box.write("docs/t.txt", "文本 mu")
    try p.box.write("docs/broken.docx", "not a package")
    try p.box.write("docs/~$t.docx", "\u{5}admin")
    try p.start()
    #expect(p.settle())
    p.indexer.stop()
    let catalog = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let state = { (name: String) in try catalog.db.prepare("SELECT in_content, content_state FROM files WHERE name = ?").bind(name).first { ($0.int(0), $0.int(1)) } }
    #expect(try state("~$t.docx")?.0 == 0, "an Office lock file is no content")
    #expect(try state("broken.docx")?.1 == 4)
    // A catalog from before detection existed: the lock file was content and failed too.
    try catalog.db.exec("UPDATE files SET in_content = 1, content_state = 4 WHERE name = '~$t.docx'")
    var versions = ContentIndexer.extractorFingerprint()
    versions.removeValue(forKey: ContentIndexer.sniffKey)
    try catalog.setMeta("content_extractors", String(decoding: try JSONEncoder().encode(versions), as: UTF8.self))
    try p.restartIndexer()
    let tasks = p.names.contentTasks().map { (($0.path ?? "") as NSString).lastPathComponent + ":\($0.task.kind)" }.sorted()
    #expect(tasks == ["broken.docx:1", "~$t.docx:2"], "\(tasks)")
    #expect(p.settle())
    #expect(try state("~$t.docx")?.0 == 0)
    #expect(try p.search("mu") == ["t.txt"])
}

// MARK: Consistency (review batch 1)

@Test func deletionWhileStoppedSurvivesTombstonePurge() throws {
    let p = try Pipeline("purge")
    defer { p.stop() }
    try p.box.write("docs/gone.txt", "残留 omega")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("omega") == ["gone.txt"])
    p.indexer.stop()
    try FileManager.default.removeItem(atPath: p.box.p("docs/gone.txt"))
    #expect(p.until { p.names.contentTasks().count == 1 })
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    try c.purgeTombstones(upTo: .max)
    // The tombstone stays while its task waits.
    let rows = try c.db.prepare("SELECT COUNT(*) FROM files WHERE deleted = 1 AND name = 'gone.txt'")
    #expect(try rows.first { $0.int(0) } == 1)
    // Even a row removed anyway (older versions did) must not keep its text.
    try c.db.exec("DELETE FROM files WHERE name = 'gone.txt'")
    try p.restartIndexer()
    #expect(p.settle())
    #expect(try p.search("omega").isEmpty)
}

@Test func orphanDocumentsAreRemovedOnce() throws {
    let p = try Pipeline("orphan")
    defer { p.stop() }
    try p.box.write("docs/kept.txt", "保留 sigma")
    try p.box.write("docs/orphan.txt", "孤儿 sigma")
    try p.start()
    #expect(p.settle())
    p.indexer.stop()
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    try c.db.exec("DELETE FROM files WHERE name = 'orphan.txt'; DELETE FROM meta WHERE key = 'content_orphans_checked';")
    try p.restartIndexer()
    #expect(p.settle())
    #expect(try p.search("sigma") == ["kept.txt"])
    #expect(try c.meta("content_orphans_checked") == "1")
}

@Test func interruptedRebuildNeverPublishesAnEmptyIndex() throws {
    let p = try Pipeline("rebuild-crash") { $0.oldInstanceGrace = 0 }
    defer { p.stop() }
    for i in 1...5 { try p.box.write("docs/k\(i).txt", "重建 kappa\(i)") }
    try p.start()
    #expect(p.settle())
    let data = p.box.data
    let junk = data.appendingPathComponent("content/leftover")
    try FileManager.default.createDirectory(at: junk, withIntermediateDirectories: true)
    // Stopped right after the rebuild began; nothing extracted yet.
    p.indexer.workerFault = { _ in "hang" }
    try p.indexer.rebuildContentIndex()
    try p.restartIndexer { $0.oldInstanceGrace = 0 }
    #expect(!FileManager.default.fileExists(atPath: junk.path), "unknown directory collected")
    #expect(p.until { !p.indexer.isRebuilding })
    for i in 1...5 { #expect(try p.search("kappa\(i)") == ["k\(i).txt"]) }
}

@Test func stalePendingBatchIsResolvedByTheIndexAlone() throws {
    let p = try Pipeline("pending")
    defer { p.stop() }
    try p.box.write("docs/a.txt", "批次 tau")
    try p.start()
    #expect(p.settle())
    p.indexer.stop()
    // A lower pending number than confirmed, as batch numbers restarting after a rebuild left.
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    try c.setMeta("content_batch_confirmed", "500")
    try c.setMeta("content_batch_pending", "400")
    try p.restartIndexer()
    #expect(try c.meta("content_batch_pending") == nil)
    #expect(try p.search("tau") == ["a.txt"])
}

@Test func failedConfirmRecoversWithoutRestart() throws {
    let p = try Pipeline("sql-error") { $0.errorBackoff = 0.05 }
    defer { p.stop() }
    try p.start()
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    try c.db.exec("""
        CREATE TRIGGER fail_confirm BEFORE UPDATE OF state ON content_tasks WHEN NEW.state = 2
        BEGIN SELECT RAISE(ABORT, 'injected'); END
        """)
    try p.box.write("docs/e.txt", "恢复 upsilon")
    let deadline = Date().addingTimeInterval(20)
    while p.indexer.status.lastError == nil && Date() < deadline {
        p.names.waitUntilIdle(timeout: 1)
        p.indexer.waitUntilIdle(timeout: 0.2)
        usleep(50_000)
    }
    #expect(p.indexer.status.lastError != nil)
    try c.db.exec("DROP TRIGGER fail_confirm")
    #expect(p.until { p.indexer.status.lastError == nil && p.indexer.status.pending == 0 })
    #expect(try p.search("upsilon") == ["e.txt"])
    #expect(try c.meta("content_batch_pending") == nil)
    p.indexer.waitUntilIdle()
    #expect(p.indexer.status.running)
}

@Test func expiredLeaseIsClaimedAgain() throws {
    let p = try Pipeline("lease")
    defer { p.stop() }
    try p.box.write("docs/l.txt", "租约 phi")
    try p.start()
    #expect(p.settle())
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let q = try c.db.prepare("SELECT id, op_seq FROM files WHERE name = 'l.txt'")
    let (id, seq) = try #require(try q.first { ($0.int(0), $0.int(1)) })
    q.reset()
    try c.setContent(id, inContent: true, opSeq: seq + 1000)
    try c.db.prepare("INSERT INTO content_tasks(file_id, op_seq, kind, priority, state, lease_until) VALUES(?, ?, ?, 0, 1, 1)").bind(id, seq + 1000, FileCatalog.TaskKind.index.rawValue).run()
    #expect(p.until { p.indexer.status.pending == 0 })
    #expect(try p.search("phi") == ["l.txt"])
}

@Test func unknownTaskKindDoesNotSpinTheCycle() throws {
    let p = try Pipeline("kind")
    defer { p.stop() }
    try p.start()
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    try c.db.exec("INSERT INTO content_tasks(file_id, op_seq, kind, priority) VALUES(999, 1, 0, 0)")
    #expect(p.settle())
}

@Test func stopDoesNotWaitForHungParsers() throws {
    let p = try Pipeline("stop") { $0.workerFault = { _ in "hang" } }
    for i in 1...8 { try p.box.write("docs/h\(i).txt", "挂起 psi\(i)") }
    try p.start()
    usleep(800_000)
    let t0 = Date()
    p.indexer.stop()
    let elapsed = Date().timeIntervalSince(t0)
    #expect(elapsed < 1, "stop took \(elapsed) s")
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let s = try c.db.prepare("SELECT COUNT(*), MAX(attempts) FROM content_tasks")
    let (tasks, attempts) = try #require(try s.first { ($0.int(0), $0.int(1)) })
    s.reset()
    #expect(tasks == 8 && attempts == 0, "an interrupted file is not the file's fault")
    try p.restartIndexer()
    defer { p.stop() }
    #expect(p.settle())
    for i in 1...8 { #expect(try p.search("psi\(i)") == ["h\(i).txt"]) }
}

@Test func sizeLimitChangeRequeuesOnlyAffectedFiles() throws {
    let p = try Pipeline("limits")
    defer { p.stop() }
    try p.box.write("docs/small.txt", "小文件 chi")
    try p.box.write("docs/big.txt", "大文件 " + String(repeating: "x", count: 4096) + " rho")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("rho") == ["big.txt"])
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    func seq(_ name: String) throws -> Int64 {
        let s = try c.db.prepare("SELECT op_seq FROM files WHERE name = ?").bind(name)
        return try s.first { $0.int(0) } ?? -1
    }
    let (small, big) = (try seq("small.txt"), try seq("big.txt"))
    // Lowered: text beyond the limit goes (plain text keeps its start), the small file is not touched.
    p.indexer.setMaxFileBytes(1024)
    #expect(p.until { try p.search("rho").isEmpty })
    #expect(try seq("small.txt") == small && seq("big.txt") > big)
    #expect(try p.search("chi") == ["small.txt"])
    // Remembered over a restart: nothing is queued again.
    let lowered = try seq("big.txt")
    try p.restartIndexer { $0.setMaxFileBytes(1024) }
    #expect(p.settle())
    #expect(try seq("big.txt") == lowered)
    // Raised: back.
    p.indexer.setMaxFileBytes(1 << 20)
    #expect(p.until { try p.search("rho") == ["big.txt"] })
    #expect(try seq("small.txt") == small)
}

@Test func unreadableEntryIsNotTreatedAsDeleted() throws {
    let p = try Pipeline("unreadable")
    defer {
        DiskLister.unreadableForTests = nil
        p.stop()
    }
    try p.box.write("docs/unreadable-keep.txt", "保留 beta7")
    try p.start()
    #expect(p.settle())
    DiskLister.unreadableForTests = { $0 == "unreadable-keep.txt" }
    try p.box.write("docs/unreadable-new.txt", "新增 beta8")
    #expect(p.until { try p.search("beta8") == ["unreadable-new.txt"] })
    #expect(try p.search("beta7") == ["unreadable-keep.txt"])
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let s = try c.db.prepare("SELECT deleted FROM files WHERE name = 'unreadable-keep.txt'")
    #expect(try s.first { $0.int(0) } == 0)
}

@Test func wakeProcessesNewTasksWithoutWaitingForTheFallback() throws {
    let p = try Pipeline("wake")
    defer { p.stop() }
    p.names.onContentTasks = { [indexer = p.indexer] in indexer.wake() }
    try p.start()
    usleep(400_000)  // the first cycle has passed; only a wake can trigger the next one soon
    try p.box.write("docs/w.txt", "唤醒 eta9")
    // Polled from outside, with no waitUntilIdle driving the cycles.
    let deadline = Date().addingTimeInterval(ContentIndexer.fallbackInterval / 2)
    var found = false
    while !found && Date() < deadline {
        found = (try? p.search("eta9")) == ["w.txt"]
        usleep(50_000)
    }
    #expect(found)
}

@Test func retryIsScheduledWithoutAWake() throws {
    let p = try Pipeline("retry") { $0.backoffBase = 0.3 }
    defer { p.stop() }
    nonisolated(unsafe) var failures = 1
    p.indexer.workerFault = { _ in
        if failures > 0 { failures -= 1; return "crash" }
        return nil
    }
    try p.box.write("docs/r.txt", "重试 iota9")
    try p.start()
    let deadline = Date().addingTimeInterval(ContentIndexer.fallbackInterval / 2)
    var found = false
    while !found && Date() < deadline {
        found = (try? p.search("iota9")) == ["r.txt"]
        usleep(50_000)
    }
    #expect(found)
}

@Test func digestIsAllOrNothing() throws {
    let box = try Sandbox("digest")
    try box.write("f.txt", "abc")
    #expect(ContentIndexer.digest(box.p("f.txt"))?.count == 64)
    #expect(ContentIndexer.digest(box.p("f.txt"), cancelled: { true }) == nil)
    #expect(ContentIndexer.digest(box.p("missing")) == nil)
}

@Test func watcherFailureIsReportedAndRetried() throws {
    let p = try Pipeline("watch")
    defer { p.stop() }
    p.names.failWatcherStarts = 1
    p.names.watcherDelay = 0.5
    try p.start()
    #expect(!p.names.status.watching, "reported, not shown as ready")
    let deadline = Date().addingTimeInterval(10)
    while !p.names.status.watching && Date() < deadline { usleep(50_000) }
    #expect(p.names.status.watching, "recovered without a restart")
}

@Test func quickScopeChangesBothTakeEffect() throws {
    let p = try Pipeline("scopes")
    defer { p.stop() }
    try p.box.write("docs/s.txt", "范围 theta9")
    try p.start()
    #expect(p.settle())
    // The second call must see the first one's value: it reads the other half on the queue.
    var scope = p.box.scope
    scope.excludes.append("never-matches-\(UUID().uuidString)")
    p.names.setScope(scope)
    p.names.setContentScope(nil)
    p.names.setContentScope(ContentScope(folders: [p.box.p("docs")]))
    #expect(p.until { try p.search("theta9") == ["s.txt"] })
    #expect(p.names.waitUntilIdle())
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let fp = try #require(try c.meta("fingerprint"))
    #expect(fp.contains("never-matches-"))
}

@Test func nameRuleChangeLeavesIndexedContentAlone() throws {
    let p = try Pipeline("rule-content")
    defer { p.stop() }
    try p.box.write("docs/a.txt", "保留 upsilon1")
    try p.box.write("docs/b.md", "保留 upsilon2")
    try p.box.write("elsewhere/c.txt", "别处 upsilon3")
    try p.start()
    #expect(p.settle())
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let before = try c.opSeqCounter()
    // A name exclusion outside the content folder: the content files stay as they are.
    var scope = p.box.scope
    scope.excludes.append(p.box.p("elsewhere"))
    let passes = p.names.fullScopePasses
    p.names.setScope(scope)
    #expect(p.names.waitUntilIdle())
    #expect(p.names.fullScopePasses == passes + 1)
    #expect(try c.opSeqCounter() == before, "no content file queued again")
    #expect(p.names.contentTasks().isEmpty)
    // A content rule that keeps every file: decided from the catalog, nothing queued either.
    p.names.setContentScope(ContentScope(folders: [p.box.p("docs")], excludes: ["never-matches"]))
    #expect(p.names.waitUntilIdle())
    #expect(try c.opSeqCounter() == before)
    // Real changes still reach the index.
    try p.box.write("docs/a.txt", "修改 upsilon4")
    #expect(p.until { try p.search("upsilon4") == ["a.txt"] })
    p.names.setContentScope(ContentScope(folders: [p.box.p("docs")], excludes: ["*.md"]))
    #expect(p.until { try p.search("upsilon2").isEmpty })
    #expect(try p.search("upsilon4") == ["a.txt"])
}

@Test func favoritesForgetIdsOfAnotherCatalog() throws {
    let box = try Sandbox("usage-catalog")
    let usage = try UsageStore(directory: box.data)
    usage.bindCatalog("A")
    usage.toggleFavorite(path: "/a/fav", fileId: 7)
    usage.recordOpen(path: "/a/opened", fileId: 8)
    usage.bindCatalog("A")
    #expect(usage.favorites().first?.fileId == 7)
    usage.bindCatalog("B")  // the catalog was rebuilt: 7 is another file now
    #expect(usage.favorites() == [.init(path: "/a/fav", fileId: nil)])
    #expect(usage.recents().first?.fileId == nil && usage.recents().first?.path == "/a/opened")
    #expect(usage.usage().byPath["/a/opened"] == 1 && usage.usage().byId.isEmpty)
    // Remembered across launches: same catalog keeps new ids.
    usage.toggleFavorite(path: "/b/fav", fileId: 9)
    let again = try UsageStore(directory: box.data)
    again.bindCatalog("B")
    #expect(again.favorites().contains(.init(path: "/b/fav", fileId: 9)))
}

// MARK: Name and content scopes (R09)

private func nameHits(_ names: NameService, _ text: String) -> Set<String> {
    Set(names.search(NameQuery.parse(text, home: "/nonexistent-home"), limit: 100).hits.map(\.name))
}

/// Name scope `names/`, content scope `other/`, side by side.
private func splitScopes(_ box: Sandbox, excludes: [String] = []) -> NameScope {
    NameScope(wholeDisk: false, folders: [box.p("names")], excludes: excludes, includeHidden: false, includePackageContents: false)
}

@Test func contentFolderOutsideNameScopeStaysOutOfNameResults() throws {
    let p = try Pipeline("r09-split")
    defer { p.stop() }
    try p.box.write("names/alpha-name.txt", "x")
    try p.box.write("other/alpha-content.txt", "正文 kappa77")
    let content = ContentScope(folders: [p.box.p("other")])
    p.names.start(scope: splitScopes(p.box), content: content)
    #expect(p.names.waitUntilIdle())
    try p.indexer.start()
    #expect(p.settle())
    #expect(nameHits(p.names, "alpha") == ["alpha-name.txt"])
    #expect(nameHits(p.names, "other").isEmpty, "not its folder either")
    #expect(try p.search("kappa77") == ["alpha-content.txt"])
    // A file arriving there: content yes, name no.
    try p.box.write("other/alpha-later.txt", "正文 kappa78")
    #expect(p.until { try p.search("kappa78") == ["alpha-later.txt"] })
    #expect(nameHits(p.names, "alpha") == ["alpha-name.txt"])
    // Survives a restart from the snapshot.
    p.indexer.stop()
    p.names.shutdown()
    let again = NameService(directory: p.box.data, home: "/nonexistent-home")
    again.start(scope: splitScopes(p.box), content: content)
    #expect(again.waitUntilIdle())
    #expect(nameHits(again, "alpha") == ["alpha-name.txt"])
    // Adding the folder to the name scope shows it; removing hides it again. Content stays.
    var both = splitScopes(p.box)
    both.folders.append(p.box.p("other"))
    again.setScope(both)
    #expect(again.waitUntilIdle())
    #expect(nameHits(again, "alpha") == ["alpha-name.txt", "alpha-content.txt", "alpha-later.txt"])
    again.setScope(splitScopes(p.box))
    #expect(again.waitUntilIdle())
    #expect(nameHits(again, "alpha") == ["alpha-name.txt"])
    again.shutdown()
}

@Test func chosenContentFolderOutranksAnExcludedLocation() throws {
    let p = try Pipeline("r09-prefix")
    defer { p.stop() }
    try p.box.write("names/secret/chosen/in-chosen.txt", "正文 lambda77")
    try p.box.write("names/secret/chosen/node_modules/in-modules.txt", "正文 lambda78")
    try p.box.write("names/secret/chosen/.hidden/in-hidden.txt", "正文 lambda79")
    try p.box.write("names/secret/elsewhere.txt", "正文 lambda80")
    try p.box.write("names/plain.txt", "正文 lambda81")
    let scope = splitScopes(p.box, excludes: [p.box.p("names/secret"), "node_modules"])
    p.names.start(scope: scope, content: ContentScope(folders: [p.box.p("names/secret/chosen")]))
    #expect(p.names.waitUntilIdle())
    try p.indexer.start()
    #expect(p.settle())
    #expect(try p.search("lambda77") == ["in-chosen.txt"], "the chosen folder is indexed")
    #expect(try p.search("lambda78").isEmpty, "node_modules stays out")
    #expect(try p.search("lambda79").isEmpty, "hidden folders stay out")
    #expect(try p.search("lambda80").isEmpty, "only the way to the folder, not its neighbours")
    #expect(nameHits(p.names, "in-chosen").isEmpty && nameHits(p.names, "secret").isEmpty && nameHits(p.names, "elsewhere").isEmpty)
    #expect(nameHits(p.names, "plain") == ["plain.txt"])
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let s = try c.db.prepare("SELECT COUNT(*) FROM files WHERE name = 'elsewhere.txt' AND deleted = 0")
    #expect(try s.first { $0.int(0) } == 0, "neighbours are not even scanned")
    // Content events reach it too.
    try p.box.write("names/secret/chosen/new.txt", "正文 lambda82")
    #expect(p.until { try p.search("lambda82") == ["new.txt"] })
    #expect(nameHits(p.names, "new.txt").isEmpty)
}

@Test func extraFolderOutranksTheRuleThatExcludesItsLocation() throws {
    let p = try Pipeline("extra-folder")
    defer { p.stop() }
    try p.box.write("names/plain.txt", "x")
    try p.box.write("names/secret/elsewhere.txt", "x")
    try p.box.write("names/secret/chosen/in-chosen.txt", "x")
    try p.box.write("names/secret/chosen/sub/in-sub.txt", "x")
    try p.box.write("names/secret/chosen/node_modules/in-modules.txt", "x")
    try p.box.write("names/secret/chosen/.hidden/in-hidden.txt", "x")
    try p.box.write("names/secret/chosen/skip/in-skip.txt", "x")
    var scope = splitScopes(p.box, excludes: [p.box.p("names/secret"), "node_modules", p.box.p("names/secret/chosen/skip")])
    scope.extraFolders = [p.box.p("names/secret/chosen")]
    p.names.start(scope: scope, content: nil)
    #expect(p.names.waitUntilIdle())
    #expect(nameHits(p.names, "in-") == ["in-chosen.txt", "in-sub.txt"], "inside: rules for places, names and hidden items still apply")
    #expect(nameHits(p.names, "elsewhere").isEmpty && nameHits(p.names, "secret").isEmpty, "the excluded location itself stays out")
    #expect(nameHits(p.names, "plain") == ["plain.txt"])
    let listed = p.names.search(NameQuery.parse("chosen", home: "/nonexistent-home"), limit: 100).hits.filter { $0.name == "chosen" }
    #expect(listed.count == 1, "listed once")
    // Changes there arrive like anywhere else.
    try p.box.write("names/secret/chosen/sub/in-later.txt", "x")
    #expect(p.until { nameHits(p.names, "in-later") == ["in-later.txt"] })
    // Removing it takes its files out again.
    scope.extraFolders = []
    p.names.setScope(scope)
    #expect(p.names.waitUntilIdle())
    #expect(nameHits(p.names, "in-").isEmpty)
    #expect(nameHits(p.names, "plain") == ["plain.txt"])
}

@Test func chosenFolderInsideAnExcludedLocationIsIndexed() throws {
    let p = try Pipeline("chosen-in-excluded")
    defer { p.stop() }
    try p.box.write("names/plain.txt", "x")
    try p.box.write("other/inner/deep/in-inner.txt", "x")
    try p.box.write("other/outside.txt", "x")
    var scope = splitScopes(p.box, excludes: [p.box.p("other")])
    scope.folders.append(p.box.p("other/inner"))
    p.names.start(scope: scope, content: nil)
    #expect(p.names.waitUntilIdle())
    #expect(nameHits(p.names, "in-inner") == ["in-inner.txt"], "a chosen folder outranks the rule for its location")
    #expect(nameHits(p.names, "outside").isEmpty)
}

@Test func movingBetweenScopesFollowsTheNewPlace() throws {
    let p = try Pipeline("r09-move")
    defer { p.stop() }
    try p.box.write("names/keep.txt", "x")
    try p.box.write("other/mover.txt", "正文 mu77")
    try p.box.write("other/folder/inner-mover.txt", "正文 mu78")
    p.names.start(scope: splitScopes(p.box), content: ContentScope(folders: [p.box.p("other")]))
    #expect(p.names.waitUntilIdle())
    try p.indexer.start()
    #expect(p.settle())
    #expect(nameHits(p.names, "mover").isEmpty)
    let fm = FileManager.default
    try fm.moveItem(atPath: p.box.p("other/mover.txt"), toPath: p.box.p("names/mover.txt"))
    try fm.moveItem(atPath: p.box.p("other/folder"), toPath: p.box.p("names/folder"))
    #expect(p.until { nameHits(p.names, "mover") == ["mover.txt", "inner-mover.txt"] }, "visible by name after moving in")
    #expect(p.until { try p.search("mu77").isEmpty && p.search("mu78").isEmpty }, "left the content scope")
    try fm.moveItem(atPath: p.box.p("names/mover.txt"), toPath: p.box.p("other/mover.txt"))
    try fm.moveItem(atPath: p.box.p("names/folder"), toPath: p.box.p("other/folder"))
    #expect(p.until { nameHits(p.names, "mover").isEmpty }, "hidden again after moving back")
    #expect(p.until { try p.search("mu78") == ["inner-mover.txt"] && p.search("mu77") == ["mover.txt"] })
}

@Test func settledFiresOnceAfterABurstOfWork() throws {
    let count = OSAllocatedUnfairLock(initialState: 0)
    let p = try Pipeline("settled") {
        $0.settleDelay = 0.3
        $0.onSettled = { count.withLock { $0 += 1 } }
    }
    defer { p.stop() }
    try p.start()
    usleep(800_000)
    #expect(count.withLock { $0 } == 0, "no work, nothing to report")
    try p.box.write("docs/s.txt", "稳定 nu77")
    #expect(p.until { try p.search("nu77") == ["s.txt"] })
    p.indexer.wake()
    let deadline = Date().addingTimeInterval(5)
    while count.withLock({ $0 }) == 0 && Date() < deadline { usleep(50_000) }
    #expect(count.withLock { $0 } == 1)
    usleep(800_000)
    #expect(count.withLock { $0 } == 1, "once per burst")
}

// MARK: Follow-up review (step 1)

@Test func healthyBatchOutlastingItsLeaseIsCommitted() throws {
    let extractions = OSAllocatedUnfairLock(initialState: 0)
    let p = try Pipeline("long-batch") { i in
        i.leaseSeconds = 0.05
        i.afterExtract = { _ in
            extractions.withLock { $0 += 1 }
            usleep(80_000)  // longer than the lease
        }
    }
    defer { p.stop() }
    try p.box.write("docs/slow.txt", "缓慢 zeta99")
    try p.start()
    #expect(p.until { try p.search("zeta99") == ["slow.txt"] })
    #expect(extractions.withLock { $0 } == 1, "extracted once, not over and over")
    #expect(p.indexer.status.committedBatches >= 1)
}

@Test func supersededTaskStillRollsTheBatchBack() throws {
    // A newer version arriving during extraction must win, lease or no lease.
    nonisolated(unsafe) var catalog: FileCatalog?
    nonisolated(unsafe) var fired = false
    let p = try Pipeline("superseded") { i in
        i.afterExtract = { _ in
            guard !fired, let c = catalog else { return }
            fired = true
            _ = try? c.db.exec("UPDATE files SET op_seq = op_seq + 100000 WHERE name = 'x.txt'")
        }
    }
    defer { p.stop() }
    try p.box.write("docs/x.txt", "旧版 eta98")
    try FileManager.default.createDirectory(atPath: p.box.p("docs"), withIntermediateDirectories: true)
    p.names.start(scope: p.box.scope, content: ContentScope(folders: [p.box.p("docs")]))
    #expect(p.names.waitUntilIdle())
    catalog = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    try p.indexer.start()
    #expect(p.indexer.waitUntilIdle(timeout: 20), "the cycle ends")
    #expect(fired)
    #expect(try p.search("eta98").isEmpty, "the stale result was not published")
}

@Test func shutdownStopsWatcherRetries() throws {
    let p = try Pipeline("watch-stop")
    p.names.failWatcherStarts = 99
    p.names.watcherDelay = 0.05
    try p.start()
    usleep(200_000)
    p.stop()
    let left = p.names.failWatcherStarts
    usleep(500_000)
    #expect(p.names.failWatcherStarts == left, "no retry after shutdown")
}

@Test func retiredIndexFilesLeaveAtOnceAndPersonalDataStays() throws {
    let box = try Sandbox("retire")
    let fm = FileManager.default
    try fm.createDirectory(at: box.data, withIntermediateDirectories: true)
    for name in ["catalog.sqlite", "catalog.sqlite-wal", "user.sqlite"] { try "x".write(to: box.data.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    try fm.createDirectory(at: box.data.appendingPathComponent("content/old"), withIntermediateDirectories: true)
    // Held open like a writer still shutting down: it keeps working on the moved file.
    let open = try FileHandle(forWritingTo: box.data.appendingPathComponent("catalog.sqlite"))
    defer { try? open.close() }
    IndexFiles.retire(in: box.data)
    #expect(!fm.fileExists(atPath: box.data.appendingPathComponent("catalog.sqlite").path))
    #expect(!fm.fileExists(atPath: box.data.appendingPathComponent("content").path))
    #expect(fm.fileExists(atPath: box.data.appendingPathComponent("user.sqlite").path))
    try open.write(contentsOf: Data("late".utf8))
    #expect(!fm.fileExists(atPath: box.data.appendingPathComponent("catalog.sqlite").path), "a late write does not come back")
    // A crash left one behind: the next launch collects it.
    let left = box.data.appendingPathComponent("retired-crash")
    try fm.createDirectory(at: left, withIntermediateDirectories: true)
    IndexFiles.removeRetired(in: box.data)
    #expect(!fm.fileExists(atPath: left.path))
    #expect(fm.fileExists(atPath: box.data.appendingPathComponent("user.sqlite").path))
}

@Test func byteBudgetSplitsBatchesWithoutLosingWork() throws {
    let extractions = OSAllocatedUnfairLock(initialState: 0)
    let p = try Pipeline("byte-budget") { i in
        i.batchBytes = 1  // every text fills a batch
        i.afterExtract = { _ in extractions.withLock { $0 += 1 } }
    }
    defer { p.stop() }
    for i in 1...9 { try p.box.write("docs/b\(i).txt", "分批 theta\(i)x") }
    try p.start()
    #expect(p.settle())
    for i in 1...9 { #expect(try p.search("theta\(i)x") == ["b\(i).txt"]) }
    #expect(p.indexer.status.committedBatches >= 4, "split, not one batch of nine")
    #expect(extractions.withLock { $0 } == 9, "what went back to the queue was not extracted twice")
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    let s = try c.db.prepare("SELECT COUNT(*) FROM files WHERE name LIKE 'b%.txt' AND content_state = 1")
    #expect(try s.first { $0.int(0) } == 9)
}

/// A task waiting for its retry, after the settle delay has passed: the timer waits for the
/// retry instead of firing every 50 ms (the settle deadline only counts once nothing is left).
@Test func waitingRetryDoesNotSpinTheTimer() throws {
    let p = try Pipeline("retrywait") {
        $0.backoffBase = 4
        $0.settleDelay = 0.3
    }
    defer { p.stop() }
    nonisolated(unsafe) var failures = 1
    p.indexer.workerFault = { _ in
        if failures > 0 { failures -= 1; return "crash" }
        return nil
    }
    try p.box.write("docs/r.txt", "等待 kappa9")
    try p.start()
    usleep(1_200_000)  // crashed, retry in 4 s, settle delay long past
    let before = p.indexer.timerFirings.withLock { $0 }
    usleep(1_500_000)
    let fired = p.indexer.timerFirings.withLock { $0 } - before
    #expect(fired <= 2, "\(fired) timer wake-ups in 1.5 s")
    #expect(p.until(timeout: 10) { try p.search("kappa9") == ["r.txt"] })
}

/// The file keeps differing from what the catalog recorded and no event comes (here the name
/// service is stopped): the task backs off instead of being rewritten at a fixed short pace,
/// and is neither dropped nor quarantined.
@Test func staleVersionBacksOff() throws {
    let p = try Pipeline("stale") { $0.staleRetryBase = 0.2 }
    defer { p.stop() }
    try p.box.write("docs/s.txt", "第一版 mu9")
    try FileManager.default.createDirectory(atPath: p.box.p("docs"), withIntermediateDirectories: true)
    p.names.start(scope: p.box.scope, content: ContentScope(folders: [p.box.p("docs")]))
    #expect(p.names.waitUntilIdle())
    p.names.shutdown()
    try "第二版 longer nu9".write(toFile: p.box.p("docs/s.txt"), atomically: false, encoding: .utf8)
    try p.indexer.start()
    usleep(300_000)
    let before = p.indexer.timerFirings.withLock { $0 }
    usleep(3_000_000)
    let fired = p.indexer.timerFirings.withLock { $0 } - before
    // 0.2 s doubling: about 0.4, 0.8, 1.6 s apart here; a fixed 0.2 s would be ~15.
    #expect(fired <= 6, "\(fired) wake-ups in 3 s")
    #expect(p.indexer.status.pending == 1 && p.indexer.status.failed == 0)
}

/// A content tombstone goes only once the catalog has no row for its file id (and so no task
/// can bring the id back); before that it stays, and the rest of the index is untouched.
@Test func tombstonesAreReclaimedOnlyWithoutACatalogRow() throws {
    let p = try Pipeline("reclaim")
    defer { p.stop() }
    try p.box.write("docs/keep.txt", "保留 xi7")
    try p.box.write("docs/gone.txt", "删除 omicron7")
    try p.box.write("docs/held.txt", "等待 pi7")
    try p.start()
    #expect(p.settle())
    try p.box.rm("docs/gone.txt")
    try p.box.rm("docs/held.txt")
    #expect(p.until { try p.search("omicron7").isEmpty && p.search("pi7").isEmpty })
    let c = try FileCatalog(url: p.box.data.appendingPathComponent("catalog.sqlite"))
    func id(_ name: String) throws -> Int64 { try c.db.prepare("SELECT id FROM files WHERE name = ?").bind(name).first { $0.int(0) }! }
    let gone = try id("gone.txt"), held = try id("held.txt")

    // Catalog rows still there: both tombstones stay.
    try p.restartIndexer()
    #expect(p.indexer.tombstonesDropped == 0)

    // The catalog purged gone.txt's row; held.txt's row too, but a task still refers to it.
    try c.db.exec("DELETE FROM files WHERE id = \(gone)")
    try c.db.exec("DELETE FROM files WHERE id = \(held)")
    try c.enqueue(held, opSeq: 999_999, kind: .delete, priority: 0)
    try p.restartIndexer()
    #expect(p.indexer.tombstonesDropped == 1)
    #expect(p.settle())
    #expect(try p.search("xi7") == ["keep.txt"])
    // A new file is indexed as before.
    try p.box.write("docs/new.txt", "新增 rho7")
    #expect(p.until { try p.search("rho7") == ["new.txt"] })
}

@Test func roundCountsEveryFinishedTask() throws {
    let p = try Pipeline("round") { $0.batchSize = 4 }
    defer { p.stop() }
    try p.start()
    #expect(p.settle())
    // Queued while paused: change events can arrive in pieces, and each piece that finds the
    // queue empty would start a round of its own.
    p.indexer.setPaused(true)
    for i in 0..<10 { try p.box.write("docs/r\(i).txt", "轮次 kappa\(i)") }
    #expect(p.until { p.indexer.status.pending == 10 })
    p.indexer.setPaused(false)
    #expect(p.until { try p.search("kappa3") == ["r3.txt"] && p.indexer.status.pending == 0 && !p.indexer.status.working })
    let st = p.indexer.status
    #expect(st.roundDone == 10 && st.roundTotal == 10, "\(st.roundDone) / \(st.roundTotal)")
    // The next round starts from zero.
    try p.box.write("docs/next.txt", "下一轮 lambda1")
    #expect(p.until { try p.search("lambda1") == ["next.txt"] && !p.indexer.status.working })
    #expect(p.indexer.status.roundDone == 1 && p.indexer.status.roundTotal == 1)
}

@Test func unobservedIndexerReportsOnlyEssentials() throws {
    let p = try Pipeline("quiet")
    defer { p.stop() }
    try p.start()
    #expect(p.settle())
    let reports = OSAllocatedUnfairLock(initialState: 0)
    p.indexer.onStatusChange = { reports.withLock { $0 += 1 } }
    for i in 0..<5 { try p.box.write("docs/q\(i).txt", "安静 mu\(i)") }
    #expect(p.until { try p.search("mu4") == ["q4.txt"] && p.indexer.status.pending == 0 })
    #expect(reports.withLock { $0 } == 0, "progress is not reported to nobody")
    p.indexer.setPaused(true)
    #expect(reports.withLock { $0 } == 1, "pausing is")
    p.indexer.setPaused(false)
    reports.withLock { $0 = 0 }
    p.indexer.observe(for: 10)
    let deadline = Date().addingTimeInterval(5)
    while reports.withLock({ $0 }) == 0 && Date() < deadline { usleep(20_000) }
    #expect(reports.withLock { $0 } >= 1, "a new viewer gets the figures at once")
    #expect(p.indexer.status.indexed == 5)
}

@Test func observationEndsWhenTheLeaseRunsOut() throws {
    let p = try Pipeline("lease") { $0.observeTick = 0.1 }
    defer { p.stop() }
    try p.start()
    p.indexer.observe(for: 0.3)
    #expect(p.indexer.observationActive && p.indexer.isObserved)
    let deadline = Date().addingTimeInterval(5)
    while p.indexer.observationActive && Date() < deadline { usleep(50_000) }
    #expect(!p.indexer.observationActive && !p.indexer.isObserved)
    p.indexer.observe(for: 10)
    p.indexer.stopObserving()
    #expect(!p.indexer.observationActive)
}

@Test func folderFiguresCountOnlyThatFolder() throws {
    let p = try Pipeline("folders")
    defer { p.stop() }
    try p.box.write("docs/a/one.txt", "甲 nu1")
    try p.box.write("docs/a/deep/two.txt", "乙 nu2")
    try p.box.write("docs/b/three.txt", "丙 nu3")
    try p.start()
    #expect(p.until { try p.search("nu1") == ["one.txt"] && p.search("nu2") == ["two.txt"] && p.search("nu3") == ["three.txt"] })
    p.indexer.observe(for: 10, folders: [p.box.p("docs/a"), p.box.p("docs/b"), p.box.p("docs/missing")])
    let deadline = Date().addingTimeInterval(5)
    while p.indexer.status.folders.count < 3 && Date() < deadline { usleep(20_000) }
    let f = p.indexer.status.folders
    #expect(f.map(\.path) == [p.box.p("docs/a"), p.box.p("docs/b"), p.box.p("docs/missing")])
    #expect(f.first?.known == true && f.first?.indexed == 2 && f.first?.pending == 0)
    #expect(f.dropFirst().first?.indexed == 1)
    #expect(f.last?.known == false)
    p.indexer.stopObserving()
    #expect(!p.indexer.observationActive)
    #expect(p.indexer.status.folders.isEmpty)
}

@Test func contentFolderInsideNameScopeIsDecidedWithoutListing() throws {
    let p = try Pipeline("content-fast")
    defer { p.stop() }
    p.names.onContentTasks = { [indexer = p.indexer] in indexer.wake() }
    try p.box.write("docs/d.txt", "已有 omicron1")
    try p.box.write("more/m.txt", "新增 omicron2")
    try p.box.write("more/sub/n.md", "新增 omicron3")
    try p.start()
    #expect(p.settle())
    #expect(try p.search("omicron2").isEmpty)
    let passes = p.names.fullScopePasses
    p.names.setContentScope(ContentScope(folders: [p.box.p("docs"), p.box.p("more")]))
    #expect(p.until { try p.search("omicron2") == ["m.txt"] && p.search("omicron3") == ["n.md"] })
    // Removed: its files leave the index again, the other folder's stay.
    p.names.setContentScope(ContentScope(folders: [p.box.p("docs")]))
    #expect(p.until { try p.search("omicron2").isEmpty && p.search("omicron3").isEmpty })
    #expect(try p.search("omicron1") == ["d.txt"])
    // A type switched off: its files leave too.
    var noText = ContentScope(folders: [p.box.p("docs")])
    noText.types.remove(.text)
    p.names.setContentScope(noText)
    #expect(p.until { try p.search("omicron1").isEmpty })
    #expect(p.names.fullScopePasses == passes, "decided from the catalog, nothing listed again")
}

@Test func contentFolderOutsideTheNameScopeStillReconciles() throws {
    let p = try Pipeline("content-full")
    defer { p.stop() }
    try p.box.write("names/a.txt", "名称 pi1")
    try p.box.write("other/b.txt", "外部 pi2")
    p.names.start(scope: splitScopes(p.box), content: ContentScope(folders: [p.box.p("names")]))
    #expect(p.names.waitUntilIdle())
    try p.indexer.start()
    #expect(p.settle())
    let passes = p.names.fullScopePasses
    p.names.setContentScope(ContentScope(folders: [p.box.p("names"), p.box.p("other")]))
    #expect(p.until { try p.search("pi2") == ["b.txt"] })
    #expect(p.names.fullScopePasses == passes + 1, "its files are not in the catalog: listed")
    p.names.setContentScope(ContentScope(folders: [p.box.p("names")]))
    #expect(p.until { try p.search("pi2").isEmpty })
    #expect(try p.search("pi1") == ["a.txt"])
}

@Test func contentFolderUnderAPathRuleStillReconciles() throws {
    let p = try Pipeline("content-rule")
    defer { p.stop() }
    try p.box.write("names/open/c.txt", "公开 rho1")
    try p.box.write("names/open/hidden-here/d.txt", "排除处 rho2")
    p.names.start(scope: splitScopes(p.box, excludes: [p.box.p("names/open/hidden-here")]), content: ContentScope(folders: [p.box.p("names/x")]))
    #expect(p.names.waitUntilIdle())
    try p.indexer.start()
    #expect(p.settle())
    let passes = p.names.fullScopePasses
    // The folder holds a place the name rules exclude: only a listing brings its files in.
    p.names.setContentScope(ContentScope(folders: [p.box.p("names/open")]))
    #expect(p.until { try p.search("rho1") == ["c.txt"] && p.search("rho2") == ["d.txt"] })
    #expect(p.names.fullScopePasses == passes + 1)
}

@Test func removingAFolderTakesFewCommits() throws {
    let p = try Pipeline("remove-fast")
    defer { p.stop() }
    p.names.onContentTasks = { [indexer = p.indexer] in indexer.wake() }
    for i in 0..<300 { try p.box.write("docs/gone/g\(i).txt", "移除 sigma\(i)") }
    try p.box.write("docs/keep/k.txt", "保留 sigma-keep")
    p.names.start(scope: p.box.scope, content: ContentScope(folders: [p.box.p("docs/gone"), p.box.p("docs/keep")]))
    #expect(p.names.waitUntilIdle())
    try p.indexer.start()
    #expect(p.until { p.indexer.status.indexed == 301 && p.indexer.status.pending == 0 })
    let commits = p.indexer.status.committedBatches
    p.names.setContentScope(ContentScope(folders: [p.box.p("docs/keep")]))
    #expect(p.until { try p.search("sigma7").isEmpty && p.indexer.status.pending == 0 && !p.indexer.status.working })
    let st = p.indexer.status
    #expect(st.committedBatches - commits <= 2, "300 deletions: \(st.committedBatches - commits) commits")
    #expect(st.roundRemovalsOnly && st.roundDone == 300 && st.roundEnded >= st.roundStarted && st.roundStarted > 0)
    #expect(try p.search("sigma-keep") == ["k.txt"])
}
